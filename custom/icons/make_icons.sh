#!/bin/bash
# Rebuild the app icons from logo-source-1024.png (the brand package's
# white-background master): UU Remote's shape, a white superellipse body
# (848 px at 88 px in a 1024 px canvas) with a soft shadow and hairline edge.
# Windows follows UU Remote's Windows icon instead: no body, the logo on a
# transparent background filling the canvas (png/win-icon-*.png, app_icon.ico).
# Needs ImageMagick (magick) and macOS iconutil.
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
points=$(python3 - <<'PY'
import math
n, a, c = 5.0, 424, 512
print(" ".join(
    f"{c + a * math.copysign(abs(math.cos(t)) ** (2 / n), math.cos(t)):.2f},"
    f"{c + a * math.copysign(abs(math.sin(t)) ** (2 / n), math.sin(t)):.2f}"
    for t in (2 * math.pi * i / 1440 for i in range(1440))))
PY
)
magick -size 1024x1024 xc:black -fill white -draw "polygon $points" -alpha off "$tmp/mask.png"
magick logo-source-1024.png -resize 871x871 -gravity center -background white -extent 1024x1024 "$tmp/logo.png"
magick "$tmp/logo.png" "$tmp/mask.png" -alpha off -compose CopyOpacity -composite "$tmp/body.png"
magick "$tmp/mask.png" -evaluate multiply 0.20 -blur 0x10 "$tmp/shadow-alpha.png"
magick -size 1024x1024 xc:black "$tmp/shadow-alpha.png" -alpha off -compose CopyOpacity -composite \
  -page +0+8 -background none -flatten "$tmp/shadow.png"
magick -size 1024x1024 xc:none -fill none -stroke "rgba(0,0,0,0.08)" -strokewidth 2 \
  -draw "polygon $points" "$tmp/edge.png"
magick -size 1024x1024 xc:none "$tmp/shadow.png" -composite "$tmp/body.png" -composite \
  "$tmp/edge.png" -composite -depth 8 -define png:color-type=6 icon-1024.png
mkdir -p png
for size in 16 24 32 48 64 128 256 512; do
  magick icon-1024.png -filter Lanczos -resize ${size}x${size} -depth 8 -define png:color-type=6 png/icon-$size.png
done
set="$tmp/AppIcon.iconset"; mkdir "$set"
for size in 16 32 128 256 512; do
  magick icon-1024.png -filter Lanczos -resize ${size}x${size} -depth 8 "$set/icon_${size}x${size}.png"
  double=$((size * 2))
  magick icon-1024.png -filter Lanczos -resize ${double}x${double} -depth 8 "$set/icon_${size}x${size}@2x.png"
done
iconutil -c icns "$set" -o AppIcon.icns
# Windows: alpha from the white background, colors un-blended from white.
magick logo-source-1024.png -fx "min(1,(1-min(r,min(g,b)))/0.92)" -colorspace gray "$tmp/alpha.png"
trim=$(magick "$tmp/alpha.png" -threshold 50% -format "%@" info:)
magick logo-source-1024.png "$tmp/alpha.png" -fx "v.r<0.004 ? 1 : 1-(1-u)/v.r" \
  -crop "$trim" +repage "$tmp/colors.png"
magick "$tmp/alpha.png" -crop "$trim" +repage "$tmp/cut-alpha.png"
magick "$tmp/colors.png" "$tmp/cut-alpha.png" -alpha off -compose CopyOpacity -composite \
  -compose Over -background none -gravity center -resize 1016x1016 -extent 1024x1024 \
  -depth 8 -define png:color-type=6 "$tmp/win-1024.png"
for size in 16 20 24 32 40 48 64 96 128 256; do
  magick "$tmp/win-1024.png" -filter Lanczos -resize ${size}x${size} -depth 8 \
    -define png:color-type=6 png/win-icon-$size.png
done
python3 - <<'PY'
import struct
sizes = (16, 20, 24, 32, 40, 48, 64, 96, 128, 256)
images = [open(f"png/win-icon-{s}.png", "rb").read() for s in sizes]
offset = 6 + 16 * len(images)
out = [struct.pack("<HHH", 0, 1, len(images))]
for size, data in zip(sizes, images):
    out.append(struct.pack("<BBBBHHII", size % 256, size % 256, 0, 0, 1, 32, len(data), offset))
    offset += len(data)
open("app_icon.ico", "wb").write(b"".join(out + images))
PY
echo "Icons rebuilt."
