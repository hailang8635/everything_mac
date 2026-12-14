#!/bin/bash
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_dir"

swift build --configuration release --product everything_mac "$@"
swift build --configuration release --product emac "$@"
binary_dir="$(swift build --configuration release --show-bin-path "$@")"
bundle="$project_dir/dist/everything_mac.app"

icon_source="$project_dir/Packaging/everything_mac.png"
icon_work="$(mktemp -d "${TMPDIR:-/tmp}/everything-mac-icon.XXXXXX")"
trap 'rm -rf -- "$icon_work"' EXIT
iconset="$icon_work/everything_mac.iconset"
mkdir "$iconset"
read -r width height < <(/usr/bin/sips -g pixelWidth -g pixelHeight "$icon_source" |
  /usr/bin/awk '/pixelWidth:/ { width = $2 } /pixelHeight:/ { height = $2 } END { print width, height }')
side=$((width > height ? width : height))
/usr/bin/sips --padToHeightWidth "$side" "$side" --padColor FFFFFF "$icon_source" --out "$icon_work/square.png" >/dev/null
for size in 16 32 128 256 512; do
  retina=$((size * 2))
  /usr/bin/sips -z "$size" "$size" "$icon_work/square.png" --out "$iconset/icon_${size}x${size}.png" >/dev/null
  /usr/bin/sips -z "$retina" "$retina" "$icon_work/square.png" --out "$iconset/icon_${size}x${size}@2x.png" >/dev/null
done
/usr/bin/iconutil --convert icns --output "$icon_work/everything_mac.icns" "$iconset"

mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
install -m 755 "$binary_dir/emac" "$bundle/Contents/MacOS/emac"
/usr/bin/codesign --force --sign - "$bundle/Contents/MacOS/emac"
install -m 755 "$binary_dir/everything_mac" "$bundle/Contents/MacOS/everything_mac"
install -m 644 "$project_dir/Packaging/Info.plist" "$bundle/Contents/Info.plist"
install -m 644 "$icon_work/everything_mac.icns" "$bundle/Contents/Resources/everything_mac.icns"
install -m 644 "$project_dir/Sources/FileSearchCore/Resources/index-config.json" "$bundle/Contents/Resources/index-config.json"
rm -f -- "$bundle/Contents/Resources/FileLens.icns"
/usr/bin/codesign --force --sign - "$bundle"
/usr/bin/codesign --verify --strict "$bundle"
touch "$bundle"
printf '%s\n' "$bundle"
