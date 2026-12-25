#!/bin/bash
# Builds, signs and checks dist/uxietranscribe.app.
set -euo pipefail
cd "$(dirname "$0")/.."
unset UXIE_LANE

app="dist/uxietranscribe.app"
build=(swift build -c release --product uxietranscribe --scratch-path .build/app)
# A build with `--meeting-check` in it, kept apart so it is never the one that gets installed.
if [ "${1:-}" = "--meeting-check" ]; then
  app="dist/meeting-check.noindex/uxietranscribe.app"
  build=(swift build -c release --product uxietranscribe --scratch-path .build/check -Xswiftc -DMEETING_CHECK)
elif [ -n "${1:-}" ]; then
  echo "Usage: $0 [--meeting-check]" >&2
  exit 1
fi

# macOS ties the app's permissions to this certificate, so stop rather than guess if there isn't exactly one.
identities=$(security find-identity -v -p codesigning | awk '/"Apple Development: /{print $2}')
if [ "$(printf '%s' "$identities" | grep -c .)" -ne 1 ]; then
  echo "Expected exactly one Apple Development signing identity in the keychain." >&2
  exit 1
fi

"${build[@]}"
bin=$("${build[@]}" --show-bin-path)

rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$bin/uxietranscribe" "$app/Contents/MacOS/"
cp Resources/Info.plist "$app/Contents/"
find "$bin" -maxdepth 1 -name '*.bundle' -exec cp -R {} "$app/Contents/Resources/" \;
if [ -f Resources/AppIcon.icns ]; then cp Resources/AppIcon.icns "$app/Contents/Resources/"; fi

xattr -cr "$app"
codesign --force --options runtime --timestamp=none \
  --entitlements Resources/uxietranscribe.entitlements --sign "$identities" "$app"
codesign --verify --strict "$app"
echo "Built $app"
