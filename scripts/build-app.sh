#!/bin/sh
set -eu
cd "$(dirname "$0")/.."
./scripts/swift.sh build -c release --product AnyFile
./scripts/swift.sh build -c release --product AnyFileIndexer
app="${APP_OUTPUT:-$PWD/dist/AnyFile.app}"
identity="${CODE_SIGN_IDENTITY:--}"
mkdir -p "$app/Contents/MacOS" "$app/Contents/Resources" "$app/Contents/Library/LaunchAgents"
# Replace the inode, so rebuilding while a preview is running cannot overwrite its code pages.
executable_tmp=$(mktemp "$app/Contents/MacOS/.AnyFile.XXXXXX")
helper_tmp=""
trap 'rm -f "$executable_tmp" "$helper_tmp"' EXIT HUP INT TERM
cp .build/release/AnyFile "$executable_tmp"
chmod 755 "$executable_tmp"
# Keep the original build artifact for debugging; remove only debug/local
# symbols from the distributable copy before signing the completed bundle.
case "${STRIP_SYMBOLS:-1}" in
    1) xcrun strip -S -x "$executable_tmp" ;;
    0) ;;
    *) echo "STRIP_SYMBOLS must be 0 or 1" >&2; exit 2 ;;
esac
mv -f "$executable_tmp" "$app/Contents/MacOS/AnyFile"
helper="$app/Contents/Library/LoginItems/AnyFileIndexer.app"
mkdir -p "$helper/Contents/MacOS" "$helper/Contents/Resources"
helper_tmp=$(mktemp "$helper/Contents/MacOS/.AnyFileIndexer.XXXXXX")
cp .build/release/AnyFileIndexer "$helper_tmp"
chmod 755 "$helper_tmp"
case "${STRIP_SYMBOLS:-1}" in
    1) xcrun strip -S -x "$helper_tmp" ;;
esac
mv -f "$helper_tmp" "$helper/Contents/MacOS/AnyFileIndexer"
cp Resources/Info.plist "$helper/Contents/Info.plist"
cp Resources/AppIcon.icns "$helper/Contents/Resources/AppIcon.icns"
/usr/libexec/PlistBuddy -c 'Set :CFBundleIdentifier local.anyfile.app.indexer' "$helper/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleExecutable AnyFileIndexer' "$helper/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Set :CFBundleName AnyFile Indexer' "$helper/Contents/Info.plist"
/usr/libexec/PlistBuddy -c 'Add :LSUIElement bool true' "$helper/Contents/Info.plist"
codesign --force --sign "$identity" --identifier local.anyfile.app.indexer "$helper"
cp Resources/Info.plist "$app/Contents/Info.plist"
cp Resources/AppIcon.icns "$app/Contents/Resources/AppIcon.icns"
cp Resources/local.anyfile.app.indexer.plist "$app/Contents/Library/LaunchAgents/"
plutil -lint "$app/Contents/Library/LaunchAgents/local.anyfile.app.indexer.plist"
plutil -lint "$app/Contents/Info.plist"
codesign --force --sign "$identity" --identifier local.anyfile.app "$app"
codesign --verify --deep --strict "$app"
echo "Built: $app"
