#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
[[ "$(uname -s)" == Darwin ]] || { echo "macOS is required" >&2; exit 1; }
xcode-select -p >/dev/null 2>&1 || { echo "Run xcode-select --install" >&2; exit 1; }
make_dmg=0
for arg in "$@"; do
  case "$arg" in
    --app-only) make_dmg=0 ;;
    --dmg) make_dmg=1 ;;
    *) echo "Usage: bash build.sh [--app-only | --dmg]" >&2; exit 2 ;;
  esac
done
# Compile and run all build tools natively, even if Terminal uses Rosetta.
[[ "$(/usr/sbin/sysctl -n hw.optional.arm64 2>/dev/null || true)" == 1 ]] || { echo "Apple Silicon (arm64) is required." >&2; exit 1; }
if [[ "$(uname -m)" != arm64 ]]; then
  exec /usr/bin/arch -arm64 /bin/bash ./build.sh "$@"
fi
printf 'Building for: arm64\n'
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
cp Resources/Ink.metal "$app/Contents/Resources/Ink.metal"
# Full Xcode can precompile and validate the GPU shader. Command Line
# Tools installations without the Metal toolchain use runtime compilation.
if xcrun -sdk macosx metal -v >/dev/null 2>&1; then
  xcrun -sdk macosx metal -mmacosx-version-min=13.0 -c Resources/Ink.metal -o "$stage/Ink.air"
  xcrun -sdk macosx metallib "$stage/Ink.air" -o "$app/Contents/Resources/Ink.metallib"
else
  echo "Metal compiler unavailable; bundled shader will compile on the first canvas."
fi
/usr/bin/plutil -lint "$app/Contents/Info.plist"
sdk="$(xcrun --sdk macosx --show-sdk-path)"
swift_flags=(-swift-version 5 -O -whole-module-optimization)
# CI must stay free of compiler warnings. Local builds still report all
# diagnostics normally, allowing SDK-specific differences without hiding them.
if [[ "${CI:-}" == true || "${VIHVATER_STRICT:-}" == 1 ]]; then
  swift_flags+=(-warnings-as-errors)
fi
if [[ -n "${VIHVATER_MODULE_CACHE:-}" ]]; then
  mkdir -p "$VIHVATER_MODULE_CACHE"
  swift_flags+=(-module-cache-path "$VIHVATER_MODULE_CACHE")
fi
xcrun clang -std=c11 -O3 -Wall -Wextra -Werror -arch arm64 -isysroot "$sdk" -mmacosx-version-min=13.0 -c Sources/AudioDSP.c -o "$stage/AudioDSP.o"
xcrun swiftc "${swift_flags[@]}" -sdk "$sdk" -import-objc-header Sources/AudioDSP.h "$stage/AudioDSP.o" \
  -target arm64-apple-macos13.0 Sources/*.swift \
  -framework AppKit -framework ScreenCaptureKit -framework AVFoundation \
  -framework VideoToolbox -framework CoreMedia -framework CoreVideo -framework AudioToolbox -framework MediaToolbox \
  -framework Metal -framework QuartzCore -framework SwiftUI -framework AVKit \
  -o "$app/Contents/MacOS/Vihvater"
actual_archs="$(xcrun lipo -archs "$app/Contents/MacOS/Vihvater")"
[[ "$actual_archs" == arm64 ]] || { echo "Expected arm64, got $actual_archs" >&2; exit 1; }
printf 'Executable architectures: %s\n' "$actual_archs"
if [[ "${CI:-}" == true || "${VIHVATER_STRICT:-}" == 1 ]]; then
  xcrun swift -warnings-as-errors Resources/icon.swift "$stage/icon.png"
else
  xcrun swift Resources/icon.swift "$stage/icon.png"
fi
for size in 16 32 128 256 512; do
  sips -z "$size" "$size" "$stage/icon.png" --out "$stage/AppIcon.iconset/icon_${size}x${size}.png" >/dev/null
  retina=$((size*2))
  sips -z "$retina" "$retina" "$stage/icon.png" --out "$stage/AppIcon.iconset/icon_${size}x${size}@2x.png" >/dev/null
done
iconutil -c icns "$stage/AppIcon.iconset" -o "$app/Contents/Resources/AppIcon.icns"
codesign --force --sign - "$app"
codesign --verify --strict "$app"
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
