# Lightroom Classic post-scan renderer

Spektrafilm writes the finished virtual scan as a 16-bit TIFF in ProPhoto RGB. The plug-in imports that TIFF into a dedicated Lightroom Classic catalog, applies the prepared Develop settings through Adobe’s SDK, and renders the result through Lightroom’s file exporter.

**Settings → Lightroom → Post-Develop Renderer** controls the rendering path. **Automatic** selects Lightroom Classic when the plug-in is connected. **Native** can render the same Look without Adobe software. The native renderer interprets the shared control values with independent tone, colour, and spatial operations and can produce different pixels.

## Set up the scratch catalog

1. In Spektrafilm, open **Settings → Lightroom** and click **Install Render Plug-in**. This copies the bundled plug-in into Lightroom Classic’s user Modules folder and creates the private render folder.
2. Reopen Lightroom Classic. Use **File → New Catalog** to create a catalog named `Spektrafilm Render` inside `~/Library/Application Support/Spektrafilm/Lightroom Render`. The renderer accepts Lightroom’s default nested folder as well as a catalog file directly inside the render folder. If Lightroom lists the plug-in as disabled, enable **Spektrafilm Render** in Plug-in Manager.
3. Keep the dedicated catalog open while rendering. After setup, **Settings → Lightroom → Open Render Catalog** reopens it.

The plug-in verifies the active catalog’s full path before importing or modifying a photo. Requests contain Develop values only, with no network listener or executable content. The app removes the per-request TIFFs when it finishes. Lightroom keeps the corresponding catalog records in the scratch catalog and reuses hidden plug-in presets with identical settings.

## Export settings

The native outputs are 16-bit uncompressed TIFF in sRGB, Adobe RGB (1998), and ProPhoto RGB. Lightroom renders at the full dimensions of the submitted scan with export sharpening, watermarking, and reimport disabled. Spektrafilm reads the encoded TIFF samples directly for those three outputs. For linear or other output spaces, Lightroom renders to 16-bit ProPhoto RGB and Spektrafilm converts the rendered pixels to the requested space afterward.

The TIFF passed to Lightroom is a rendered scan, so the bridge applies the Develop settings that Lightroom supports for that kind of image. Preview requests can use smaller scans than final exports.
