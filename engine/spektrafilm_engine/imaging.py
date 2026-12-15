"""Image loading, colour conversion and raw buffer output for the engine.

Everything inside the engine works on linear ProPhoto RGB (float32, HxWx3),
whatever the source file was. Buffers handed to the app are raw files:
  - float16 RGBA (proxy images, LUTs, detail tiles)
  - uint8 RGBA (thumbnails)
"""

from __future__ import annotations

import io
from dataclasses import dataclass, field
from pathlib import Path

import numpy as np

WORKING_SPACE = "ProPhoto RGB"

RAW_EXTENSIONS = {
    ".3fr", ".arw", ".cr2", ".cr3", ".crw", ".dcr", ".dng", ".erf", ".fff", ".iiq", ".k25", ".kdc",
    ".mef", ".mos", ".mrw", ".nef", ".nrw", ".orf", ".pef", ".raf", ".raw", ".rw2", ".rwl", ".sr2",
    ".srf", ".srw", ".x3f",
}

# Substring of an ICC profile description -> colour-science colour space.
_ICC_DESCRIPTIONS = (
    ("prophoto", "ProPhoto RGB"),
    ("romm", "ProPhoto RGB"),
    ("largergb", "ProPhoto RGB"),
    ("adobe rgb", "Adobe RGB (1998)"),
    ("clayrgb", "Adobe RGB (1998)"),
    ("display p3", "Display P3"),
    ("displayp3", "Display P3"),
    ("rec2020", "ITU-R BT.2020"),
    ("2020", "ITU-R BT.2020"),
    ("srgb", "sRGB"),
)


@dataclass
class RawOptions:
    white_balance: str = "as_shot"  # as_shot | daylight | tungsten | custom
    temperature: float = 5500.0
    tint: float = 1.0

    @classmethod
    def from_json(cls, data: dict | None) -> "RawOptions":
        data = data or {}
        return cls(
            white_balance=str(data.get("whiteBalance", "as_shot")),
            temperature=float(data.get("temperature", 5500.0)),
            tint=float(data.get("tint", 1.0)),
        )

    def key(self) -> tuple:
        return (self.white_balance, round(self.temperature, 1), round(self.tint, 4))


@dataclass
class LoadedImage:
    pixels: np.ndarray  # linear ProPhoto RGB float32, HxWx3
    kind: str  # "raw" | "rgb"
    full_width: int
    full_height: int
    source_color_space: str
    notes: list[str] = field(default_factory=list)


def is_raw(path: str | Path) -> bool:
    return Path(path).suffix.lower() in RAW_EXTENSIONS


def load_image(path: str, *, half_size: bool, raw_options: RawOptions) -> LoadedImage:
    if is_raw(path):
        return _load_raw(path, half_size=half_size, options=raw_options)
    return _load_rgb(path)


def _load_raw(path: str, *, half_size: bool, options: RawOptions) -> LoadedImage:
    import colour
    import rawpy
    from spektrafilm.utils import raw_file_processor as rfp

    notes: list[str] = []
    with rawpy.imread(path) as raw:
        params, adaptation, tint_multiplier = rfp._postprocess_params(
            options.white_balance, options.temperature, options.tint
        )
        params = dict(params, half_size=half_size)
        rgb = raw.postprocess(**params).astype(np.float32) / np.float32(65535.0)
        full_height, full_width = raw.sizes.height, raw.sizes.width
        if raw.sizes.flip in (5, 6):  # LibRaw rotates portrait frames by 90 degrees
            full_width, full_height = full_height, full_width

    if adaptation is not None:
        rgb = rfp._apply_white_balance_adaptation(rgb, *adaptation)
    rgb = rfp._apply_tint_adjustment(rgb, tint_multiplier)
    rgb = colour.RGB_to_RGB(
        rgb,
        input_colourspace=rfp._ACES_COLOURSPACE,
        output_colourspace=colour.RGB_COLOURSPACES[WORKING_SPACE],
        apply_cctf_decoding=False,
        apply_cctf_encoding=False,
    ).astype(np.float32)
    if not half_size:
        full_height, full_width = rgb.shape[:2]
    return LoadedImage(rgb, "raw", full_width, full_height, "camera", notes)


