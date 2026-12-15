"""Translate the app's look description into spektrafilm runtime params.

A look (JSON from the app):
{
  "film": "kodak_portra_400", "paper": "kodak_portra_endura",
  "exposure": {"ev": 0.0, "printStops": 0.0, "printCompensation": true},
  "filter": {"y": 0.0, "m": 0.0},
  "formatMM": 36.0,
  "grain": {"on": true, "size": 0.2, "softness": 0.65},
  "halation": {"on": true, "amount": 1.0, "spread": 1.0},
  "couplers": {"on": true, "amount": 1.0},
  "diffusion": {"on": false, "family": "black_pro_mist", "strength": 0.5},
  "sharpen": 0.7,
  "showNegative": false
}
Auto exposure is resolved by the app's engine once per photo (autoEV) and
always passed explicitly, so previews, detail tiles and exports agree.
"""

from __future__ import annotations

import re
from functools import lru_cache

from spektrafilm import digest_params, init_params
from spektrafilm.model.stocks import FilmStocks, PrintPapers
from spektrafilm.profiles.io import load_profile
from spektrafilm.runtime.params_builder import clone_runtime_params
from spektrafilm.runtime.params_schema import RuntimePhotoParams

from .imaging import WORKING_SPACE

PREVIEW = "preview"  # per-pixel only, LUT-accelerated spectral services
DETAIL = "detail"  # every effect


def catalog() -> dict:
    def describe(stock_id: str) -> dict:
        info = load_profile(stock_id).info
        name = info.name or stock_id
        speed = re.search(r"(?<!\d)(\d{2,4})(?=[A-Z]{0,2}\b)", name)
        return {
            "id": stock_id,
            "name": name,
            "type": info.type,
            "support": info.support,
            "use": info.use,
            "targetPrint": info.target_print,
            "speed": int(speed.group(1)) if (speed and info.support == "film" and info.use == "still") else None,
        }

    from spektrafilm.model import diffusion

    def film_defaults(stock_id: str) -> dict:
        params = _stock_defaults(stock_id, "kodak_portra_endura")
        halation = params.film_render.halation
        couplers = params.film_render.dir_couplers
        return {
            "halationStrength": list(halation.halation_strength),
            "halationFirstSigma": list(halation.halation_first_sigma_um),
            "couplerGammaSame": list(couplers.gamma_samelayer_rgb),
            "couplerRToGB": list(couplers.gamma_interlayer_r_to_gb),
            "couplerGToRB": list(couplers.gamma_interlayer_g_to_rb),
            "couplerBToRG": list(couplers.gamma_interlayer_b_to_rg),
        }

    films = []
    for stock in FilmStocks:
        entry = describe(stock.value)
        entry["defaults"] = film_defaults(stock.value)
        films.append(entry)

    return {
        "films": films,
        "papers": [describe(s.value) for s in PrintPapers if s.value != "kodak_ultra_endura"],
        "diffusionFilters": list(getattr(diffusion, "_DIFFUSION_FILTER_SHAPES", {}).keys()),
    }


@lru_cache(maxsize=16)
def _stock_defaults(film: str, paper: str) -> RuntimePhotoParams:
    """Params with the stock-specific defaults applied once (as the GUI does)."""
    return digest_params(init_params(film, paper))


def _get(data: dict | None, *path, default=None):
    for key in path:
        if not isinstance(data, dict) or key not in data:
            return default
        data = data[key]
    return data


def _rgb(value, default):
    if isinstance(value, dict):
        return (float(value.get("r", default[0])), float(value.get("g", default[1])), float(value.get("b", default[2])))
    return tuple(default)


def _pair(value, default):
    if isinstance(value, dict):
        return (float(value.get("first", default[0])), float(value.get("second", default[1])))
    return tuple(default)


def _knee(value, default=(0.0, 1.0, 6.0)):
    if isinstance(value, dict):
        return (float(value.get("threshold", default[0])), float(value.get("limit", default[1])), float(value.get("power", default[2])))
    return tuple(default)


_ORDERS = {"rgb": (0, 1, 2), "rbg": (0, 2, 1), "grb": (1, 0, 2), "gbr": (1, 2, 0), "brg": (2, 0, 1), "bgr": (2, 1, 0)}


def _swapped(profile, order: str):
    indices = _ORDERS.get(order or "rgb", (0, 1, 2))
    if indices == (0, 1, 2):
        return profile
    swapped = profile.clone()
    swapped.data.channel_density = swapped.data.channel_density[:, list(indices)]
    return swapped


def _apply_diffusion(target, data: dict | None) -> None:
    if not data:
        return
    target.active = bool(data.get("on", False))
    target.filter_family = str(data.get("family", target.filter_family))
    for key, attr in (("strength", "strength"), ("spatialScale", "spatial_scale"), ("haloWarmth", "halo_warmth"),
                      ("coreIntensity", "core_intensity"), ("coreSize", "core_size"), ("haloIntensity", "halo_intensity"),
                      ("haloSize", "halo_size"), ("bloomIntensity", "bloom_intensity"), ("bloomSize", "bloom_size")):
        if key in data:
            setattr(target, attr, float(data[key]))


