#!/bin/bash
set -euo pipefail

project_dir="$(cd "$(dirname "$0")/.." && pwd)"
cd "$project_dir"

swift build --configuration release --product everything_mac "$@"
binary_dir="$(swift build --configuration release --show-bin-path "$@")"
bundle="$project_dir/dist/everything_mac.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
install -m 755 "$binary_dir/everything_mac" "$bundle/Contents/MacOS/everything_mac"
install -m 644 "$project_dir/Packaging/Info.plist" "$bundle/Contents/Info.plist"
install -m 644 "$project_dir/Packaging/everything_mac.icns" "$bundle/Contents/Resources/everything_mac.icns"
install -m 644 "$project_dir/Sources/FileSearchCore/Resources/index-config.json" "$bundle/Contents/Resources/index-config.json"
rm -f -- "$bundle/Contents/Resources/FileLens.icns"
/usr/bin/codesign --force --sign - "$bundle"
/usr/bin/codesign --verify --strict "$bundle"
touch "$bundle"
printf '%s\n' "$bundle"
