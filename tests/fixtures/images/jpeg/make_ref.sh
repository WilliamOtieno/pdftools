#!/usr/bin/env bash
# Regenerates the JPEG fixtures made by this script and the reference
# pixels of every fixture in this directory, for src/pdf/render/jpeg.zig.
#
# Needs ImageMagick 7 (magick) and libjpeg-turbo's cjpeg (3.0 or later, for
# -lossless and 12-bit output). The other .jpg files here (exif_*, gs_*,
# im_cmyk, im_dpcm, im_progressive_*, sips_*) come from elsewhere and are
# left alone.
#
# References are raw 8-bit samples named after the JPEG: .gray, .rgb or
# .cmyk, with the dimensions given by the JPEG header. They are decoded by
# ImageMagick, whose libjpeg(-turbo) uses the accurate integer IDCT and
# fancy upsampling. ImageMagick inverts CMYK JPEGs on reading (Adobe stores
# them inverted), so a .cmyk reference holds 255 minus the stored value.
#
# Usage: tests/fixtures/images/jpeg/make_ref.sh
set -euo pipefail
cd "$(dirname "$0")"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# A synthetic picture: smooth colour gradients plus hard edges, which show
# chroma upsampling and IDCT errors. Usage: picture WIDTH HEIGHT OUT
picture() {
    local w=$1 h=$2
    magick -size "${w}x${h}" gradient:'#d03020-#2040e0' \
        \( -size "${w}x${h}" radial-gradient:'#ffe060-#106020' \) \
        -compose blend -define compose:args=50 -composite \
        -fill white -draw "circle $((w * 2 / 5)),$((h / 2)) $((w / 2)),$((h * 3 / 5))" \
        -fill black -draw "line 2,$((h - 3)) $((w - 3)),2" \
        "$3"
}

# Usage: ppm WIDTH HEIGHT -> prints the path of a PPM copy of the picture
ppm() {
    local out="$tmp/$1x$2.ppm"
    picture "$1" "$2" "$tmp/$1x$2.png"
    magick "$tmp/$1x$2.png" "$out"
    echo "$out"
}

# Chroma subsampling variants, odd sizes.
picture 45 31 "$tmp/p.png"
magick "$tmp/p.png" -sampling-factor 2x1 -quality 85 im_422.jpg
picture 37 29 "$tmp/p.png"
magick "$tmp/p.png" -sampling-factor 1x2 -quality 85 im_440.jpg
picture 53 21 "$tmp/p.png"
magick "$tmp/p.png" -sampling-factor 4x1 -quality 85 im_411.jpg
# Different ratios per component: Cb 2:1 horizontally, Cr 2:1 vertically.
cjpeg -sample 2x2,1x2,2x1 -quality 85 -outfile cj_mixed_hv.jpg "$(ppm 41 27)"
# Vertical ratios 2 and 4 (the latter is replicated, not interpolated).
cjpeg -sample 1x4,1x2,1x1 -quality 85 -outfile cj_mixed_v4.jpg "$(ppm 26 37)"

# Restart markers every 2 MCUs, 4:2:0.
cjpeg -sample 2x2 -restart 2B -quality 80 -outfile cj_420_rst.jpg "$(ppm 33 17)"
# Progressive 4:2:0 with successive approximation and restart markers
# (end-of-band runs must stop at each interval).
cjpeg -progressive -sample 2x2 -restart 3B -quality 85 -outfile cj_prog_420_rst.jpg "$(ppm 47 35)"
# Progressive grayscale (ImageMagick's script uses successive approximation).
picture 40 30 "$tmp/p.png"
magick "$tmp/p.png" -colorspace gray -interlace JPEG -quality 85 im_prog_gray.jpg
# Sequential with one scan per component (non-interleaved).
printf '0: 0 63 0 0;\n1: 0 63 0 0;\n2: 0 63 0 0;\n' >"$tmp/scans.txt"
cjpeg -sample 2x2 -scans "$tmp/scans.txt" -quality 85 -outfile cj_multiscan.jpg "$(ppm 39 25)"
# Grayscale with 2x2 sampling factors: one component, blocks still 8x8.
cjpeg -grayscale -sample 2x2 -quality 85 -outfile cj_gray_2x2.jpg "$(ppm 35 19)"
# RGB stored without colour transform: Adobe transform 0, ids 'R' 'G' 'B'.
cjpeg -rgb -quality 85 -outfile cj_rgb.jpg "$(ppm 30 22)"

# CMYK whose Adobe marker says "no transform". ImageMagick writes YCCK
# (transform 2), so patch the transform byte of its APP14 segment, which
# directly follows SOI; the samples are then taken as stored.
picture 40 24 "$tmp/p.png"
magick "$tmp/p.png" -colorspace CMYK -quality 85 "$tmp/cmyk.jpg"
if [ "$(head -c 18 "$tmp/cmyk.jpg" | od -An -tx1 | tr -d ' \n')" != "ffd8ffee000e41646f626500640000000002" ]; then
    echo "unexpected APP14 layout in ImageMagick's CMYK JPEG" >&2
    exit 1
fi
cp "$tmp/cmyk.jpg" im_cmyk_t0.jpg
printf '\000' | dd of=im_cmyk_t0.jpg bs=1 seek=17 conv=notrunc status=none

# Coding processes the decoder rejects with error.Unsupported (no references).
small=$(ppm 16 16)
cjpeg -arithmetic -outfile cj_arith.jpg "$small"
cjpeg -precision 12 -outfile cj_12bit.jpg "$small"
cjpeg -lossless 1 -outfile cj_lossless.jpg "$small"

# References for every decodable fixture.
rm -f -- *.gray *.rgb *.cmyk
for f in *.jpg; do
    case "$f" in
    cj_arith.jpg | cj_12bit.jpg | cj_lossless.jpg) continue ;;
    esac
    case "$(magick identify -format '%[colorspace]' "$f")" in
    Gray) ext=gray ;;
    CMYK) ext=cmyk ;;
    *) ext=rgb ;;
    esac
    magick "$f" -depth 8 "$ext:${f%.jpg}.$ext"
done
