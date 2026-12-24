#!/bin/sh
# Builds the zip for a GitHub release, for both Apple silicon and Intel Macs.
set -e
cd "$(dirname "$0")"
version=$(plutil -extract CFBundleShortVersionString raw Info.plist)
zip=build/SnipSnip-$version.zip
release=$(mktemp -d)
trap 'rm -rf "$release"' EXIT
APP="$release/SnipSnip.app" ./make-app.sh release --arch arm64 --arch x86_64
mkdir -p build
rm -f "$zip"
ditto -c -k --norsrc --keepParent "$release/SnipSnip.app" "$zip"
echo "Packed $zip"
