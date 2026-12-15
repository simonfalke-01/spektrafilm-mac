"""Parallel tile rendering for exact previews.

The full pipeline (grain, halation, couplers, diffusion, glare, sharpening) runs on
tiles in a pool of worker processes. Each tile is rendered with a margin of
surrounding image wide enough for every spatial kernel, then cropped, so the
result matches a whole-frame render (measured: < 0.05/255 with a 1.2 mm margin).

Two whole-image dependencies are handled explicitly:
* highlight boost normalises by the brightest film exposure of the whole frame,
  which the workers measure first (``_peak``) and the caller passes back (``boostMax``);
* with exact grain statistics the grain RNG is seeded per call, so every tile gets
  its own seed offset instead of repeating the same noise field.
"""

from __future__ import annotations

import os
import sys
import threading
from concurrent.futures import ProcessPoolExecutor
from dataclasses import dataclass
from multiprocessing import get_context
from pathlib import Path

import numpy as np

# Exponential kernels are a Gaussian mixture whose widest member is 2.7684 x the decay constant.
_EXP_WIDEST = 2.7684
# Measured on the default look against a whole-frame render: a 0.6 mm margin leaves at most
# 0.2/255 of difference, 1.2 mm 0.05/255. Gaussian-type reaches are scaled to that measurement;
# diffusion-filter kernels are clamped to the image, so they always get their full radius.
_MIN_MARGIN_UM = 900.0
_REACH_TO_MARGIN = 0.3


@dataclass(frozen=True)
class Tile:
    key: str
    x0: int
    y0: int
    x1: int
    y1: int


def grid(width: int, height: int, size: int) -> list[Tile]:
    tiles = []
    for row, y0 in enumerate(range(0, height, size)):
        for column, x0 in enumerate(range(0, width, size)):
            tiles.append(Tile(f"{size}/{column},{row}", x0, y0, min(width, x0 + size), min(height, y0 + size)))
    return tiles


def margin_um(params) -> float:
    """Reach of every spatial effect, in micrometres on the film."""
    from spektrafilm.model import diffusion as diffusion_model

    total = 0.0
    diffusion_radius = 0.0
    camera = params.camera
    for diffusion_filter in (camera.diffusion_filter, params.enlarger.diffusion_filter):
        if diffusion_filter.active and diffusion_filter.strength > 0 and diffusion_filter.spatial_scale > 0:
            overrides = diffusion_model._overrides_from_params(diffusion_filter)
            diffusion_radius += 8.0 * diffusion_model._bloom_max_lambda_um(diffusion_filter.filter_family, overrides) \
                * diffusion_filter.spatial_scale
    total += 3.0 * float(camera.lens_blur_um)

    halation = params.film_render.halation
    if halation.active:
        scatter = float(halation.scatter_spatial_scale) * float(halation.scatter_amount > 0)
        total += 3.0 * scatter * max(max(halation.scatter_core_um), _EXP_WIDEST * max(halation.scatter_tail_um))
        if halation.halation_amount > 0 and max(halation.halation_strength) > 0:
            total += 3.0 * float(halation.halation_spatial_scale) * max(halation.halation_first_sigma_um) \
                * float(np.sqrt(max(halation.halation_n_bounces, 1)))

    couplers = params.film_render.dir_couplers
    if couplers.active and couplers.diffusion_size_um > 0:
        total += 3.0 * float(couplers.diffusion_size_um) + 3.0 * _EXP_WIDEST * float(couplers.diffusion_tail_um)

    grain = params.film_render.grain
    if grain.active:
        total += 3.0 * (float(grain.blur_dye_clouds_um) + float(grain.micro_structure[0]))
    return diffusion_radius + max(_MIN_MARGIN_UM, _REACH_TO_MARGIN * total)


def margin_px(params, pixel_um: float) -> int:
    """Margin in pixels, including the pixel-sized scanner and grain blurs."""
    pixels = margin_um(params) / max(pixel_um, 1e-6)
    scanner = params.scanner
    pixels += 3.0 * float(scanner.lens_blur) + 3.0 * float(scanner.unsharp_mask[0])
    pixels += 3.0 * float(params.film_render.grain.blur) + 3.0 * float(params.enlarger.lens_blur)
    pixels += 3.0 * float(params.print_render.glare.blur)
    return int(np.ceil(pixels)) + 2


def peak_key(look: dict, auto_ev: float, exact: bool) -> str:
    """What the frame's peak film exposure depends on: the stock and the camera settings."""
    import json

    film = look.get("film") or {}
    return json.dumps([film.get("stock"), film.get("channelOrder"), look.get("camera"), round(auto_ev, 4), exact],
                      sort_keys=True)


