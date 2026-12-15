"""JSON-lines engine server.

Requests arrive one per line on stdin: {"id": 7, "cmd": "lut", ...}
Replies go to stdout:  {"id": 7, "ok": true, ...}
                       {"id": 7, "ok": false, "error": {"code": "...", "message": "..."}}
Events go to stdout:   {"event": "thumb" | "progress", "id": 7, ...}

Pixel payloads are written to files in --workdir and referenced by path; the
app deletes them after reading. A newer lut/thumbs/render request for the same
document supersedes a queued older one (reply code "superseded").

Roles: "interactive" works on a downscaled proxy (open, lut, thumbs);
"render" keeps full resolution (open, render, export).
"""

from __future__ import annotations

import argparse
import json
import os
import sys
import threading
import time
import traceback
from dataclasses import dataclass
from pathlib import Path

import numpy as np

from . import PROTOCOL_VERSION
from . import imaging
from .imaging import RawOptions

# LUT shaper: the app samples the LUT at (log2(x) - LO) / (HI - LO), x = linear ProPhoto proxy value.
SHAPER_LO = -16.0
SHAPER_HI = 4.0
COALESCED = {"lut", "lut_sweep", "thumbs", "refine", "tiles", "curves", "loupe", "grain_strips"}
METERING = ("center_weighted", "matrix", "multi_zone", "partial", "highlight_weighted", "median", "average")


class EngineError(Exception):
    def __init__(self, code: str, message: str):
        super().__init__(message)
        self.code = code


@dataclass
class Document:
    path: str
    image: imaging.LoadedImage
    thumb_source: np.ndarray | None = None
    raw_options: RawOptions | None = None
    full: np.ndarray | None = None
    decode_key: tuple | None = None
    decoded: imaging.LoadedImage | None = None
    lens_options: object | None = None
    # full resolution, decoded in the background into a file the tile workers map
    full_shared: object | None = None  # tiles.SharedImage
    full_ready: threading.Event | None = None
    full_error: str | None = None
    half_shared: object | None = None  # tiles.SharedImage of the half-size image
    peaks: dict | None = None  # highlight boost normalisation per (source, film and camera settings)
    scaled: dict | None = None  # (long edge, from full) -> tiles.SharedImage of downscaled sources
    histogram_source: np.ndarray | None = None


