#!/bin/sh
#
# Render the mock scenario pictures from server/mock/art/*.svg into
# server/mock/images/, under the file IDs basic.json links to.
# Needs rsvg-convert.
#
# Usage: tools/mock-images.sh

set -e

cd "$(dirname "$0")/../server/mock"

# NAME ID-SUFFIX WIDTH
while read -r name id width; do
    out="images/file_00000000-0000-4000-8000-000000000$id.png"
    rsvg-convert -w "$width" -o "$out" "art/$name.svg"
    echo "$name: $out"
done <<EOF
self 000 256
aster 001 256
bramble 002 256
cinder 003 256
dune 004 256
ember 005 256
stranger 099 256
group-harbor 0e1 256
group-lantern 0e2 256
group-choir 0e3 256
banner-harbor 0e4 1024
harbor-dusk f01 1024
two-hills f02 1024
icon-star f03 512
icon-ring f04 512
sticker-heart f05 512
sticker-tile f06 512
emoji-grin f07 256
emoji-pulse f08 256
print-market f09 1024
print-harbor f0a 1024
item-lantern f0b 512
item-drone f0c 512
item-badge f0d 512
item-crate f0e 512
EOF
