#!/bin/sh
# Builds dist/Flick-<version>-arm64.dmg for a GitHub release.
set -e
cd "$(dirname "$0")"
version=$(plutil -extract CFBundleShortVersionString raw Info.plist)
dmg="dist/Flick-$version-arm64.dmg"
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT

# Signed ad hoc unless SIGN_IDENTITY is set: a development certificate would put its owner's name in every copy.
OUT="$stage" SIGN_IDENTITY="${SIGN_IDENTITY:--}" ./build.sh
test "$(lipo -archs "$stage/Flick.app/Contents/MacOS/Flick")" = arm64
ln -s /Applications "$stage/Applications"

mkdir -p dist
rm -f "$dmg"
hdiutil create -quiet -volname "Flick $version" -srcfolder "$stage" -fs HFS+ -format UDZO "$dmg"
hdiutil verify -quiet "$dmg"
shasum -a 256 "$dmg"
