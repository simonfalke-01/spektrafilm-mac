#!/bin/zsh
# Builds Spektrafilm.app into app/build/. Usage: scripts/build_app.sh [release|debug] (release by default: the instruments draw per pixel)
set -euo pipefail
root=${0:A:h:h}
config=${1:-release}
cd "$root/app"
# a failed compile must never package the previous binary
if ! output=$(swift build -c "$config" 2>&1); then
    print -r -- "$output" | grep -E "error" | sort -u
    echo "build failed"
    exit 1
fi
print -r -- "$output" | grep -E "warning: |Build complete" | grep -v "^\[" || true
binary="$(swift build -c "$config" --show-bin-path)/Spektrafilm"
[[ -x "$binary" ]] || { echo "build failed"; exit 1; }

app="$root/app/build/Spektrafilm.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$binary" "$app/Contents/MacOS/Spektrafilm"
cp -R "$root/app/Resources/." "$app/Contents/Resources/"
# Compile the system icon and render the same two appearances for the welcome window.
icon="$root/app/Spektrafilm.icon"
xcrun actool "$icon" --compile "$app/Contents/Resources" --app-icon Spektrafilm \
    --platform macosx --target-device mac --minimum-deployment-target 27.0 \
    --output-partial-info-plist "$root/app/build/IconInfo.plist" --output-format human-readable-text
iconTool="$(xcode-select -p)/../Applications/Icon Composer.app/Contents/Executables/ictool"
for variant in Default Dark; do
    "$iconTool" "$icon" --export-image --platform macOS --rendition "$variant" \
        --width 104 --height 104 --scale 2 --output-file "$app/Contents/Resources/Welcome-$variant.png" >/dev/null
done
cp -R "$root/lightroom/SpektrafilmRender.lrplugin" "$app/Contents/Resources/"
cp -R "${binary:h}/SpektraEngine_SpektraEngine.bundle" "$app/Contents/Resources/"
cp "$root/../spektrafilm-swift/"{LICENSE,SPEKTRAFILM_LICENSE.txt} "$app/Contents/Resources/"
# the Fotufilm profiles' licence (the engine bundle above also carries it, with CHANGELOG.txt)
cp "$root/../spektrafilm-swift/Sources/SpektraEngine/Resources/FOTUFILM_LICENSE.txt" "$app/Contents/Resources/"
cat > "$app/Contents/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleIdentifier</key><string>com.simonfalke.spektrafilm</string>
  <key>CFBundleName</key><string>Spektrafilm</string>
  <key>CFBundleDisplayName</key><string>Spektrafilm</string>
  <key>CFBundleExecutable</key><string>Spektrafilm</string>
  <key>CFBundlePackageType</key><string>APPL</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>27.0</string>
  <key>LSApplicationCategoryType</key><string>public.app-category.photography</string>
  <key>NSHighResolutionCapable</key><true/>
  <key>CFBundleDocumentTypes</key><array><dict>
    <key>CFBundleTypeRole</key><string>Editor</string>
    <key>LSHandlerRank</key><string>Alternate</string>
    <key>LSItemContentTypes</key><array><string>public.image</string><string>public.camera-raw-image</string></array>
  </dict></array>
  <key>UTExportedTypeDeclarations</key>
  <array><dict>
    <key>UTTypeIdentifier</key><string>com.simonfalke.spektrafilm.look</string>
    <key>UTTypeDescription</key><string>Spektrafilm Look</string>
    <key>UTTypeConformsTo</key><array><string>public.json</string></array>
    <key>UTTypeTagSpecification</key><dict><key>public.filename-extension</key><array><string>spektrafilm-look</string></array></dict>
  </dict></array>
</dict>
</plist>
PLIST
/usr/libexec/PlistBuddy -c "Merge \"$root/app/build/IconInfo.plist\"" "$app/Contents/Info.plist"
codesign --force --sign - "$app" >/dev/null 2>&1
echo "built $app"
