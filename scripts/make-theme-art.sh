#!/usr/bin/env bash
# Regenerate the derived theme artwork in reach-splash-assets/ and reach-plymouth-theme/:
#   - reach Plymouth logo (reach-mark.png): the logo cropped from the reach splash art,
#     its dark sky turned transparent so it sits on any background.
#   - personal art: the GitHub banner (personal/source/github-banner.jpg) on a 16:9
#     starfield with a caption; Plymouth background, 1920x1080 and 640x480 menu art.
#   - GRUB menu backgrounds (<theme>-grub-1920x1080.jpg): the reach splash with its
#     static progress bar blended out so the boot menu can sit in that band; for
#     personal, the composition itself (it has no fake bar).
#   - GRUB menu fonts (fonts/dejavu-sans-*.pf2).
# JPEGs are baseline: GRUB's jpeg module cannot decode progressive files.
# Needs ImageMagick (convert), grub-mkfont and DejaVu fonts; the build only uses the
# committed outputs.
set -euo pipefail

PROJECT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ASSETS="$PROJECT/reach-splash-assets"
THEMES="$PROJECT/reach-plymouth-theme"
FONT_DIR=/usr/share/fonts/truetype/dejavu
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

jpeg() { convert "$1" -strip -interlace none -sampling-factor 2x2 -quality 92 "$2"; }

# Menu fonts: GRUB's own unicode.pf2 is 16px, tiny on a 1080p menu. ASCII only
# keeps them a few KB (the menu labels are ASCII).
mkdir -p "$ASSETS/fonts"
for size in 18 22; do
  grub-mkfont -r 0x20-0x7E -s "$size" -o "$ASSETS/fonts/dejavu-sans-$size.pf2" "$FONT_DIR/DejaVuSans.ttf"
done

# --- reach: Plymouth logo -------------------------------------------------------
# The ring and "R" around (980,280) in the 1920x1080 art. Alpha = brightness (the
# sky is near black), limited to the ring and faded out before the horizon glow.
reach_src="$ASSETS/reach/reach-1920x1080.png"
convert "$reach_src" -crop 500x500+730+30 +repage "$WORK/mark.png"
convert "$WORK/mark.png" -colorspace gray -level 6%,30% "$WORK/mark-lum.png"
convert -size 500x500 xc:black -fill white -draw "circle 250,250 250,22" -blur 0x6 "$WORK/mark-ring.png"
convert -size 500x340 xc:white \( -size 500x36 gradient:white-black \) -size 500x124 xc:black \
  -append "$WORK/mark-fade.png"
convert "$WORK/mark-lum.png" "$WORK/mark-ring.png" -compose multiply -composite \
  "$WORK/mark-fade.png" -compose multiply -composite "$WORK/mark-alpha.png"
convert "$WORK/mark.png" "$WORK/mark-alpha.png" -alpha off -compose copy_opacity -composite \
  -resize 420x420 "$THEMES/reach/reach-mark.png"

# --- reach: GRUB background -------------------------------------------------------
convert -size 1920x1080 xc:black -fill white -draw "roundrectangle 380,660 1540,830 50,50" \
  -blur 0x26 -level 0,50% "$WORK/grub-mask.png"
convert -size 1920x1080 'gradient:srgb(1%,2%,10%)-srgb(0.3%,1%,7.5%)' "$WORK/grub-fill.png"
# reach-* ("Reach DevOps Engineering") is the installed system's boot art;
# reach-installer-* ("Reach DevOps Installer") is used on the ISO menus.
for variant in reach reach-installer; do
  convert "$ASSETS/reach/$variant-1920x1080.png" "$WORK/grub-fill.png" "$WORK/grub-mask.png" \
    -composite "$WORK/$variant-grub.png"
  jpeg "$WORK/$variant-grub.png" "$ASSETS/reach/$variant-grub-1920x1080.jpg"
done

# --- personal: banner composition -------------------------------------------------
# Starfield in the banner's navy (its top edge is about #050926), the banner as a
# full-width band with feathered edges above the middle, and a caption under it.
# The lower third stays clear for the Plymouth progress bar and the GRUB menu.
banner="$ASSETS/personal/source/github-banner.jpg"
convert -size 1920x1080 'gradient:#060a28-#020310' "$WORK/sky.png"
convert -size 1920x1080 xc: -seed 7 +noise Random -channel G -separate +channel \
  -threshold 99.93% -blur 0x0.7 -evaluate multiply 0.8 "$WORK/stars.png"
convert "$WORK/sky.png" "$WORK/stars.png" -compose screen -composite "$WORK/base.png"
convert "$banner" -resize 1920x "$WORK/band.png"                       # 1920x384
convert -size 1920x70 gradient:black-white -size 1920x244 xc:white \
  -size 1920x70 gradient:white-black -append "$WORK/band-mask.png"
convert "$WORK/band.png" "$WORK/band-mask.png" -alpha off -compose copy_opacity -composite "$WORK/band-a.png"
convert "$WORK/base.png" "$WORK/band-a.png" -geometry +0+170 -compose over -composite \
  -gravity north \
  -font "$FONT_DIR/DejaVuSans.ttf" -fill '#eef1ff' -pointsize 64 -annotate +0+612 'Kevin Edwards' \
  -font "$FONT_DIR/DejaVuSans.ttf" -fill '#9aa6d6' -pointsize 28 \
  -annotate +0+700 'github.com/kedwards   ·   kevinedwards.ca' \
  "$WORK/personal.png"
cp "$WORK/personal.png" "$ASSETS/personal/personal-1920x1080.png"
jpeg "$WORK/personal.png" "$ASSETS/personal/personal-1920x1080.jpg"
jpeg "$WORK/personal.png" "$ASSETS/personal/personal-grub-1920x1080.jpg"
# Plymouth draws its own bar and status below the caption.
cp "$WORK/personal.png" "$THEMES/personal/background.png"
# 640x480 (isolinux): the 16:9 art at the top, the menu rows below it.
convert -size 640x480 xc:'#030515' \( "$WORK/personal.png" -resize 640x360 \) -geometry +0+24 \
  -composite "$WORK/personal-640.png"
cp "$WORK/personal-640.png" "$ASSETS/personal/personal-640x480.png"
jpeg "$WORK/personal-640.png" "$ASSETS/personal/personal-640x480.jpg"
