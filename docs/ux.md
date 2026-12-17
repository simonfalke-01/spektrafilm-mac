# Spektrafilm for Mac: features and UX

## What the app is

An image editor whose engine simulates the analog chain: light from a scene is
exposed onto film, the negative is developed, printed through an enlarger onto
paper, and the print is scanned. The stock spektrafilm GUI exposes about 110
parameters across five tabs (MAIN, FILM, PRINT, ADVANCED, CONFIG) ordered by
code structure. This app keeps every one of those capabilities and reorganises
them around the photographer's mental model: the physical process.

## Principles

1. **The photo is the primary object.** Nothing in the chrome may move or resize
   it. The inspector has a fixed width; every row fits inside it. Opening,
   closing or switching anything never shifts the canvas.
2. **Structure follows the analog process.** Source, Camera, Film, Print, Scan.
   Each stage owns the controls that physically belong to it. A photographer
   already knows where "preflash" or "grain" lives.
3. **Choose by seeing.** Films, papers and saved looks are browsed as renders of
   the open photo, not as names in a list.
4. **Progressive disclosure, never removal.** Each group shows the controls that
   matter for most photos; the low-level physics (per-channel sigmas, coupler
   matrices, PSF fine-tuning) sits under that group's Advanced disclosure.
5. **The system decides quality.** No Preview/Scan buttons, no auto-preview
   switch, no preview size, no interpolation menu. Edits update live on the GPU;
   detail renders appear when zoomed in; exports are always full quality.
6. **Image-editor basics are first-class:** histogram with clipping, camera
   info, before/after, undo, copy/paste settings, reset per group, looks.

## Window

