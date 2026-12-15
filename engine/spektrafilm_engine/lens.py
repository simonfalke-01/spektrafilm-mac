"""Lens profile correction with Lensfun, as in a RAW developer.

* Uses the current Lensfun database shipped in engine/lensfun-db (the copy bundled
  with lensfunpy is years old and misses many lenses).
* Automatic matching is strict: a profile is only used when its focal range covers
  the shot and its name carries the same focal range as the EXIF lens model.
  Otherwise nothing is applied and the app asks the user to choose a profile.
* Distortion and vignetting corrections have amounts (0 to 2, 1 = the profile);
  lateral chromatic aberration (TCA) is on or off.
"""

from __future__ import annotations

import re
from dataclasses import dataclass, field
from functools import lru_cache
from pathlib import Path

import numpy as np

DB_DIR = Path(__file__).resolve().parents[1] / "lensfun-db"


@dataclass
class LensOptions:
    enabled: bool = False
    automatic: bool = True
    lens_maker: str | None = None
    lens_model: str | None = None
    distortion: float = 1.0
    vignetting: float = 1.0
    chromatic_aberration: bool = True

    @classmethod
    def from_json(cls, data: dict | None) -> "LensOptions":
        data = data or {}
        return cls(
            enabled=bool(data.get("enabled", False)),
            automatic=bool(data.get("automatic", True)),
            lens_maker=data.get("lensMaker"),
            lens_model=data.get("lensModel"),
            distortion=float(data.get("distortion", 1.0)),
            vignetting=float(data.get("vignetting", 1.0)),
            chromatic_aberration=bool(data.get("chromaticAberration", True)),
        )

    def key(self) -> tuple:
        return (self.enabled, self.automatic, self.lens_maker, self.lens_model,
                round(self.distortion, 4), round(self.vignetting, 4), self.chromatic_aberration)


@dataclass
class Shot:
    make: str = ""
    model: str = ""
    lens_make: str = ""
    lens_model: str = ""
    focal: float = 0.0
    aperture: float = 0.0


@lru_cache(maxsize=1)
def database():
    import lensfunpy

    files = sorted(str(p) for p in DB_DIR.glob("*.xml"))
    if files:
        return lensfunpy.Database(paths=files, load_common=False, load_bundled=False)
    return lensfunpy.Database()


def read_shot(path: str) -> Shot:
    from spektrafilm.utils import raw_file_processor as rfp

    exif = rfp._read_exif_metadata(path)
    return Shot(exif.make, exif.model, exif.lens_make, exif.lens_model, float(exif.focal_length or 0), float(exif.f_number or 0))


def _camera(shot: Shot):
    if not shot.make and not shot.model:
        return None
    cameras = database().find_cameras(shot.make, shot.model, loose_search=True)
    exact = [c for c in cameras if c.model.lower().replace(" ", "") == shot.model.lower().replace(" ", "")]
    return (exact or cameras or [None])[0]


def _focal_range(text: str) -> tuple[float, float] | None:
    match = re.search(r"(\d+(?:\.\d+)?)\s*(?:-\s*(\d+(?:\.\d+)?))?\s*mm", text, re.IGNORECASE) \
        or re.search(r"(?<![\d.])(\d{1,3}(?:\.\d+)?)-(\d{1,3}(?:\.\d+)?)(?![\d.])", text)
    if not match:
        return None
    low = float(match.group(1))
    high = float(match.group(2)) if match.group(2) else low
    return low, high


def _plausible(lens, shot: Shot) -> bool:
    if shot.focal and not (lens.min_focal - 0.5 <= shot.focal <= lens.max_focal + 0.5):
        return False
    wanted = _focal_range(shot.lens_model)
    if wanted is None:
        return True
    offered = (lens.min_focal, lens.max_focal)
    return abs(offered[0] - wanted[0]) <= 0.5 and abs(offered[1] - wanted[1]) <= 0.5


def _label(lens) -> str:
    model = lens.model or ""
    return model if model.lower().startswith((lens.maker or "").lower()) else f"{lens.maker} {model}".strip()


