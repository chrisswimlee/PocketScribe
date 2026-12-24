#!/bin/zsh
# Renders the app icons from Resources/Icon/*.svg:
#   iOS  -> iOS/Uros/Assets.xcassets/AppIcon.appiconset (light, dark, tinted)
#   Mac  -> Resources/AppIcon.icns (bundled by make-app.sh)
set -euo pipefail
cd "$(dirname "$0")/.."
TMP=$(mktemp -d); trap 'rm -rf "$TMP"' EXIT
swiftc -O scripts/render-svg.swift -o "$TMP/render"
SET=iOS/Uros/Assets.xcassets/AppIcon.appiconset
for v in "" -dark -tinted; do
  "$TMP/render" Resources/Icon/AppIcon$v.svg "$TMP/a.png" 1024
  # The App Store rejects iOS icons with an alpha channel.
  sips -s format jpeg "$TMP/a.png" --out "$TMP/a.jpg" >/dev/null
  sips -s format png "$TMP/a.jpg" --out "$SET/AppIcon$v.png" >/dev/null
done
ICONSET="$TMP/AppIcon.iconset"; mkdir "$ICONSET"
for s in 16 32 128 256 512; do
  "$TMP/render" Resources/Icon/AppIcon-mac.svg "$ICONSET/icon_${s}x${s}.png" $s
  "$TMP/render" Resources/Icon/AppIcon-mac.svg "$ICONSET/icon_${s}x${s}@2x.png" $((s * 2))
done
iconutil -c icns "$ICONSET" -o Resources/AppIcon.icns
echo "Icons written to $SET and Resources/AppIcon.icns"
