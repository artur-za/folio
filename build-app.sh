#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release --disable-sandbox --manifest-cache local
bin_dir="$(swift build -c release --show-bin-path --disable-sandbox --manifest-cache local)"
bundle="$PWD/dist/Folio.app"
mkdir -p "$bundle/Contents/MacOS" "$bundle/Contents/Resources"
install -m 755 "$bin_dir/Folio" "$bundle/Contents/MacOS/Folio"
cp Packaging/Info.plist "$bundle/Contents/Info.plist"
cp Packaging/Folio.icns "$bundle/Contents/Resources/Folio.icns"
ditto Sources/Folio/Resources/Starter "$bundle/Contents/Resources/Starter"
ditto BrowserExtension "$bundle/Contents/Resources/BrowserExtension"
ditto BrowserExtension "$PWD/dist/BrowserExtension"
codesign --force --sign - "$bundle"
codesign --verify --strict "$bundle"
echo "$bundle"
