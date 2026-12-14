#!/bin/bash
# Maintainers only. Requires rsvg-convert (brew install librsvg).
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
icons="$tmp/Beanview.iconset"
mkdir "$icons"
for size in 16 32 128 256 512; do
  base="$icons/icon_${size}x${size}"
  rsvg-convert -w "$size" Beanview.svg -o "$base.png"
  rsvg-convert -w "$((size * 2))" Beanview.svg -o "$base@2x.png"
done
iconutil -c icns "$icons" -o Beanview.icns