class Engine:
    def __init__(self, workdir: Path, role: str, out):
        self.workdir = workdir
        self.role = role
        self._out = out
        self._out_lock = threading.Lock()
        self._queue: list[dict] = []
        self._cv = threading.Condition()
        self._docs: dict[str, Document] = {}
        self._counter = 0
        self._lut_simulator = None
        self._pool = None
        # full-resolution tiles of the current look, kept across requests while panning
        self._tile_look: str | None = None
        self._tile_futures: dict = {}
        self._tile_jobs: dict[str, dict] = {}

    # transport ---------------------------------------------------------

    def send(self, message: dict) -> None:
        line = json.dumps(message, separators=(",", ":"))
        with self._out_lock:
            self._out.write(line + "\n")
            self._out.flush()

    def _reader(self) -> None:
        for line in sys.stdin:
            line = line.strip()
            if not line:
                continue
            try:
                request = json.loads(line)
            except json.JSONDecodeError:
                continue
            with self._cv:
                self._queue.append(request)
                self._cv.notify()
        with self._cv:
            self._queue.append({"cmd": "__exit__"})
            self._cv.notify()

    def _next_request(self) -> dict:
        with self._cv:
            while True:
                while not self._queue:
                    self._cv.wait()
                request = self._queue.pop(0)
                if request.get("cmd") in COALESCED and self._superseded_locked(request):
                    self.send({"id": request.get("id"), "ok": False, "error": {"code": "superseded", "message": "Superseded"}})
                    continue
                return request

    def _superseded_locked(self, request: dict) -> bool:
        """A queued request of the same kind for the same document makes this one obsolete."""
        def key(r: dict) -> tuple:
            return r.get("cmd"), r.get("doc"), r.get("kind")
        return any(key(r) == key(request) for r in self._queue)

    def has_newer(self, request: dict) -> bool:
        with self._cv:
            return self._superseded_locked(request)

    def serve(self) -> None:
        threading.Thread(target=self._reader, daemon=True).start()
        while True:
            request = self._next_request()
            command = request.get("cmd")
            if command == "__exit__":
                return
            request_id = request.get("id")
            handler = getattr(self, f"cmd_{command}", None)
            started = time.perf_counter()
            try:
                if handler is None:
                    raise EngineError("unknown_command", f"Unknown command {command!r}")
                reply = handler(request) or {}
                self.send({"id": request_id, "ok": True, **reply})
                self._log(f"{command} {time.perf_counter() - started:.2f}s")
            except EngineError as error:
                self._log(f"{command} {error.code} after {time.perf_counter() - started:.2f}s")
                self.send({"id": request_id, "ok": False, "error": {"code": error.code, "message": str(error)}})
            except MemoryError:
                self.send({"id": request_id, "ok": False, "error": {"code": "memory", "message": "Not enough memory for this image."}})
            except Exception as error:  # report and keep serving
                traceback.print_exc(file=sys.stderr)
                self.send({"id": request_id, "ok": False, "error": {"code": "internal", "message": f"{type(error).__name__}: {error}"}})

    # helpers -------------------------------------------------------------

    def _log(self, message: str) -> None:
        print(f"[{self.role}] {message}", file=sys.stderr, flush=True)

    def has_pending_for(self, doc: str, commands: tuple[str, ...], request: dict | None = None) -> bool:
        """Queued work for the document that makes the running request pointless. A request of
        the same command only counts when it is of the same kind (the two loupes coexist)."""
        with self._cv:
            for r in self._queue:
                if r.get("doc") != doc or r.get("cmd") not in commands:
                    continue
                if request is not None and r.get("cmd") == request.get("cmd") and r.get("kind") != request.get("kind"):
                    continue
                return True
            return False

    def pool(self):
        from . import tiles

        if self._pool is None:
            self._pool = tiles.Pool()
        return self._pool

    def _file(self, doc: str, kind: str, ext: str = "bin") -> Path:
        self._counter += 1
        safe = "".join(c for c in doc if c.isalnum() or c in "-_")[:40]
        return self.workdir / f"{safe}-{kind}-{os.getpid()}-{self._counter}.{ext}"

    def _doc(self, request: dict) -> Document:
        doc = self._docs.get(str(request.get("doc")))
        if doc is None:
            raise EngineError("no_document", "The photo is no longer open in the engine.")
        return doc

    # commands --------------------------------------------------------------

    def cmd_hello(self, request: dict) -> dict:
        from .looks import catalog

        return {"protocol": PROTOCOL_VERSION, "role": self.role, "pid": os.getpid(), **catalog()}

    def cmd_warmup(self, request: dict) -> dict:
        from .looks import PREVIEW, build_params
        from spektrafilm import Simulator

        started = time.perf_counter()
        look = {"film": "kodak_portra_400", "paper": "kodak_portra_endura"}
        Simulator(build_params(look, quality=PREVIEW)).process(np.full((8, 8, 3), 0.18))
        return {"seconds": round(time.perf_counter() - started, 3)}

    def cmd_open(self, request: dict) -> dict:
        from spektrafilm.utils.autoexposure import measure_autoexposure_ev
        from skimage.transform import rescale

        path = str(request["path"])
        if not Path(path).is_file():
            raise EngineError("missing_file", f"{Path(path).name} can't be found.")
        from . import lens as lens_module
        import copy

        doc_id = str(request["doc"])
        options = RawOptions.from_json(request.get("raw"))
        lens_options = lens_module.LensOptions.from_json((request.get("raw") or {}).get("lens"))
        started = time.perf_counter()
        previous = self._docs.get(doc_id)
        decode_key = (path, options.key())
        try:
            if previous is not None and previous.decode_key == decode_key and previous.decoded is not None:
                decoded = previous.decoded  # only lens settings changed: skip developing the RAW again
            else:
                decoded = imaging.load_image(path, half_size=True, raw_options=options)
            image = copy.copy(decoded)
            image.pixels, lens_note = lens_module.correct(decoded.pixels, path, lens_options)
            if lens_note:
                image.notes = [*decoded.notes, f"lens: {lens_note}"]
        except (OSError, ValueError, RuntimeError) as error:
            raise EngineError("unreadable", f"{Path(path).name} can't be opened. {error}") from error
        except Exception as error:
            if type(error).__module__.startswith("rawpy"):
                raise EngineError("unreadable", f"{Path(path).name} isn't a RAW format this version can read.") from error
            raise

        reply: dict = {"kind": image.kind, "width": image.full_width, "height": image.full_height,
                       "sourceColorSpace": image.source_color_space, "notes": image.notes}
        if self.role == "interactive":
            proxy = imaging.downscale(image.pixels, int(request.get("proxyMax", 3072)))
            small = proxy if max(proxy.shape[:2]) <= 256 else rescale(proxy, 256 / max(proxy.shape[:2]), channel_axis=2, order=0)
            auto = {}
            for method in METERING:
                try:
                    value = float(measure_autoexposure_ev(small, imaging.WORKING_SPACE, False, method=method))
                except Exception:
                    value = 0.0
                auto[method] = value if np.isfinite(value) else 0.0
            # proxy encoded in the LUT shaper domain, so the app can apply the LUT directly
            encoded = (np.log2(np.fmax(proxy, 2.0 ** SHAPER_LO)) - SHAPER_LO) / (SHAPER_HI - SHAPER_LO)
            proxy_path = self._file(doc_id, "proxy")
            imaging.write_rgba16f(proxy_path, np.clip(encoded, 0.0, 1.0))
            original_path = self._file(doc_id, "original")
            imaging.write_rgba16f(original_path, imaging.display_encode(proxy * np.float32(2.0 ** auto["center_weighted"])))
            reply.update({
                "autoEV": auto,
                "highlights": _highlights(proxy),
                "proxy": {"path": str(proxy_path), "width": proxy.shape[1], "height": proxy.shape[0]},
                "original": {"path": str(original_path), "width": proxy.shape[1], "height": proxy.shape[0]},
            })
            image.pixels = proxy
            doc = Document(path, image, imaging.downscale(proxy, int(request.get("thumbMax", 320))), options)
            doc.histogram_source = imaging.downscale(proxy, 720)
        else:
            doc = Document(path, image, None, options)
        doc.decode_key = decode_key
        doc.decoded = decoded
        doc.lens_options = lens_options
        if self.role == "render":
            from . import tiles

            doc.scaled = {}
            doc.peaks = {}
            doc.half_shared = tiles.SharedImage(image.pixels)
            if previous is not None and previous.full_ready is not None and previous.decode_key == decode_key \
                    and previous.lens_options is not None and previous.lens_options.key() == lens_options.key():
                doc.full, doc.full_shared, doc.full_ready = previous.full, previous.full_shared, previous.full_ready
                doc.full_error = previous.full_error
            else:
                self._start_full_decode(doc_id, doc)
            if previous is not None:
                self._remove_files(previous, keep_full=previous.full_ready is doc.full_ready)
            self.pool().warm()
        self._docs[doc_id] = doc
        reply["seconds"] = round(time.perf_counter() - started, 3)
        return reply

    def cmd_lens_info(self, request: dict) -> dict:
        from . import lens as lens_module

        path = str(request["path"])
        if not Path(path).is_file():
            raise EngineError("missing_file", f"{Path(path).name} can't be found.")
        return lens_module.describe(path)

    def cmd_close(self, request: dict) -> dict:
        doc = self._docs.pop(str(request.get("doc")), None)
        if doc is not None:
            self._forget_tiles()
            self._tile_look = None
            self._remove_files(doc, keep_full=False)
        return {}

    @staticmethod
    def _remove_files(doc: Document, keep_full: bool) -> None:
        """Frees a document's shared images."""
        for shared in [doc.half_shared, *(doc.scaled or {}).values()]:
            if shared is not None:
                shared.release()
        doc.half_shared, doc.scaled = None, {}
        if not keep_full and doc.full_ready is not None:
            ready = doc.full_ready

            def release_when_decoded() -> None:
                ready.wait()
                if doc.full_shared is not None:
                    doc.full = None
                    doc.full_shared.release()
                    doc.full_shared = None

            threading.Thread(target=release_when_decoded, daemon=True).start()

    def release_all(self) -> None:
        for doc in list(self._docs.values()):
            self._remove_files(doc, keep_full=False)
            if doc.full_shared is not None:
                doc.full_shared.release()
        self._docs.clear()

    def cmd_lut(self, request: dict) -> dict:
        from .looks import PREVIEW, build_params
        from spektrafilm import Simulator

        size = int(request.get("size", 32))
        if size < 2 or size > 128:
            raise EngineError("bad_request", "LUT size out of range")
        auto_ev = float(request.get("autoEV", 0.0))
        params = build_params(request["look"], quality=PREVIEW)
        started = time.perf_counter()
        if self._lut_simulator is None:
            self._lut_simulator = Simulator(params)
        else:
            self._lut_simulator.update_params(params)
        axis = np.linspace(0.0, 1.0, size)
        blue, green, red = np.meshgrid(axis, axis, axis, indexing="ij")  # blue slowest, red fastest (Core Image cube order)
        encoded = np.stack([red, green, blue], axis=-1).reshape(size * size, size, 3)
        linear = np.exp2(SHAPER_LO + encoded * (SHAPER_HI - SHAPER_LO)) * (2.0 ** auto_ev)
        try:
            table = np.asarray(self._lut_simulator.process(linear), dtype=np.float32).reshape(-1, 3)
        except Exception:
            self._lut_simulator = None
            raise
        cube = np.ones((table.shape[0], 4), dtype=np.float32)
        cube[:, :3] = np.clip(table, 0.0, 1.0)
        path = self._file(str(request.get("doc", "lut")), f"lut{size}")
        cube.tofile(path)
        return {"path": str(path), "size": size, "seconds": round(time.perf_counter() - started, 3)}

    def cmd_curves(self, request: dict) -> dict:
        """The film's characteristic curves and where the photo's exposures fall on them.

        Exposure compensation and contrast are left out (0 EV, gamma 1): the app applies
        both itself while dragging, so the instrument follows the pointer without waiting."""
        import copy
        from spektrafilm import Simulator
        from spektrafilm.runtime.topology import Tap
        from .looks import PREVIEW, build_params

        doc = self._doc(request)
        look = copy.deepcopy(request["look"])
        look.setdefault("camera", {})["compensationEV"] = 0.0
        look.setdefault("film", {})["gamma"] = 1.0
        simulator = Simulator(build_params(look, quality=PREVIEW))
        film = simulator._pipeline._filming_stage._film
        log_exposure = np.asarray(film.data.log_exposure, dtype=np.float64)
        density = np.asarray(film.data.density_curves, dtype=np.float64)

        source = doc.histogram_source if doc.histogram_source is not None else doc.thumb_source
        exposed = np.asarray(simulator._pipeline.process(source * (2.0 ** float(request.get("autoEV", 0.0))),
                                                         collect=Tap.LOG_E_FILM), dtype=np.float64)
        lo, hi, count = -3.0, 3.0, 180
        histogram = [np.histogram(np.clip(exposed[..., c], lo, hi), bins=count, range=(lo, hi))[0].tolist() for c in range(3)]

        def clean(values: np.ndarray) -> list:
            return [None if not np.isfinite(v) else round(float(v), 5) for v in values]

        return {
            "logExposure": clean(log_exposure),
            "density": [clean(density[:, c]) for c in range(3)],
            "positive": film.info.type == "positive",
            "histogram": {"lo": lo, "hi": hi, "bins": histogram},
        }

    def _bake_cube(self, look: dict, size: int, auto_ev: float) -> np.ndarray:
        from .looks import PREVIEW, build_params
        from spektrafilm import Simulator

        params = build_params(look, quality=PREVIEW)
        if self._lut_simulator is None:
            self._lut_simulator = Simulator(params)
        else:
            self._lut_simulator.update_params(params)
        axis = np.linspace(0.0, 1.0, size)
        blue, green, red = np.meshgrid(axis, axis, axis, indexing="ij")
        encoded = np.stack([red, green, blue], axis=-1).reshape(size * size, size, 3)
        linear = np.exp2(SHAPER_LO + encoded * (SHAPER_HI - SHAPER_LO)) * (2.0 ** auto_ev)
        try:
            table = np.asarray(self._lut_simulator.process(linear), dtype=np.float32).reshape(-1, 3)
        except Exception:
            self._lut_simulator = None
            raise
        cube = np.ones((table.shape[0], 4), dtype=np.float32)
        cube[:, :3] = np.clip(table, 0.0, 1.0)
        return cube

    def cmd_lut_sweep(self, request: dict) -> dict:
        """Cubes for one or two settings across their ranges, nearest to the current values first,
        each sent as it is baked: the app blends neighbours while those settings are dragged."""
        import copy

        size = int(request.get("size", 32))
        auto_ev = float(request.get("autoEV", 0.0))
        paths = [list(path) for path in request["paths"]]
        points = [[float(v) for v in point] for point in request["points"]]
        current = [float(v) for v in request["current"]]
        spans = [max(1e-9, max(p[i] for p in points) - min(p[i] for p in points)) for i in range(len(paths))]
        order = sorted(range(len(points)),
                       key=lambda k: sum(((points[k][i] - current[i]) / spans[i]) ** 2 for i in range(len(paths))))
        baked = 0
        for index in order:
            if self.has_newer(request):
                raise EngineError("superseded", "Superseded")
            look = copy.deepcopy(request["look"])
            for path, value in zip(paths, points[index]):
                node = look
                for key in path[:-1]:
                    node = node.setdefault(key, {})
                node[path[-1]] = value
            cube = self._bake_cube(look, size, auto_ev)
            target = self._file(str(request.get("doc", "lut")), f"sweep{size}")
            cube.tofile(target)
            self.send({"event": "cube", "id": request.get("id"), "point": points[index], "path": str(target), "size": size})
            baked += 1
        return {"count": baked}

    def cmd_thumbs(self, request: dict) -> dict:
        from .looks import PREVIEW, build_params
        from spektrafilm import Simulator

        doc = self._doc(request)
        source = doc.thumb_source * np.float32(2.0 ** float(request.get("autoEV", 0.0)))
        rendered = 0
        for item in request.get("items", []):
            if self.has_newer(request):
                raise EngineError("superseded", "Superseded")
            rgb = np.asarray(Simulator(build_params(item["look"], quality=PREVIEW)).process(source))
            path = self._file(str(request["doc"]), "thumb")
            imaging.write_rgba8(path, rgb)
            self.send({"event": "thumb", "id": request.get("id"), "key": item["key"],
                       "path": str(path), "width": rgb.shape[1], "height": rgb.shape[0]})
            rendered += 1
        return {"count": rendered}

    # exact renders ---------------------------------------------------------

    def _start_full_decode(self, doc_id: str, doc: Document) -> None:
        from . import lens as lens_module
        from . import tiles

        doc.full_ready = threading.Event()

        def decode() -> None:
            started = time.perf_counter()
            try:
                full = imaging.load_image(doc.path, half_size=False, raw_options=doc.raw_options or RawOptions()).pixels
                if doc.lens_options is not None:
                    full, _ = lens_module.correct(full, doc.path, doc.lens_options)
                shared = tiles.SharedImage(full)
                del full
                doc.full, doc.full_shared = shared.array, shared
                self._log(f"full resolution {shared.shape[1]}x{shared.shape[0]} in {time.perf_counter() - started:.1f}s")
            except Exception as error:  # reported to whoever waits for it
                doc.full_error = f"{type(error).__name__}: {error}"
                traceback.print_exc(file=sys.stderr)
            finally:
                doc.full_ready.set()

        threading.Thread(target=decode, name="full-decode", daemon=True).start()

    def _ensure_full(self, doc: Document, request: dict | None = None, supersede: tuple[str, ...] = ()) -> None:
        if doc.full_ready is None:
            self._start_full_decode(str(request.get("doc") if request else "doc"), doc)
        while not doc.full_ready.wait(0.1):
            if request is not None and supersede and self.has_pending_for(request.get("doc"), supersede):
                raise EngineError("superseded", "Superseded")
        if doc.full_error:
            raise EngineError("unreadable", f"The full-resolution image couldn't be developed. {doc.full_error}")

    def _scaled_source(self, doc: Document, request: dict, size: int) -> tuple[str, tuple]:
        """A downscaled copy of the best available image, as a file the workers can map."""
        from_full = size > max(doc.image.pixels.shape[:2])
        if from_full:
            self._ensure_full(doc, request, ("refine", "tiles", "export", "close"))
        key = (size, from_full or (doc.full_ready is not None and doc.full_ready.is_set() and doc.full_shared is not None))
        cached = doc.scaled.get(key)
        if cached is not None:
            return cached.name, cached.shape
        use_full = key[1]
        base = doc.full if use_full else doc.image.pixels
        from . import tiles

        shared = tiles.SharedImage(imaging.downscale(base, size))
        for old in doc.scaled.values():
            old.release()
        doc.scaled = {key: shared}
        return shared.name, shared.shape

    def _jobs(self, request: dict, source: str, shape: tuple, tile_list, *, output_kind: str | None) -> list[dict]:
        from . import tiles
        from .looks import DETAIL, build_params

        doc = self._doc(request)
        look = request["look"]
        exact = bool(request.get("exact", False))
        auto_ev = float(request.get("autoEV", 0.0))
        params = build_params(look, quality=DETAIL, exact=exact)
        format_mm = float(params.camera.film_format_mm)
        pixel_um = format_mm * 1000.0 / max(shape[:2])
        margin = tiles.margin_px(params, pixel_um)
        peak = self._boost_peak(request, doc, params, look, auto_ev, exact)
        jobs = []
        for index, tile in enumerate(tile_list):
            job = {"key": tile.key, "source": source, "shape": list(shape), "look": look, "exact": exact,
                   "autoEV": auto_ev, "formatMM": format_mm, "boostMax": peak, "seed": index + 1, "margin": margin,
                   "x0": tile.x0, "y0": tile.y0, "x1": tile.x1, "y1": tile.y1}
            if output_kind:
                job["output"] = str(self._file(str(request["doc"]), output_kind))
            jobs.append(job)
        return jobs

    def _boost_peak(self, request: dict, doc: Document, params, look: dict, auto_ev: float, exact: bool) -> float | None:
        """Highlight boost normalises by the frame's brightest film exposure; measure it on the
        largest image available so tiles and previews boost exactly like the export."""
        from . import tiles

        halation = params.film_render.halation
        if not halation.active or halation.boost_ev <= 0:
            return None
        full = doc.full_ready is not None and doc.full_ready.is_set() and doc.full_shared is not None
        source, shape = (doc.full_shared.name, doc.full.shape) if full else (doc.half_shared.name, doc.image.pixels.shape)
        key = (source, tiles.peak_key(look, auto_ev, exact))
        if key not in doc.peaks:
            height, width = shape[:2]
            jobs = [{"source": source, "shape": list(shape), "look": look, "exact": exact, "autoEV": auto_ev,
                     "x0": t.x0, "y0": t.y0, "x1": t.x1, "y1": t.y1} for t in tiles.grid(width, height, 1024)]
            doc.peaks[key] = max(self.pool().executor().map(_peak_job, jobs))
        return doc.peaks[key]

    def _run(self, request: dict, jobs: list[dict], supersede: tuple[str, ...], on_result) -> None:
        """Runs jobs on the pool, nearest first; stops early when newer work arrives."""
        from concurrent.futures import FIRST_COMPLETED, wait

        executor = self.pool().executor()
        from . import tiles as _tiles  # noqa: F401  (workers import it by name)

        futures = {executor.submit(_render_job, job): job for job in jobs}
        pending = set(futures)
        try:
            while pending:
                done, pending = wait(pending, timeout=0.1, return_when=FIRST_COMPLETED)
                for future in done:
                    on_result(future.result())
                if pending and supersede and self.has_pending_for(request.get("doc"), supersede, request):
                    raise EngineError("superseded", "Superseded")
        finally:
            for future in pending:
                if not future.cancel():
                    future.add_done_callback(_discard_output)

    def cmd_refine(self, request: dict) -> dict:
        """Every effect (grain, halation, diffusion, blur) for the whole frame at screen resolution."""
        from . import tiles

        doc = self._doc(request)
        size = int(request.get("size", 2048))
        source, shape = self._scaled_source(doc, request, size)
        height, width = shape[:2]
        # a few tiles per worker keeps every core busy without much margin overhead
        side = int(np.ceil(max(height, width) / max(2, int(np.ceil(np.sqrt(self.pool().workers * 1.5))))))
        jobs = self._jobs(request, source, shape, tiles.grid(width, height, max(256, side)), output_kind=None)
        canvas = np.empty((height, width, 3), dtype=np.float32)
        lookup = {job["key"]: job for job in jobs}

        def place(result: dict) -> None:
            job = lookup[result["key"]]
            canvas[job["y0"]:job["y1"], job["x0"]:job["x1"]] = result["pixels"]

        started = time.perf_counter()
        self._run(request, jobs, ("refine", "export", "close"), place)
        path = self._file(str(request["doc"]), "refined")
        imaging.write_rgba16f(path, canvas)
        return {"path": str(path), "width": width, "height": height, "seconds": round(time.perf_counter() - started, 3)}

    def _forget_tiles(self) -> None:
        for future in self._tile_futures.values():
            if not future.cancel():
                future.add_done_callback(_discard_output)
        self._tile_futures, self._tile_jobs = {}, {}

    def cmd_tiles(self, request: dict) -> dict:
        """Full-resolution tiles covering a region (rect in 0..1, unrotated), streamed as they finish.

        Tiles already rendering for the same look are picked up rather than started again,
        so panning never throws work away; a new look cancels whatever hasn't started."""
        import json
        from concurrent.futures import FIRST_COMPLETED, wait
        from . import tiles

        doc = self._doc(request)
        if doc.full_ready is None or not doc.full_ready.is_set():
            if doc.full_ready is None:
                self._start_full_decode(str(request["doc"]), doc)
            return {"pending": True}
        self._ensure_full(doc, request)
        height, width = doc.full.shape[:2]
        size = self._tile_size(request, doc.full.shape)
        look_key = json.dumps([request.get("doc"), request["look"], float(request.get("autoEV", 0.0)),
                               bool(request.get("exact", False)), size, doc.full_shared.name], sort_keys=True)
        if look_key != self._tile_look:
            self._forget_tiles()
            self._tile_look = look_key

        rect = request["rect"]
        rx0, ry0 = float(rect["x"]) * width, float(rect["y"]) * height
        rx1, ry1 = rx0 + float(rect["w"]) * width, ry0 + float(rect["h"]) * height
        have = set(request.get("have") or [])
        wanted = [t for t in tiles.grid(width, height, size)
                  if t.key not in have and t.x1 > rx0 and t.x0 < rx1 and t.y1 > ry0 and t.y0 < ry1]
        cx, cy = (rx0 + rx1) / 2, (ry0 + ry1) / 2
        wanted.sort(key=lambda t: ((t.x0 + t.x1) / 2 - cx) ** 2 + ((t.y0 + t.y1) / 2 - cy) ** 2)
        fresh = [t for t in wanted if t.key not in self._tile_futures]
        executor = self.pool().executor()
        for job in self._jobs(request, doc.full_shared.name, doc.full.shape, fresh, output_kind="tile"):
            self._tile_jobs[job["key"]] = job
            self._tile_futures[job["key"]] = executor.submit(_render_job, job)
        waiting = {self._tile_futures[t.key]: t.key for t in wanted}
        request_id = request.get("id")
        started = time.perf_counter()
        pending = set(waiting)
        while pending:
            done, pending = wait(pending, timeout=0.1, return_when=FIRST_COMPLETED)
            for future in done:
                key = waiting[future]
                job = self._tile_jobs.pop(key, None)
                self._tile_futures.pop(key, None)
                if future.cancelled() or job is None:
                    continue
                result = future.result()
                self.send({"event": "tile", "id": request_id, "key": key, "path": result["path"],
                           "width": result["width"], "height": result["height"],
                           "rect": {"x": job["x0"] / width, "y": job["y0"] / height,
                                    "w": (job["x1"] - job["x0"]) / width, "h": (job["y1"] - job["y0"]) / height}})
            if pending and self.has_pending_for(request.get("doc"), ("tiles",)):
                raise EngineError("superseded", "Superseded")  # the next request collects the rest
            if pending and self.has_pending_for(request.get("doc"), ("refine", "export", "close")):
                for future in pending:
                    future.cancel()  # running tiles finish and wait for the next request
                for key in [k for k, f in self._tile_futures.items() if f.cancelled()]:
                    self._tile_futures.pop(key, None)
                    self._tile_jobs.pop(key, None)
                raise EngineError("superseded", "Superseded")
        return {"count": len(wanted), "width": width, "height": height, "tileSize": size,
                "seconds": round(time.perf_counter() - started, 3)}

    def _tile_size(self, request: dict, shape: tuple) -> int:
        """1024 px tiles, larger when a long kernel (diffusion filters) needs a wide margin."""
        from . import tiles
        from .looks import DETAIL, build_params

        params = build_params(request["look"], quality=DETAIL)
        margin = tiles.margin_px(params, float(params.camera.film_format_mm) * 1000.0 / max(shape[:2]))
        return int(max(1024, min(4096, 2 * margin)))

    def cmd_loupe(self, request: dict) -> dict:
        """An exact full-resolution render of a small region around a point (0..1, unrotated)."""
        from . import tiles

        doc = self._doc(request)
        if doc.full_ready is None or not doc.full_ready.is_set():
            if doc.full_ready is None:
                self._start_full_decode(str(request["doc"]), doc)
            return {"pending": True}  # the app asks again; nothing queues behind a wait
        self._ensure_full(doc, request)
        height, width = doc.full.shape[:2]
        w, h = int(request.get("width", 256)), int(request.get("height", 128))
        cx, cy = float(request["x"]) * width, float(request["y"]) * height
        x0 = int(np.clip(round(cx - w / 2), 0, max(0, width - w)))
        y0 = int(np.clip(round(cy - h / 2), 0, max(0, height - h)))
        tile = tiles.Tile("loupe", x0, y0, min(width, x0 + w), min(height, y0 + h))
        jobs = self._jobs(request, doc.full_shared.name, doc.full.shape, [tile], output_kind="loupe")
        result: dict = {}
        self._run(request, jobs, ("loupe", "close"), result.update)
        return {"path": result["path"], "width": result["width"], "height": result["height"],
                "rect": {"x": x0 / width, "y": y0 / height, "w": (tile.x1 - x0) / width, "h": (tile.y1 - y0) / height}}

    def cmd_grain_strips(self, request: dict) -> dict:
        """Two strips of this film's real grain on mid-gray: crystal size from fine to coarse
        at the current softness, and softness from crisp to soft at the current size.
        Neighbouring swatches cross-fade with their contrast kept, so each strip is seamless."""
        doc = self._doc(request)
        width, height = int(request.get("width", 504)), int(request.get("height", 56))
        look = request["look"]
        grain = (look.get("film") or {}).get("grain") or {}
        area, blur = float(grain.get("particleArea", 0.2)), float(grain.get("blur", 0.65))
        format_mm = float((look.get("camera") or {}).get("formatMM", 36.0))
        if doc.full_ready is not None and doc.full_ready.is_set() and doc.full is not None:
            long_edge = max(doc.full.shape[:2])
        else:
            long_edge = 2 * max(doc.image.pixels.shape[:2])  # the half-size image's full resolution
        pixel_um = format_mm * 1000.0 / long_edge
        sizes = np.geomspace(0.02, 1.0, 5)
        blurs = np.linspace(0.0, 2.0, 5)
        jobs = [{"look": look, "exact": bool(request.get("exact", False)), "width": width, "height": height,
                 "pixelUM": pixel_um, "area": float(a), "blur": blur, "seed": i} for i, a in enumerate(sizes)]
        jobs += [{"look": look, "exact": bool(request.get("exact", False)), "width": width, "height": height,
                  "pixelUM": pixel_um, "area": area, "blur": float(b), "seed": 10 + i} for i, b in enumerate(blurs)]
        layer_height = int(request.get("layerHeight", 20))
        jobs.append({"look": look, "exact": bool(request.get("exact", False)), "width": width, "height": layer_height,
                     "pixelUM": pixel_um, "area": area, "blur": blur, "seed": 20, "collect": "cmy_film"})
        results = list(self.pool().executor().map(_swatch_job, jobs))
        swatches, density = results[:10], results[10]

        def strip(images: list) -> np.ndarray:
            stack = np.stack(images)  # swatch, y, x, rgb
            position = np.linspace(0, len(images) - 1, width)
            low = np.floor(position).astype(int).clip(0, len(images) - 2)
            weight = (position - low)[None, :, None]
            columns = np.arange(width)
            a, b = stack[low, :, columns].transpose(1, 0, 2), stack[low + 1, :, columns].transpose(1, 0, 2)
            mean = 0.5 * (a.mean(axis=(0, 1), keepdims=True) + b.mean(axis=(0, 1), keepdims=True))
            mixed = (1 - weight) * a + weight * b
            # averaging two independent grain fields lowers their contrast; restore it
            gain = 1.0 / np.sqrt((1 - weight) ** 2 + weight ** 2)
            return np.clip(mean + (mixed - mean) * gain, 0, 1).astype(np.float32)

        reply = {}
        for name, images in (("size", swatches[:5]), ("softness", swatches[5:])):
            path = self._file(str(request["doc"]), f"strip-{name}")
            imaging.write_rgba16f(path, strip(images))
            reply[name] = {"path": str(path), "width": width, "height": height}

        # each layer's grain is a cloud of dye: its density around the mean, in the dye's colour,
        # yellow (blue-sensitive) on top, then magenta (green), then cyan (red), as the layers are coated
        dyes = {2: (0.98, 0.84, 0.16), 1: (0.92, 0.22, 0.66), 0: (0.08, 0.76, 0.92)}
        bands = []
        rms = {}
        for channel in (2, 1, 0):
            layer = density[..., channel]
            deviation = layer - layer.mean()
            rms[channel] = float(deviation.std())
            t = np.clip(0.42 + deviation * 3.2, 0, 1)[..., None]
            bands.append((t * np.array(dyes[channel], dtype=np.float32)).astype(np.float32))
        path = self._file(str(request["doc"]), "strip-layers")
        imaging.write_rgba16f(path, np.concatenate(bands, axis=0))
        reply["layers"] = {"path": str(path), "width": width, "height": layer_height * 3}
        # RMS granularity in the datasheet convention: density standard deviation × 1000
        reply["rms"] = [round(rms[c] * 1000, 1) for c in (0, 1, 2)]
        return reply

    def cmd_prepare_full(self, request: dict) -> dict:
        doc = self._doc(request)
        started = time.perf_counter()
        self._ensure_full(doc, request)
        height, width = doc.full.shape[:2]
        return {"width": width, "height": height, "seconds": round(time.perf_counter() - started, 3)}

    def cmd_export(self, request: dict) -> dict:
        from .looks import build_params
        from spektrafilm import Simulator
        from spektrafilm.utils.io import read_image_metadata, save_image_oiio, write_image_metadata

        doc = self._doc(request)
        request_id = request.get("id")
        destination = Path(request["path"])
        color_space = str(request.get("colorSpace", "Display P3"))
        file_format = str(request.get("format", "tiff16"))
        linear = bool(request.get("linear", False))
        metadata = read_image_metadata(str(request.get("metadataSource") or doc.path)) if request.get("copyMetadata", True) else None

        self.send({"event": "progress", "id": request_id, "stage": "develop", "step": 0})
        self._ensure_full(doc, request)
        scan_resolution = float(((request["look"].get("scan") or {}).get("resolution", 1.0)))
        if abs(scan_resolution - 1.0) < 1e-6:
            rgb = self._export_tiled(request, doc)
            return self._save_export(request, doc, rgb, metadata, color_space, file_format, linear, destination)
        source = doc.full * np.float32(2.0 ** float(request.get("autoEV", 0.0)))
        turns = int(request.get("quarterTurns", 0)) % 4
        if turns:
            source = np.ascontiguousarray(np.rot90(source, k=-turns))

        params = build_params(request["look"], quality="export", output_color_space=color_space,
                              exact=bool(request.get("exact", False)))
        params.io.output_cctf_encoding = not linear
        simulator = Simulator(params)
        pipeline = simulator._pipeline
        original_record = pipeline._record_node_timing
        fired: list[str] = []

        def record(node, elapsed):
            original_record(node, elapsed)
            fired.append(node.label)
            self.send({"event": "progress", "id": request_id, "stage": node.label, "step": len(fired)})

        pipeline._record_node_timing = record
        started = time.perf_counter()
        rgb = np.asarray(simulator.process(source))
        del source

        self.send({"event": "progress", "id": request_id, "stage": "save", "step": len(fired) + 1})
        return self._save_export(request, doc, rgb, metadata, color_space, file_format, linear, destination, started)

    def _export_tiled(self, request: dict, doc: Document) -> np.ndarray:
        from . import tiles

        height, width = doc.full.shape[:2]
        look = dict(request["look"])
        jobs = self._jobs({**request, "look": look}, doc.full_shared.name, doc.full.shape,
                          tiles.grid(width, height, self._tile_size(request, doc.full.shape)), output_kind=None)
        for job in jobs:
            job["outputColorSpace"] = str(request.get("colorSpace", "Display P3"))
            job["linear"] = bool(request.get("linear", False))
        canvas = np.empty((height, width, 3), dtype=np.float32)
        lookup = {job["key"]: job for job in jobs}
        done = [0]
        request_id = request.get("id")

        def place(result: dict) -> None:
            job = lookup[result["key"]]
            canvas[job["y0"]:job["y1"], job["x0"]:job["x1"]] = result["pixels"]
            done[0] += 1
            self.send({"event": "progress", "id": request_id, "stage": "tiles", "step": done[0], "total": len(jobs)})

        self._run(request, jobs, (), place)
        turns = int(request.get("quarterTurns", 0)) % 4
        return np.ascontiguousarray(np.rot90(canvas, k=-turns)) if turns else canvas

    def _save_export(self, request, doc, rgb, metadata, color_space, file_format, linear, destination, started=None) -> dict:
        request_id = request.get("id")
        started = started or time.perf_counter()
        self.send({"event": "progress", "id": request_id, "stage": "save", "step": -1})
        suffix = destination.suffix or {"jpeg": ".jpg", "png": ".png", "exr": ".exr"}.get(file_format, ".tif")
        temporary = destination.with_name(f".{destination.stem}.spektrafilm-partial{suffix}")
        bit_depth = {"tiff16": 16, "exr": 16, "tiff8": 8}.get(file_format, 8)
        note = None
        try:
            save_image_oiio(str(temporary), rgb, bit_depth=bit_depth, color_space=color_space, cctf_encoding=not linear)
            if metadata is not None:
                try:
                    write_image_metadata(str(temporary), metadata, saving_color_space=color_space, saving_cctf_encoding=not linear)
                except Exception as error:
                    note = f"Metadata wasn't copied: {error}"
            os.replace(temporary, destination)
        except OSError as error:
            temporary.unlink(missing_ok=True)
            raise EngineError("write_failed", f"Couldn't write {destination.name}. {error.strerror or error}") from error
        return {"path": str(destination), "width": rgb.shape[1], "height": rgb.shape[0],
                "seconds": round(time.perf_counter() - started, 3), "note": note}


