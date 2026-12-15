"""Renders the prototype canvas for every film stock (exact spectral services, no LUT shortcuts)."""
import sys
from pathlib import Path
import numpy as np
from PIL import Image
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "engine"))
from spektrafilm_engine import imaging
from spektrafilm_engine.looks import PREVIEW, build_params, catalog
from spektrafilm import Simulator
from spektrafilm.utils.autoexposure import measure_autoexposure_ev
src, out = sys.argv[1], Path(sys.argv[2])
img = imaging.load_image(src, half_size=True, raw_options=imaging.RawOptions())
proxy = imaging.downscale(img.pixels, 2000)
ev = float(measure_autoexposure_ev(imaging.downscale(proxy, 256), "ProPhoto RGB", False))
for film in catalog()["films"]:
    p = build_params({"film": film["id"], "paper": film["targetPrint"] or "kodak_portra_endura"}, quality=PREVIEW, output_color_space="sRGB")
    p.settings.use_enlarger_lut = False; p.settings.use_scanner_lut = False
    rgb = np.asarray(Simulator(p).process(proxy * 2**ev))
    Image.fromarray(np.clip(np.round(rgb*255),0,255).astype(np.uint8)).save(out / f"canvas-{film['id']}.png")
    print(film["id"], flush=True)
