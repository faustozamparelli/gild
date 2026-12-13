#!/bin/sh
# Builds and packages a release archive for GitHub Releases and Homebrew Cask.
# Usage: ./scripts/release.sh (bump the VERSION file first)
set -eu
cd "$(dirname "$0")/.."

# Version and build number live in the VERSION file ("0.1.1 2"); the
# environment can override them.
read -r file_version file_build < "$(dirname "$0")/../VERSION"
VERSION="${VERSION:-$file_version}"
BUILD="${BUILD:-$file_build}"

VERSION="$VERSION" BUILD="$BUILD" ./scripts/build.sh

# Public builds need a stable signature ("Ciak Local Signing" or a Developer
# ID): an ad-hoc one changes every build, so users would lose their screen,
# camera and microphone permissions on each update.
if codesign -dv build/Gild.app 2>&1 | grep -q "Signature=adhoc"; then
    echo "error: build/Gild.app is ad-hoc signed. Install the \"Ciak Local Signing\" certificate or set GILD_SIGNING_IDENTITY to a Developer ID, then run again." >&2
    exit 1
fi

mkdir -p dist
archive="dist/Gild-${VERSION}-macos-arm64.zip"
rm -f "$archive"
ditto -c -k --sequesterRsrc --keepParent build/Gild.app "$archive"
sha="$(shasum -a 256 "$archive" | awk '{print $1}')"
printf "%s  %s\n" "$sha" "$(basename "$archive")" > "dist/SHA256SUMS.txt"

echo "packaged $archive"
echo "sha256:  $sha"
