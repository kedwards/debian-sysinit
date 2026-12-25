Reach / Personal Boot Splash Assets
===================================

Two visual variants are included:
- reach/: Reach DevOps splash art and distro/desktop icon row. reach-* says
  "Reach DevOps Engineering" (installed system's boot menu and splash); reach-installer-*
  says "Reach DevOps Installer" (ISO boot menus).
- personal/: the GitHub banner (personal/source/github-banner.jpg) on a starfield with a
  name caption. Generated, with the GRUB backgrounds and fonts, by scripts/make-theme-art.sh;
  the personal SVGs are from the earlier cosmic artwork.

Each variant is supplied in:
- 1920x1080 (16:9)
- 640x480 (4:3; the full composition is preserved with dark letterboxing if needed)

Formats: PNG, JPG, SVG.

SVG note: the SVG files are scalable containers with the corresponding PNG embedded.
They are convenient for SVG-aware workflows, but the artwork itself is raster and
is not editable vector geometry. For true vector artwork, the logo, text and icons
would need to be rebuilt as separate vector elements.

The artwork includes a static illustrative progress bar. For a real boot sequence,
replace or overlay it with live progress/status from Plymouth or your boot UI.
