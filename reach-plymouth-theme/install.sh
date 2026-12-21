#!/usr/bin/env bash
set -euo pipefail

THEME_NAME=reach
THEME_DIR="/usr/share/plymouth/themes/${THEME_NAME}"
SOURCE_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/${THEME_NAME}"

if (( EUID != 0 )); then
  printf 'Run this installer with sudo: sudo %s\n' "$0" >&2
  exit 1
fi
if [[ ! -f "$SOURCE_DIR/reach.plymouth" || ! -f "$SOURCE_DIR/reach.script" ]]; then
  printf 'Theme files not found beside installer.\n' >&2
  exit 1
fi

install -d -m 0755 "$THEME_DIR"
install -m 0644 "$SOURCE_DIR"/* "$THEME_DIR/"

if command -v plymouth-set-default-theme >/dev/null 2>&1; then
  plymouth-set-default-theme -R "$THEME_NAME"
else
  install -d -m 0755 /etc/plymouth
  if [[ -f /etc/plymouth/plymouthd.conf ]]; then
    cp -a /etc/plymouth/plymouthd.conf "/etc/plymouth/plymouthd.conf.backup.$(date +%Y%m%d%H%M%S)"
  fi
  if [[ -f /etc/plymouth/plymouthd.conf ]]; then
    if grep -q '^Theme=' /etc/plymouth/plymouthd.conf; then
      sed -i "s/^Theme=.*/Theme=${THEME_NAME}/" /etc/plymouth/plymouthd.conf
    else
      printf '\n[Daemon]\nTheme=%s\n' "$THEME_NAME" >> /etc/plymouth/plymouthd.conf
    fi
  else
    printf '[Daemon]\nTheme=%s\n' "$THEME_NAME" > /etc/plymouth/plymouthd.conf
  fi
  if command -v update-initramfs >/dev/null 2>&1; then
    update-initramfs -u -k all
  elif command -v dracut >/dev/null 2>&1; then
    dracut --regenerate-all --force
  else
    printf 'Theme installed. Rebuild your initramfs with your distribution tooling.\n'
  fi
fi
printf '\nReach Plymouth theme installed. Reboot to preview.\n'
