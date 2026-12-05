#!/bin/sh
# Archive an existing signed app without rebuilding or changing its signature.
set -eu
if [ "$#" -lt 1 ] || [ "$#" -gt 2 ]; then
    echo "Usage: $0 path/to/App.app [output.zip]" >&2
    exit 2
fi
app="$(cd "$(dirname "$1")" && pwd -P)/$(basename "$1")"
case "$app" in *.app) ;; *) echo "Expected an .app bundle" >&2; exit 2 ;; esac
plist="$app/Contents/Info.plist"
/usr/bin/plutil -lint "$plist"
executable=$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$plist")
test -x "$app/Contents/MacOS/$executable"
helper_relative="Contents/Library/LoginItems/AnyFileIndexer.app/Contents/MacOS/AnyFileIndexer"
if [ -d "$app/Contents/Library/LoginItems/AnyFileIndexer.app" ]; then
    test -x "$app/$helper_relative"
fi
/usr/bin/codesign --verify --deep --strict "$app"
archive="${2:-${app%.app}.zip}"
case "$archive" in *.zip) ;; *) echo "Output must end in .zip" >&2; exit 2 ;; esac
archive="$(cd "$(dirname "$archive")" && pwd -P)/$(basename "$archive")"
case "$archive" in "$app"/*) echo "Archive must be outside the app" >&2; exit 2 ;; esac
temporary=$(mktemp -d "${TMPDIR:-/tmp}/em-package.XXXXXX")
trap 'rm -rf "$temporary"' EXIT HUP INT TERM
/usr/bin/ditto -c -k --sequesterRsrc --keepParent "$app" "$temporary/app.zip"
# Check the delivered form, including executable permissions after extraction.
/usr/bin/ditto -x -k "$temporary/app.zip" "$temporary/extracted"
restored="$temporary/extracted/$(basename "$app")"
test -x "$restored/Contents/MacOS/$executable"
if [ -d "$restored/Contents/Library/LoginItems/AnyFileIndexer.app" ]; then
    test -x "$restored/$helper_relative"
fi
/usr/bin/codesign --verify --deep --strict "$restored"
/usr/bin/diff -rq "$app" "$restored"
mv -f "$temporary/app.zip" "$archive"
(
    cd "$(dirname "$archive")"
    /usr/bin/shasum -a 256 "$(basename "$archive")" > "$(basename "$archive").sha256"
)
echo "Verified archive: $archive"
echo "Checksum: $archive.sha256"
echo "Packaging preserves the existing signature; it does not add Developer ID signing or notarization."
