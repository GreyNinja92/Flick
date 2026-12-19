#!/bin/sh
# Builds Flick.app next to this script, or in $OUT.
set -e
cd "$(dirname "$0")"
swift build -c release --product Flick
app="${OUT:-.}/Flick.app"
rm -rf "$app"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources"
cp "$(swift build -c release --show-bin-path)/Flick" "$app/Contents/MacOS/"
strip -Sx "$app/Contents/MacOS/Flick"
cp Info.plist "$app/Contents/"
# Flick.icon opens in Icon Composer. This makes the layered icon, plus a flat one for older macOS versions.
xcrun actool Flick.icon --compile "$app/Contents/Resources" --app-icon Flick --platform macosx \
    --target-device mac --minimum-deployment-target 14.0 --output-partial-info-plist /dev/null \
    --errors --warnings > .build/icon.log || { cat .build/icon.log; exit 1; }
# A real identity lets macOS remember the app's permissions across rebuilds; "-" signs ad hoc.
identity=${SIGN_IDENTITY:-$(security find-identity -v -p codesigning | awk '/Apple Development|Developer ID Application/ { print $2; exit }')}
codesign --force --sign "${identity:--}" "$app"
echo "Built $app"