def _icc_color_space(spec) -> str | None:
    icc = spec.getattribute("ICCProfile")
    if icc is None:
        return None
    try:
        from PIL import ImageCms

        profile = ImageCms.ImageCmsProfile(io.BytesIO(bytes(bytearray(icc))))
        description = ImageCms.getProfileDescription(profile).strip().lower().replace("-", " ")
    except Exception:
        return None
    for needle, name in _ICC_DESCRIPTIONS:
        if needle in description.replace(" ", "") or needle in description:
            return name
    return None


def _load_rgb(path: str) -> LoadedImage:
    import colour
    import OpenImageIO as oiio

    image_input = oiio.ImageInput.open(path)
    if not image_input:
        raise OSError(f"Can't read {Path(path).name}")
    try:
        spec = image_input.spec()
        is_float = spec.format.basetype in (oiio.FLOAT, oiio.HALF, oiio.DOUBLE)
        pixels = image_input.read_image(oiio.FLOAT)
        color_space = _icc_color_space(spec)
    finally:
        image_input.close()
    if pixels is None:
        raise OSError(f"Can't read the pixels of {Path(path).name}")
    pixels = np.asarray(pixels, dtype=np.float32).reshape(spec.height, spec.width, spec.nchannels)
    if spec.nchannels == 1:
        pixels = np.repeat(pixels, 3, axis=2)
    pixels = pixels[..., :3]

    # Integer files carry their colour space's transfer curve, float files are linear.
    encoded = not is_float
    if color_space is None:
        color_space = "sRGB" if encoded else WORKING_SPACE
    linear = colour.RGB_to_RGB(
        pixels,
        input_colourspace=colour.RGB_COLOURSPACES[color_space],
        output_colourspace=colour.RGB_COLOURSPACES[WORKING_SPACE],
        apply_cctf_decoding=encoded,
        apply_cctf_encoding=False,
    ).astype(np.float32)
    return LoadedImage(np.fmax(linear, 0.0), "rgb", spec.width, spec.height, color_space)


def downscale(image: np.ndarray, max_size: int) -> np.ndarray:
    """Area-average downscale so the long edge is at most max_size."""
    height, width = image.shape[:2]
    long_edge = max(height, width)
    if long_edge <= max_size:
        return image
    from PIL import Image

    scale = max_size / long_edge
    size = (max(1, round(width * scale)), max(1, round(height * scale)))
    channels = [
        np.asarray(Image.fromarray(np.ascontiguousarray(image[..., c], dtype=np.float32), mode="F").resize(size, Image.Resampling.BOX))
        for c in range(3)
    ]
    return np.stack(channels, axis=-1)


def display_encode(linear_prophoto: np.ndarray) -> np.ndarray:
    """Linear ProPhoto -> Display P3 with the sRGB transfer curve, clipped to [0, 1]."""
    import colour

    p3 = colour.RGB_to_RGB(np.fmax(linear_prophoto, 0.0), WORKING_SPACE, "Display P3",
                           apply_cctf_decoding=False, apply_cctf_encoding=True)
    return np.clip(np.nan_to_num(p3), 0.0, 1.0).astype(np.float32)


def write_rgba16f(path: Path, rgb: np.ndarray) -> None:
    height, width = rgb.shape[:2]
    out = np.ones((height, width, 4), dtype=np.float16)
    out[..., :3] = rgb
    out.tofile(path)


def write_rgba8(path: Path, rgb: np.ndarray) -> None:
    height, width = rgb.shape[:2]
    out = np.full((height, width, 4), 255, dtype=np.uint8)
    out[..., :3] = np.clip(np.round(rgb * 255.0), 0, 255).astype(np.uint8)
    out.tofile(path)
