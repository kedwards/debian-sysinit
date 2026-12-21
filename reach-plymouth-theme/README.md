# Reach DevOps Plymouth Theme

A native Plymouth **script** theme for Debian- and Ubuntu-based systems. It uses a clean cosmic background, a gradient Reach mark, a gently moving highlight, and a progress bar driven by Plymouth's actual boot-progress callback.

## Contents

- `reach/reach.plymouth` — Plymouth theme descriptor
- `reach/reach.script` — animation, layout, boot-progress and status callbacks
- `reach/background.png` — 16:9 cosmic planetary background
- `reach/reach-mark.png` — gradient Reach lettermark/orbit
- `reach/bar-track.png`, `bar-fill.png`, `bar-glow.png` — progress-bar assets
- `install.sh`, `uninstall.sh` — Debian/Ubuntu-oriented install and removal helpers

## Install (Debian / Ubuntu)

```bash
sudo apt update
sudo apt install plymouth plymouth-themes plymouth-theme-script
unzip reach-plymouth-theme.zip
cd reach-plymouth-theme
sudo ./install.sh
```

Reboot to preview. The installer selects the `reach` theme and rebuilds the initramfs using `plymouth-set-default-theme` when available, or `update-initramfs` as a fallback.

## Test without rebooting

From a graphical session, Plymouth preview behavior varies by distribution and display manager. A basic test is:

```bash
sudo plymouthd --no-daemon --mode=boot
sudo plymouth show-splash
sleep 5
sudo plymouth quit
```

Use a test machine or VM first. A live preview may take over the graphical/console display.

## Notes

- The progress bar follows Plymouth's reported boot progress; the moving glint is decorative.
- The layout scales to the current framebuffer dimensions and is designed for 16:9 and 4:3 modes.
- Plymouth's script plugin and graphics driver support must be available in the initramfs.
- The password-prompt callback is included so an encrypted-root prompt remains visible.
- If the theme does not appear on boot, confirm the `quiet splash` kernel parameters are enabled and rebuild the initramfs after changing the theme.
- This package is an initial theme implementation; validate it on each target Debian/Ubuntu release and hardware/VM graphics configuration before rolling it into automated provisioning.

## License

The generated artwork and theme glue are provided for personal/project use. Adjust branding and colors in the assets and script as needed.