def mount_lenses(camera) -> list:
    if camera is None:
        return []
    lenses = database().find_lenses(camera, loose_search=True) or []
    unique = {(l.maker, l.model): l for l in lenses}
    return sorted(unique.values(), key=lambda l: (l.maker.lower(), l.min_focal, l.model.lower()))


def automatic_lens(camera, shot: Shot):
    if camera is None or not shot.lens_model:
        return None
    found = database().find_lenses(camera, shot.lens_make or None, shot.lens_model, loose_search=True) or []
    if not found:
        found = database().find_lenses(camera, None, shot.lens_model, loose_search=True) or []
    plausible = [l for l in found if _plausible(l, shot)]
    if plausible:
        return plausible[0]
    # Lensfun's own search can miss differently formatted names; fall back to the mount
    # list but keep the same strict focal-range test and the same maker.
    maker = (shot.lens_make or "").lower()
    for lens in mount_lenses(camera):
        if _plausible(lens, shot) and (not maker or lens.maker.lower() == maker):
            return lens
    return None


def _calibrations(lens) -> dict:
    return {"distortion": bool(lens.calib_distortion), "vignetting": bool(lens.calib_vignetting),
            "chromaticAberration": bool(lens.calib_tca)}


def describe(path: str) -> dict:
    shot = read_shot(path)
    camera = _camera(shot)
    auto = automatic_lens(camera, shot)
    return {
        "shot": {"make": shot.make, "model": shot.model, "lensMake": shot.lens_make, "lensModel": shot.lens_model,
                 "focal": shot.focal, "aperture": shot.aperture},
        "camera": {"maker": camera.maker, "model": camera.model, "mount": camera.mount} if camera else None,
        "automatic": ({"maker": auto.maker, "model": auto.model, "label": _label(auto), **_calibrations(auto)} if auto else None),
        "lenses": [{"maker": l.maker, "model": l.model, "label": _label(l), **_calibrations(l)} for l in mount_lenses(camera)],
    }


def _chosen_lens(camera, shot: Shot, options: LensOptions):
    if options.automatic:
        return automatic_lens(camera, shot)
    for lens in mount_lenses(camera):
        if lens.model == options.lens_model and (options.lens_maker is None or lens.maker == options.lens_maker):
            return lens
    return None


def correct(rgb: np.ndarray, path: str, options: LensOptions) -> tuple[np.ndarray, str]:
    """Returns the corrected image and a short note on what was applied."""
    import lensfunpy
    from scipy.ndimage import map_coordinates

    if not options.enabled:
        return rgb, ""
    shot = read_shot(path)
    camera = _camera(shot)
    lens = _chosen_lens(camera, shot, options)
    if camera is None or lens is None:
        return rgb, "no profile"
    if not shot.focal:
        return rgb, "no focal length in the file"

    height, width = rgb.shape[:2]
    modifier = lensfunpy.Modifier(lens, camera.crop_factor, width, height)
    modifier.initialize(shot.focal, shot.aperture or lens.max_aperture or 8.0, pixel_format=np.float32,
                        flags=lensfunpy.ModifyFlags.ALL)
    out = np.ascontiguousarray(rgb, dtype=np.float32)

    if lens.calib_vignetting and options.vignetting > 0:
        gain = np.ones_like(out)
        modifier.apply_color_modification(gain)
        out = out * np.power(np.clip(gain, 1e-6, None), options.vignetting, dtype=np.float32)

    geometry = modifier.apply_geometry_distortion() if lens.calib_distortion else None
    subpixel = modifier.apply_subpixel_geometry_distortion() if (lens.calib_tca and options.chromatic_aberration) else None
    if geometry is None and subpixel is None:
        return out, "corrected"

    ys, xs = np.mgrid[0:height, 0:width].astype(np.float32)
    identity = np.stack([xs, ys], axis=-1)
    base = identity if geometry is None else identity + options.distortion * (geometry - identity)
    corrected = np.empty_like(out)
    for channel in range(3):
        coords = base
        if subpixel is not None:
            reference = geometry if geometry is not None else identity
            coords = base + (subpixel[:, :, channel, :] - reference)
        corrected[:, :, channel] = map_coordinates(out[:, :, channel], [coords[:, :, 1], coords[:, :, 0]],
                                                   order=1, mode="nearest")
    return corrected, "corrected"