def build_params(look: dict, *, quality: str, output_color_space: str = "Display P3",
                 exact: bool = False) -> RuntimePhotoParams:
    """look: the app's Look JSON (camera, film, print, scan).

    By default printing and scanning use spektrafilm's spectral LUTs and grain uses the
    fast samplers, exactly as the spektrafilm GUI renders. exact=True computes every
    pixel spectrally and draws grain with SciPy's samplers (several times slower)."""
    from dataclasses import replace

    camera_l = look.get("camera") or {}
    film_l = look.get("film") or {}
    print_l = look.get("print") or {}
    scan_l = look.get("scan") or {}

    film_id = film_l.get("stock") or "kodak_portra_400"
    paper_id = print_l.get("paper") or "kodak_portra_endura"
    params = clone_runtime_params(_stock_defaults(film_id, paper_id))
    params.film = _swapped(params.film, film_l.get("channelOrder"))
    params.print = _swapped(params.print, print_l.get("channelOrder"))

    io = params.io
    io.input_color_space = WORKING_SPACE
    io.input_cctf_decoding = False
    io.output_color_space = output_color_space
    io.output_cctf_encoding = True
    io.scan_film = bool(params.film.is_positive or scan_l.get("scansNegative", False))
    io.input_gamut_compress = replace(io.input_gamut_compress,
                                      active=bool(camera_l.get("inputGamutOn", True)),
                                      algorithm=str(camera_l.get("inputGamutAlgorithm", "xy")),
                                      knee=_knee(camera_l.get("inputGamutKnee")))
    io.output_gamut_compress = replace(io.output_gamut_compress,
                                       algorithm=str(scan_l.get("outputGamut", "cam16ucs")),
                                       knee=_knee(scan_l.get("outputGamutKnee")))

    settings = params.settings
    settings.rgb_to_raw_method = str(camera_l.get("spectralMethod", "hanatos2025"))
    settings.apply_hanatos2025_adaptation_window = bool(camera_l.get("adaptationWindow", True))
    settings.apply_hanatos2025_adaptation_surface = bool(camera_l.get("adaptationSurface", False))
    settings.spectral_gaussian_blur = float(camera_l.get("spectralBlurNM", 0.0))
    settings.use_enlarger_lut = not exact
    settings.use_scanner_lut = not exact
    settings.lut_resolution = 17
    settings.use_fast_stats = not exact

    camera = params.camera
    camera.auto_exposure = False  # the app resolves auto exposure itself (autoEV)
    camera.exposure_compensation_ev = float(camera_l.get("compensationEV", 0.0))
    camera.film_format_mm = float(camera_l.get("formatMM", 36.0))
    camera.lens_blur_um = float(camera_l.get("lensBlurUM", 0.0))
    _apply_diffusion(camera.diffusion_filter, camera_l.get("diffusion"))

    params.film_render.density_curve_gamma = float(film_l.get("gamma", 1.0))
    g, gd = params.film_render.grain, film_l.get("grain") or {}
    g.active = bool(gd.get("on", True))
    g.sublayers_active = bool(gd.get("sublayers", True))
    g.particle_area_um2 = float(gd.get("particleArea", g.particle_area_um2))
    g.particle_scale = _rgb(gd.get("particleScale"), g.particle_scale)
    g.particle_scale_layers = _rgb(gd.get("sublayerScale"), g.particle_scale_layers)
    g.density_min = _rgb(gd.get("densityMin"), g.density_min)
    g.uniformity = _rgb(gd.get("uniformity"), g.uniformity)
    g.blur = float(gd.get("blur", g.blur))
    g.blur_dye_clouds_um = float(gd.get("dyeCloudBlurUM", g.blur_dye_clouds_um))
    g.micro_structure = _pair(gd.get("microStructure"), g.micro_structure)

    h, hd = params.film_render.halation, film_l.get("halation") or {}
    h.active = bool(hd.get("on", True))
    h.scatter_amount = float(hd.get("scatterAmount", 1.0))
    h.scatter_spatial_scale = float(hd.get("scatterScale", 1.0))
    h.halation_amount = float(hd.get("halationAmount", 1.0))
    h.halation_spatial_scale = float(hd.get("halationScale", 1.0))
    h.boost_ev = float(hd.get("boostEV", 0.0))
    h.protect_ev = float(hd.get("protectEV", 4.0))
    h.boost_range = float(hd.get("boostRange", 0.3))
    h.scatter_core_um = _rgb(hd.get("scatterCoreUM"), h.scatter_core_um)
    h.scatter_tail_um = _rgb(hd.get("scatterTailUM"), h.scatter_tail_um)
    h.scatter_tail_weight = _rgb(hd.get("scatterTailWeight"), h.scatter_tail_weight)
    if "strength" in hd:
        h.halation_strength = _rgb(hd["strength"], h.halation_strength)
    if "firstSigmaUM" in hd:
        h.halation_first_sigma_um = _rgb(hd["firstSigmaUM"], h.halation_first_sigma_um)
    h.halation_n_bounces = int(hd.get("bounces", 3))
    h.halation_bounce_decay = float(hd.get("bounceDecay", 0.5))
    h.halation_renormalize = bool(hd.get("renormalize", True))

    c, cd = params.film_render.dir_couplers, film_l.get("couplers") or {}
    c.active = bool(cd.get("on", True))
    c.amount = float(cd.get("amount", 1.0))
    c.inhibition_samelayer = float(cd.get("sameLayer", 1.0))
    c.inhibition_interlayer = float(cd.get("interLayer", 1.0))
    c.diffusion_size_um = float(cd.get("diffusionUM", 20.0))
    if "gammaSameLayer" in cd:
        c.gamma_samelayer_rgb = _rgb(cd["gammaSameLayer"], c.gamma_samelayer_rgb)
    if "redToGreenBlue" in cd:
        c.gamma_interlayer_r_to_gb = _pair(cd["redToGreenBlue"], c.gamma_interlayer_r_to_gb)
    if "greenToRedBlue" in cd:
        c.gamma_interlayer_g_to_rb = _pair(cd["greenToRedBlue"], c.gamma_interlayer_g_to_rb)
    if "blueToRedGreen" in cd:
        c.gamma_interlayer_b_to_rg = _pair(cd["blueToRedGreen"], c.gamma_interlayer_b_to_rg)

    e = params.enlarger
    e.print_exposure = float(2.0 ** float(print_l.get("exposureStops", 0.0)))
    e.print_exposure_compensation = bool(print_l.get("followsCamera", False))
    # The app's Yellow/Magenta mean the colour of the print. Enlarger filtration works the
    # other way round (more yellow filter, bluer print), so the sign flips here.
    e.y_filter_shift = -float(print_l.get("filterY", 0.0))
    e.m_filter_shift = -float(print_l.get("filterM", 0.0))
    e.preflash_exposure = float(print_l.get("preflashEV", 0.0))
    e.preflash_y_filter_shift = -float(print_l.get("preflashY", 0.0))
    e.preflash_m_filter_shift = -float(print_l.get("preflashM", 0.0))
    e.lens_blur = float(print_l.get("lensBlur", 0.0))
    _apply_diffusion(e.diffusion_filter, print_l.get("diffusion"))

    chem = print_l.get("chemistry") or {}
    channel_gamma = _rgb(chem.get("channelGamma"), (1.0, 1.0, 1.0))
    params.print_render.density_curves_morph = replace(
        params.print_render.density_curves_morph,
        active=bool(chem.get("on", False)),
        gamma_factor=float(chem.get("gamma", 1.0)),
        gamma_factor_fast=float(chem.get("fastLayer", 1.0)),
        gamma_factor_slow=float(chem.get("slowLayers", 1.0)),
        gamma_factor_red=channel_gamma[0], gamma_factor_green=channel_gamma[1], gamma_factor_blue=channel_gamma[2],
        developer_exhaustion=float(chem.get("exhaustion", 0.0)),
    )
    glare, gl = params.print_render.glare, print_l.get("glare") or {}
    glare.active = bool(gl.get("on", True))
    glare.percent = float(gl.get("amount", 0.03))
    glare.roughness = float(gl.get("roughness", 0.7))
    glare.blur = float(gl.get("blur", 0.5))

    sc = params.scanner
    sc.white_correction = bool(scan_l.get("whitePointOn", False))
    sc.white_level = float(scan_l.get("whiteLevel", 0.98))
    sc.black_correction = bool(scan_l.get("blackPointOn", False))
    sc.black_level = float(scan_l.get("blackLevel", 0.01))
    sc.unsharp_mask = (float(scan_l.get("sharpenRadius", 0.7)), float(scan_l.get("sharpenAmount", 0.7)))
    sc.lens_blur = float(scan_l.get("lensBlur", 0.0))

    if quality == PREVIEW:
        # A per-pixel transform the app bakes into a 3D LUT.
        settings.preview_mode = True
        settings.use_enlarger_lut = True
        settings.use_scanner_lut = True
        params.debug.deactivate_spatial_effects = True
        params.debug.deactivate_stochastic_effects = True
        h.boost_ev = 0.0  # normalised by the whole frame's peak: not a per-pixel transform
        # scanner black and white points stay: they are per-pixel and bake into the LUT exactly
    else:
        io.upscale_factor = float(scan_l.get("resolution", 1.0)) if quality == "export" else 1.0

    return digest_params(params, apply_stocks_specifics=False)