# -- shared images ------------------------------------------------------------------

class SharedImage:
    """A float32 image in shared memory that worker processes map by name.

    Lives in RAM, never on disk. The engine's resource tracker frees it if the engine
    dies without releasing it; workers attach untracked so they never free it."""

    def __init__(self, image: np.ndarray):
        from multiprocessing import shared_memory

        self.shape = tuple(image.shape)
        self._memory = shared_memory.SharedMemory(create=True, size=max(1, int(np.prod(self.shape)) * 4))
        self.name = self._memory.name
        self.array = np.ndarray(self.shape, dtype=np.float32, buffer=self._memory.buf)
        self.array[:] = image

    def release(self) -> None:
        """Frees the memory once no array still uses it."""
        memory, self._memory = self._memory, None
        if memory is None:
            return
        self.array = None
        try:
            memory.unlink()
        except FileNotFoundError:
            pass
        try:
            memory.close()
        except BufferError:
            pass  # another view is still alive; the mapping goes when it does


# -- inside worker processes ----------------------------------------------------

_state: dict = {"sources": {}, "boost_max": None, "seed_offset": 0}


def _install_patches() -> None:
    """Whole-frame boost normalisation and per-tile grain seeds."""
    import spektrafilm.model.grain as grain_model
    import spektrafilm.runtime.stages.filming as filming_stage
    from spektrafilm.utils import numba_boost_hightlights as boost_module

    original_boost = boost_module.boost_highlights

    def boost(x, boost_ev=0.0, boost_range=0.1, protect_ev=0.0, midgray=0.184, out=None):
        peak = _state["boost_max"]
        if peak is None or boost_ev == 0:
            return original_boost(x, boost_ev, boost_range, protect_ev, midgray, out)
        x = np.ascontiguousarray(np.asarray(x, dtype=np.float64))
        y = np.empty_like(x) if out is None else out
        raw_x0 = float(np.clip(midgray * (2.0 ** protect_ev), 0.0, peak))
        if peak <= 0.0 or raw_x0 >= peak:
            np.copyto(y, x)
            return y
        a = 28.0 ** (1.0 - boost_range)
        x0 = raw_x0 / peak
        denom = np.exp(a * (1.0 - x0)) - a * (1.0 - x0) - 1.0
        k = (2.0 ** boost_ev - 1.0) / denom
        boost_module._boost_curve_kernel(x, y, 1.0 / peak, a, raw_x0, k * peak)
        return y

    filming_stage.boost_highlights = boost

    original_layer = grain_model.layer_particle_model

    def layer(density, *args, seed=None, **kwargs):
        if seed is not None:
            seed = (int(seed) + _state["seed_offset"]) % (2 ** 32)
        return original_layer(density, *args, seed=seed, **kwargs)

    grain_model.layer_particle_model = layer


def _watch_parent() -> None:
    """Exit when the engine is gone, even if it was killed without shutting the pool down."""
    import time

    parent = os.getppid()
    while True:
        time.sleep(2)
        if os.getppid() != parent:
            os._exit(0)


def _worker_init() -> None:
    import warnings

    threading.Thread(target=_watch_parent, daemon=True).start()

    warnings.filterwarnings("ignore")
    import sys

    sys.stdout = sys.stderr
    _install_patches()
    # compile the numba kernels before the first real tile
    from spektrafilm import Simulator
    from .looks import DETAIL, build_params

    Simulator(build_params({}, quality=DETAIL)).process(np.full((16, 16, 3), 0.18))


def _source(name: str, shape: tuple) -> np.ndarray:
    """Maps a SharedImage; keeps the last few so alternating sources stay mapped."""
    from multiprocessing import shared_memory

    sources = _state["sources"]
    entry = sources.get(name)
    if entry is None:
        memory = shared_memory.SharedMemory(name=name, track=False)
        entry = (memory, np.ndarray(shape, dtype=np.float32, buffer=memory.buf))
        sources[name] = entry
        while len(sources) > 3:
            oldest = next(iter(sources))
            old_memory, _ = sources.pop(oldest)
            try:
                old_memory.close()
            except BufferError:
                pass
    return entry[1]


def _peak(job: dict) -> float:
    """Brightest film exposure (before highlight boost) in a tile."""
    from spektrafilm import Simulator
    from .looks import DETAIL, build_params

    source = _source(job["source"], tuple(job["shape"]))
    tile = np.asarray(source[job["y0"]:job["y1"], job["x0"]:job["x1"]], dtype=np.float64) * 2.0 ** job["autoEV"]
    params = build_params(job["look"], quality=DETAIL, exact=job.get("exact", False))
    stage = Simulator(params)._pipeline._filming_stage
    raw = stage._rgb_to_film_raw(tile, color_space=params.io.input_color_space,
                                 apply_cctf_decoding=params.io.input_cctf_decoding)
    return float(np.max(raw)) * 2.0 ** params.camera.exposure_compensation_ev