def main() -> None:
    parser = argparse.ArgumentParser()
    parser.add_argument("--workdir", required=True)
    parser.add_argument("--role", choices=("interactive", "render"), default="interactive")
    args = parser.parse_args()

    protocol_out = sys.stdout
    sys.stdout = sys.stderr  # library prints must never reach the protocol stream
    workdir = Path(args.workdir)
    workdir.mkdir(parents=True, exist_ok=True)
    engine = Engine(workdir, args.role, protocol_out)
    engine.send({"event": "ready", "role": args.role, "protocol": PROTOCOL_VERSION, "pid": os.getpid()})
    try:
        engine.serve()
    finally:
        engine.release_all()
        if engine._pool is not None:
            engine._pool.shutdown()
    os._exit(0)


if __name__ == "__main__":
    main()


def _highlights(image: np.ndarray, count: int = 3) -> list:
    """The brightest spots of the frame (normalised x, y), apart from each other: where halation shows."""
    from scipy.ndimage import gaussian_filter, maximum_filter

    small = imaging.downscale(image, 640)
    luminance = gaussian_filter(small @ np.array([0.2, 0.7, 0.1], dtype=np.float32), 1.0)
    height, width = luminance.shape
    # a bright point against a darker surround: in stops above its neighbourhood, weighted by brightness
    surround = gaussian_filter(luminance, max(height, width) / 40)
    score = np.log2(np.maximum(luminance, 1e-6) / np.maximum(surround, 1e-6)) * np.log2(1 + luminance / max(np.median(luminance), 1e-6))
    peaks = (score == maximum_filter(score, size=max(9, max(height, width) // 12))) & (score > 0)
    ys, xs = np.nonzero(peaks)
    order = np.argsort(score[ys, xs])[::-1]
    found: list = []
    for index in order:
        x, y = (xs[index] + 0.5) / width, (ys[index] + 0.5) / height
        if all(abs(x - fx) > 0.08 or abs(y - fy) > 0.08 for fx, fy in found):
            found.append((round(float(x), 4), round(float(y), 4)))
        if len(found) == count:
            break
    return [list(point) for point in found]


def _swatch_job(job: dict) -> np.ndarray:
    from . import tiles

    return tiles._swatch(job)


def _discard_output(future) -> None:
    """A tile nobody will collect: delete its file."""
    try:
        result = future.result()
    except BaseException:
        return
    if isinstance(result, dict) and result.get("path"):
        Path(result["path"]).unlink(missing_ok=True)


def _render_job(job: dict) -> dict:
    from . import tiles

    return tiles._render(job)


def _peak_job(job: dict) -> float:
    from . import tiles

    return tiles._peak(job)
