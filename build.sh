#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
[[ "$(uname -s)" == Darwin ]] || { echo "macOS is required" >&2; exit 1; }
xcode-select -p >/dev/null 2>&1 || { echo "Run xcode-select --install" >&2; exit 1; }
make_dmg=1
case "${1:-}" in
  "") ;;
  --app-only) make_dmg=0 ;;
  *) echo "Usage: bash build.sh [--app-only]" >&2; exit 2 ;;
esac
[[ $# -le 1 ]] || exit 2
if [[ -e Vihvater.app || -L Vihvater.app ]]; then
  [[ ! -L Vihvater.app && -d Vihvater.app && "$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' Vihvater.app/Contents/Info.plist 2>/dev/null)" == local.vihvater.recorder ]] || { echo "Existing Vihvater.app is not our app; move it manually." >&2; exit 1; }
fi
if [[ "$make_dmg" == 1 && ( -e Vihvater.dmg || -L Vihvater.dmg ) ]]; then
  [[ -f Vihvater.dmg && ! -L Vihvater.dmg ]] || { echo "Unexpected Vihvater.dmg path." >&2; exit 1; }
fi
stage="$(mktemp -d "$PWD/.vihvater-build.XXXXXXXX")"
cleanup() {
  local rc=$?
  trap - EXIT
  if [[ -d "$stage/previous.app" && ! -e Vihvater.app && ! -L Vihvater.app ]]; then
    mv "$stage/previous.app" Vihvater.app || { echo "Previous app saved in $stage/previous.app" >&2; exit 1; }
  fi
  rm -rf "$stage"
  exit "$rc"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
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
xcrun lipo "$app/Contents/MacOS/Vihvater" -verify_arch arm64 x86_64
if [[ "$make_dmg" == 1 ]]; then
  mkdir -p "$stage/disk"
  ditto "$app" "$stage/disk/Vihvater.app"
  ln -s /Applications "$stage/disk/Applications"
  hdiutil create -quiet -volname Vihvater -srcfolder "$stage/disk" -format UDZO "$stage/Vihvater.dmg"
  hdiutil verify -quiet "$stage/Vihvater.dmg"
fi
if [[ -d Vihvater.app ]]; then mv Vihvater.app "$stage/previous.app"; fi
mv "$app" Vihvater.app
touch Vihvater.app
printf '\nReady: %s/Vihvater.app\n' "$PWD"
if [[ "$make_dmg" == 1 ]]; then
  mv -f "$stage/Vihvater.dmg" Vihvater.dmg
  printf 'Ready: %s/Vihvater.dmg\n' "$PWD"
fi
printf 'Run directly: open Vihvater.app\n'
