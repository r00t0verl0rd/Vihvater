#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
[[ "$(uname -s)" == Darwin ]] || { echo "macOS is required" >&2; exit 1; }
xcode-select -p >/dev/null 2>&1 || { echo "Run xcode-select --install" >&2; exit 1; }
stage="$(mktemp -d "$PWD/.vihvater-build.XXXXXXXX")"
trap 'rm -rf "$stage"' EXIT
app="$stage/Vihvater.app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$stage/AppIcon.iconset"
cp Info.plist "$app/Contents/Info.plist"
/usr/bin/plutil -lint "$app/Contents/Info.plist"
sdk="$(xcrun --sdk macosx --show-sdk-path)"
for arch in arm64 x86_64; do
  xcrun swiftc -swift-version 5 -O -whole-module-optimization -sdk "$sdk" \
    -target "$arch-apple-macos13.0" Sources/*.swift \
    -framework AppKit -framework ScreenCaptureKit -framework AVFoundation \
    -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework AudioToolbox \
    -o "$stage/Vihvater-$arch"
done
xcrun lipo -create "$stage/Vihvater-arm64" "$stage/Vihvater-x86_64" -output "$app/Contents/MacOS/Vihvater"
xcrun swift Resources/icon.swift "$stage/icon.png"
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$stage/icon.png" --out "$stage/AppIcon.iconset/icon_${size}x${size}.png" >/dev/null
  retina=$((size*2))
  sips -z "$retina" "$retina" "$stage/icon.png" --out "$stage/AppIcon.iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$stage/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
mkdir -p "$stage/disk" dist
cp -R "$app" "$stage/disk/"
ln -s /Applications "$stage/disk/Applications"
hdiutil create -volname Vihvater -srcfolder "$stage/disk" -format UDZO "$stage/Vihvater.dmg"
hdiutil verify "$stage/Vihvater.dmg"
if [[ -e dist/Vihvater.app ]]; then
  [[ ! -L dist/Vihvater.app && "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' dist/Vihvater.app/Contents/Info.plist)" == local.vihvater.recorder ]] || exit 1
  rm -rf dist/Vihvater.app
fi
mv "$app" dist/Vihvater.app
mv -f "$stage/Vihvater.dmg" dist/Vihvater.dmg
xcrun lipo -info dist/Vihvater.app/Contents/MacOS/Vihvater
echo "Ready: dist/Vihvater.dmg"
