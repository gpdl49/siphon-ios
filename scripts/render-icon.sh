#!/usr/bin/env bash
# Renders artwork/AppIcon.svg to the 1024px app icon PNG without an alpha
# channel (App Store Connect rejects icons with one).
# Needs librsvg (`brew install librsvg`) and python3.
set -euo pipefail
cd "$(dirname "$0")/.."
out=Siphon/Assets.xcassets/AppIcon.appiconset/AppIcon.png
tmp=$(mktemp -d "${TMPDIR:-/tmp}/siphon-icon.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
rsvg-convert -w 1024 -h 1024 artwork/AppIcon.svg -o "$tmp/icon.png"
python3 -I scripts/flatten-png.py "$tmp/icon.png" "$out"
file "$out"