def _swatch(job: dict) -> np.ndarray:
    """This film's grain on a mid-gray patch, at the photo's full-resolution pixel size."""
    from spektrafilm import Simulator
    from .looks import DETAIL, build_params

    width, height = int(job["width"]), int(job["height"])
    params = build_params(job["look"], quality=DETAIL, exact=job.get("exact", False))
    params.camera.film_format_mm = job["pixelUM"] * max(width, height) / 1000.0
    params.film_render.grain.active = True
    params.film_render.grain.particle_area_um2 = float(job["area"])
    params.film_render.grain.blur = float(job["blur"])
    _state["boost_max"] = None
    _state["seed_offset"] = int(job.get("seed", 0)) * 7919
    patch = np.full((height, width, 3), 0.184, dtype=np.float32)
    simulator = Simulator(params)
    if job.get("collect") == "cmy_film":
        from spektrafilm.runtime.topology import Tap

        return np.asarray(simulator._pipeline.process(patch, collect=Tap.CMY_FILM), dtype=np.float32)
    return np.asarray(simulator.process(patch), dtype=np.float32)


def _render(job: dict) -> dict:
    from spektrafilm import Simulator
    from . import imaging
    from .looks import DETAIL, build_params

    source = _source(job["source"], tuple(job["shape"]))
    height, width = source.shape[:2]
    x0, y0, x1, y1, margin = job["x0"], job["y0"], job["x1"], job["y1"], job["margin"]
    mx0, my0, mx1, my1 = max(0, x0 - margin), max(0, y0 - margin), min(width, x1 + margin), min(height, y1 + margin)
    tile = np.asarray(source[my0:my1, mx0:mx1], dtype=np.float32) * np.float32(2.0 ** job["autoEV"])

    params = build_params(job["look"], quality=DETAIL, exact=job.get("exact", False),
                          output_color_space=job.get("outputColorSpace", "Display P3"))
    params.io.output_cctf_encoding = not job.get("linear", False)
    params.camera.film_format_mm = job["formatMM"] * max(tile.shape[:2]) / max(height, width)
    _state["boost_max"] = job.get("boostMax")
    _state["seed_offset"] = int(job.get("seed", 0)) * 1009
    import time

    started = time.perf_counter()
    rgb = np.asarray(Simulator(params).process(tile), dtype=np.float32)[y0 - my0:y1 - my0, x0 - mx0:x1 - mx0]
    took = time.perf_counter() - started
    print(f"[tile {os.getpid()}] {job['key']} {tile.shape[1]}x{tile.shape[0]} {took:.2f}s", file=sys.stderr, flush=True)
    if job.get("output"):
        imaging.write_rgba16f(Path(job["output"]), rgb)
        return {"key": job["key"], "path": job["output"], "width": rgb.shape[1], "height": rgb.shape[0]}
    return {"key": job["key"], "pixels": rgb}


# -- in the engine process ------------------------------------------------------

class Pool:
    """Worker processes shared by every document in a render engine."""

    def __init__(self, workers: int | None = None):
        cores = os.cpu_count() or 4
        # throughput measured on 12+4 cores peaks at about six workers with two threads each
        self.workers = workers or max(2, min(6, cores // 2))
        self._executor: ProcessPoolExecutor | None = None
        self._lock = threading.Lock()

    def executor(self) -> ProcessPoolExecutor:
        with self._lock:
            if self._executor is None:
                # each worker keeps a couple of numba threads; the pool supplies the parallelism
                os.environ.setdefault("NUMBA_NUM_THREADS", "2")
                os.environ.setdefault("VECLIB_MAXIMUM_THREADS", "2")
                os.environ.setdefault("OMP_NUM_THREADS", "2")
                self._executor = ProcessPoolExecutor(max_workers=self.workers, mp_context=get_context("spawn"),
                                                     initializer=_worker_init)
            return self._executor

    def warm(self) -> None:
        executor = self.executor()
        for _ in range(self.workers):
            executor.submit(os.getpid)

    def shutdown(self) -> None:
        """Stops the workers at once, including any in the middle of a tile."""
        with self._lock:
            if self._executor is not None:
                processes = list((self._executor._processes or {}).values())
                self._executor.shutdown(wait=False, cancel_futures=True)
                for process in processes:
                    process.terminate()
                self._executor = None
