#!/bin/sh
# Builds SnipSnip.app into the build folder. Pass "debug" for a faster, unoptimized build.
set -e
cd "$(dirname "$0")"
configuration=${1:-release}
swift build -c "$configuration" --product SnipSnip
app=build/SnipSnip.app
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
products=$(swift build -c "$configuration" --show-bin-path)
cp "$products/SnipSnip" "$app/Contents/MacOS/"
cp -R "$products"/*.bundle "$app/Contents/Resources/" 2>/dev/null || true
cp LICENSE ACKNOWLEDGEMENTS.txt "$app/Contents/Resources/"
cp Info.plist "$app/Contents/"
codesign --force --sign - "$app"
echo "Built $app"
