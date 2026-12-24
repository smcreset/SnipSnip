#!/bin/sh
# Builds SnipSnip.app into the build folder. Pass "debug" for a faster, unoptimized build.
# Anything after that goes to "swift build", and APP sets where the app is put.
set -e
cd "$(dirname "$0")"
configuration=${1:-release}
[ $# -eq 0 ] || shift
app=${APP:-build/SnipSnip.app}
swift build -c "$configuration" --product SnipSnip "$@"
products=$(swift build -c "$configuration" --show-bin-path "$@")

# Put together and signed in a temporary folder: in folders that iCloud syncs, macOS adds
# details to the app that signing refuses.
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
new="$work/SnipSnip.app"
mkdir -p "$new/Contents/MacOS" "$new/Contents/Resources"
cp "$products/SnipSnip" "$new/Contents/MacOS/"
# Debugging details include the folder names of whoever built the app.
[ "$configuration" = debug ] || strip -S -x "$new/Contents/MacOS/SnipSnip"
cp -R "$products"/*.bundle "$new/Contents/Resources/" 2>/dev/null || true
cp LICENSE ACKNOWLEDGEMENTS.txt "$new/Contents/Resources/"
cp Info.plist "$new/Contents/"
xcrun actool AppIcon.icon --compile "$new/Contents/Resources" --app-icon AppIcon --platform macosx \
    --minimum-deployment-target 26.0 --output-partial-info-plist "$work/icon.plist" --errors --warnings >/dev/null
[ -f "$new/Contents/Resources/AppIcon.icns" ] || { echo "The app icon could not be made" >&2; exit 1; }
xattr -cr "$new"
codesign --force --sign - "$new"

rm -rf "$app"
mkdir -p "$(dirname "$app")"
ditto "$new" "$app"
echo "Built $app"