- **Canvas**: photo on a neutral surround (dark, or 18% gray from the View menu),
  optional print border. Before/after split with a draggable divider (`\`).
- **Inspector** (fixed 320 pt): histogram and camera info on top, always visible;
  below it the stage navigator (Source, Camera, Film, Print, Scan) and the
  selected stage's groups.
- **Browser** (bottom): Films, Papers, Looks, each rendered from the open photo.
- **Toolbar**: Compare, Browser, the one primary action (Save to Lightroom when
  the photo came from Lightroom, otherwise Export), Inspector.

## Feature inventory and new home

| Stock GUI (tab / section / control) | New home |
|---|---|
| MAIN / import rgb | File > Open, drag and drop, Finder and Lightroom open events |
| MAIN / import raw: select file, reprocess raw | File > Open; RAW changes re-develop automatically |
| MAIN / import raw: white balance, temperature, tint, lens correction | Source > RAW Development |
| MAIN / crop and upscale: crop, crop center, crop size | Replaced by zooming in: the visible region is rendered at full resolution with every effect |
| MAIN / crop and upscale: upscale factor | Scan > Resolution (1×, 1.5×, 2×, 3×) |
| MAIN / input: input color space, apply cctf decoding | Source > Color (detected from the file's ICC profile, overridable) |
| MAIN / camera: film format mm | Camera > Format (presets plus exact long edge) |
| MAIN / camera: lens blur um | Camera > Lens > Softness |
| MAIN / camera: auto exposure method | Camera > Exposure > Metering |
| MAIN / profiles: film profile | Film > Stock, and the Films browser |
| MAIN / profiles: print profile | Print > Paper, and the Papers browser |
| MAIN / exposure control: auto exposure, exposure compensation ev | Camera > Exposure |
| MAIN / exposure control: print auto compensation, print exposure | Print > Exposure |
| MAIN / enlarger: print y/m filter shift | Print > Filtration |
| MAIN / scanner: lens blur | Scan > Lens > Softness |
| MAIN / scanner: white/black correction and levels | Scan > Levels |
| MAIN / scanner: unsharp mask (sigma, amount) | Scan > Sharpening (Radius, Amount) |
| MAIN / output: output color space, saving color space, saving cctf encoding | File > Export (colour space, linear option) |
| Footer: PREVIEW, SCAN, auto preview | Removed: always live, detail on zoom, export renders full quality |
| Footer: scan film | Scan > Scan: Print or Negative |
| Footer: scan for print | Scan > Levels (white and black point) |
| Footer: SAVE | Save to Lightroom (⌘S) or Export (⌘E), metadata copied |
| Viewer: ccw rotate, cw rotate | Image > Rotate Left/Right (⌘[ ⌘]), Source > Orientation |
| Viewer: 100%, 200%, 400%, reset view | View > Zoom, pinch, double-click (with the Metal canvas) |
| FILM / halation: active, scatter/halation amount and spatial scale | Film > Halation |
| FILM / halation: boost ev, protect ev, boost range, scatter core/tail/weight, halation strength, first sigma, bounces, bounce decay, renormalize | Film > Halation > Advanced |
| FILM / couplers: active, amount, inhibition same/inter layer, diffusion size | Film > Couplers |
| FILM / couplers: gamma same layer, interlayer R/G/B | Film > Couplers > Advanced |
| FILM / grain: active, particle area, blur, dye cloud blur | Film > Grain |
| FILM / grain: sublayers, particle scale, layer scale, density min, uniformity, micro structure | Film > Grain > Advanced |
| FILM / diffusion (camera) | Camera > Diffusion Filter (PSF tuning under Advanced) |
| PRINT / chemistry | Print > Chemistry |
| PRINT / glare | Print > Glare |
| PRINT / preflash | Print > Preflash |
| PRINT / diffusion (enlarger) | Print > Diffusion Filter |
| ADVANCED / spectral upsampling | Camera > Color Science |
| ADVANCED / input gamut compress | Camera > Color Science |
| ADVANCED / output gamut compress | Scan > Color Science |
| ADVANCED / tune: film gamma factor | Film > Contrast |
| ADVANCED / experimental: print illuminant | Print > Advanced (enlarger lamp) |
| ADVANCED / experimental: film / print channel swap | Film > Experimental, Print > Experimental |
| CONFIG / save current as default | Looks > Default Look (context menu), Settings > Default look |
| CONFIG / save current to file, load from file | Looks > Export Look, Import Look |
| CONFIG / restore factory default | Edit > Reset All Adjustments |
| CONFIG / display: display transform | Always on: the canvas is colour managed by macOS |
| CONFIG / display: 18% gray canvas, white padding | View > 18% Gray Surround, View > Print Border |
| CONFIG / display: preview max size, output interpolation | Removed: chosen automatically |
| CONFIG / napari layers | Removed: internal |

New beyond the stock GUI: histogram with clipping indicators, camera info,
before/after split, undo and redo, copy and paste settings, reset per group,
looks library, paper browser, Lightroom Classic round trip.


## Context-sensitive enablement

A control is enabled only when it can affect the current photo. Keep unavailable tools visible and dimmed, with the same behavior in the inspector, toolbar, menus and keyboard shortcuts. A change in availability must preserve the surrounding layout.

In No Film mode, photographers can select a stock, adjust the source, crop, apply a Post-Develop preset and export. Film exposure, development chemistry, grain, halation, printing and scanning depend on a selected stock. Choosing No Film preserves independent adjustments. Opening a catalog photo restores its saved edits and leaves untouched photos ungraded.

## Catalog browsing

The date sidebar follows the capture day recorded at the camera. A Lightroom stack keeps its cover and order, and takes its date from the original RAW when available. Standalone files use the EXIF capture date, then the file creation date. Selecting a date narrows the grid. Use the Select button beside a day to include the visible photos from that day in a batch. Expand stacks and pairs first to target their individual members.

| Shortcut | Catalog action |
| --- | --- |
| ⌘L | Browse the catalog |
| ⇧⌘I | Import in place or copy to a destination |
| ⌘R | Refresh linked catalogs |
| Arrow keys | Move through the grid |
| Shift-click or Shift-arrow | Extend selection |
| ⌘-click | Toggle a photo in the selection |
| ⌘A / ⌘D | Select all visible photos / deselect |
| Space | Preview the selected photo or return to the grid |
| Left / Right in preview | Preview the previous or next photo |
| Return | Open the selected photo for editing |
| ⌘Z / ⇧⌘Z | Undo or redo a batch adjustment while browsing |
| ⇧⌘G in the editor | Return to the catalog |
| ⇧⌘C / ⇧⌘V | Copy / paste adjustments |
| ⌘G / ⇧⌘G | Group / unstack local photos |
| ⌘E | Export the selection |
| ⇧⌘R | Reveal selected files in Finder |
| Delete | Remove references from Spektrafilm |
| ⌘Delete | Confirm moving selected original files to the Trash |

Removing a linked photo excludes it from the Spektrafilm view on future syncs. Restore Last Removal reverses the last catalog removal in the current session. Moving files to the Trash affects every app that uses those originals.
