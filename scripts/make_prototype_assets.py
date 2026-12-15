"""Renders a photo through spektrafilm into PNGs used by the UI prototype."""
import json, sys
from pathlib import Path
import numpy as np
from PIL import Image
sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "engine"))
from spektrafilm_engine import imaging
from spektrafilm_engine.looks import PREVIEW, build_params, catalog
from spektrafilm import Simulator
from spektrafilm.utils.autoexposure import measure_autoexposure_ev
import colour

src, out = sys.argv[1], Path(sys.argv[2]); out.mkdir(parents=True, exist_ok=True)
img = imaging.load_image(src, half_size=True, raw_options=imaging.RawOptions())
proxy = imaging.downscale(img.pixels, 2400)
ev = float(measure_autoexposure_ev(imaging.downscale(proxy, 256), "ProPhoto RGB", False))
def save(rgb, name): Image.fromarray(np.clip(np.round(np.asarray(rgb)*255),0,255).astype(np.uint8)).save(out/name)
look = {"film": "kodak_portra_400", "paper": "kodak_portra_endura"}
save(Simulator(build_params(look, quality=PREVIEW, output_color_space="sRGB")).process(proxy * 2**ev), "canvas.png")
orig = colour.RGB_to_RGB(np.clip(proxy * 2**ev, 0, None), "ProPhoto RGB", "sRGB", apply_cctf_encoding=True)
save(np.clip(orig, 0, 1), "original.png")
cat = catalog(); small = imaging.downscale(proxy, 300) * 2**ev
for film in cat["films"]:
    l = {"film": film["id"], "paper": film["targetPrint"] or "kodak_portra_endura"}
    save(Simulator(build_params(l, quality=PREVIEW, output_color_space="sRGB")).process(small), f"thumb-{film['id']}.png")
for paper in cat["papers"]:
    l = {"film": "kodak_portra_400", "paper": paper["id"]}
    save(Simulator(build_params(l, quality=PREVIEW, output_color_space="sRGB")).process(small), f"thumb-paper-{paper['id']}.png")
(out/"catalog.json").write_text(json.dumps(cat, indent=1))
print("autoEV", ev, "proxy", proxy.shape)
