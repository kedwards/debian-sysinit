#!/usr/bin/env bash
set -euo pipefail
if (( EUID != 0 )); then
  printf 'Run this uninstaller with sudo: sudo %s\n' "$0" >&2
  exit 1
fi
rm -rf /usr/share/plymouth/themes/reach
if command -v plymouth-set-default-theme >/dev/null 2>&1; then
  plymouth-set-default-theme --reset --rebuild-initrd
elif command -v update-initramfs >/dev/null 2>&1; then
  update-initramfs -u -k all
fi
printf 'Reach theme removed. A default theme may need to be selected manually.\n'
