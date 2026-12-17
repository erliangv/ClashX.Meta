#!/bin/bash
set -euo pipefail

usage() {
    printf 'Usage: %s <ClashX Meta.app|ClashX.xcarchive> [output.dmg]\n' "${0##*/}"
}

fail() {
    printf 'package-dmg: %s\n' "$*" >&2
    exit 1
}

if [[ "$#" -eq 1 && ( "$1" == --help || "$1" == -h ) ]]; then
    usage
    exit 0
fi
if [[ "$#" -lt 1 || "$#" -gt 2 ]]; then
    usage >&2
    exit 2
fi

input="${1%/}"
case "$input" in
    *.xcarchive) app="$input/Products/Applications/ClashX Meta.app" ;;
    *.app) app="$input" ;;
    *) fail 'provide a built .app or .xcarchive' ;;
esac
case "$app" in
    /*) ;;
    *) app="$PWD/$app" ;;
esac
[[ -f "$app/Contents/Info.plist" ]] || fail "app bundle not found: $app"
executable="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleExecutable' "$app/Contents/Info.plist" 2>/dev/null)" ||
    fail "invalid or missing CFBundleExecutable in $app"
case "$executable" in
    ''|.|..|*/*) fail "invalid CFBundleExecutable in $app" ;;
esac
[[ -f "$app/Contents/MacOS/$executable" && -x "$app/Contents/MacOS/$executable" ]] ||
    fail "app executable not found: $app/Contents/MacOS/$executable"

output="${2:-ClashX Meta.dmg}"
case "$output" in
    *.dmg) ;;
    *) fail 'the output path must end in .dmg' ;;
esac
case "$output" in
    /*) ;;
    *) output="$PWD/$output" ;;
esac
output_dir="${output%/*}"
[[ -d "$output_dir" ]] || fail "output directory not found: $output_dir"
[[ ! -e "$output" && ! -L "$output" ]] || fail "output already exists: $output"

workdir="$(/usr/bin/mktemp -d "$output_dir/.clashx-meta-dmg.XXXXXXXX")"
trap '/bin/rm -rf "$workdir"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
payload="$workdir/payload"
image="$workdir/image.dmg"
/bin/mkdir "$payload"
/usr/bin/ditto "$app" "$payload/${app##*/}"
/bin/ln -s /Applications "$payload/Applications"
/usr/bin/hdiutil create -fs HFS+ -format UDZO -volname 'ClashX Meta' -srcfolder "$payload" "$image"
/usr/bin/hdiutil verify "$image" >/dev/null

# The image and destination share a filesystem; link without replacing any file.
[[ ! -e "$output" && ! -L "$output" ]] || fail "output already exists: $output"
/bin/ln -h "$image" "$output"
printf 'Created %s\n' "$output"
