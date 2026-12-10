#!/usr/bin/env bash
# Remaster the Ubuntu live-server ISO into an unattended autoinstall ISO with the
# same boot menu, first-boot bootstrap and splash as the Debian one (scripts/build.sh).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
# shellcheck source=scripts/lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

USER_NAME="${USER_NAME:-devops}"
USER_PASSWORD="${USER_PASSWORD:-devops}"
DISK="${DISK:-/dev/nvme0n1}"
UBUNTU_RELEASE="${UBUNTU_RELEASE:-26.04}"
BASE_URL="https://releases.ubuntu.com/$UBUNTU_RELEASE"
TEMPLATE="$PROJECT_DIR/seed/autoinstall.yaml.tmpl"
SEED_DIR="$PROJECT_DIR/seed"
WORK_DIR="$(mktemp -d /tmp/ubuntu-iso-build.XXXXXX)"
trap 'rm -rf "$WORK_DIR"' EXIT

preflight_checks() {
  local cmd
  for cmd in xorriso curl sha256sum python3 openssl md5sum; do
    command -v "$cmd" &>/dev/null || { echo "ERROR: $cmd not found"; exit 1; }
  done
  # The name goes unquoted into shell, YAML and file names.
  [[ "$USER_NAME" =~ ^[a-z_][a-z0-9_-]*$ ]] || { echo "ERROR: invalid USER_NAME '$USER_NAME'"; exit 1; }
  if [[ -n "${WIFI_SSID:-}" && -z "${WIFI_PSK:-}" ]]; then
    echo "ERROR: WIFI_SSID is set but WIFI_PSK is empty"; exit 1
  fi
}

download_and_verify_iso() {
  local sums iso_file expected_sha actual_sha
  sums="$(curl -fsSL --connect-timeout 5 --max-time 30 "$BASE_URL/SHA256SUMS")"
  # Newest point release of the live-server ISO, e.g. ubuntu-26.04.1-live-server-amd64.iso.
  iso_file="$(awk '{ f = $2; sub(/^\*/, "", f) } f ~ /-live-server-amd64\.iso$/ { print f }' <<<"$sums" | sort -V | tail -1)"
  [[ -n "$iso_file" ]] || { echo "ERROR: no live-server ISO listed in $BASE_URL/SHA256SUMS"; exit 1; }
  expected_sha="$(awk -v name="$iso_file" '{ f = $2; sub(/^\*/, "", f) } f == name { print $1; exit }' <<<"$sums")"

  ISO_DOWNLOAD="$PROJECT_DIR/$iso_file"
  local variant=sysinit
  [[ -n "${DOTFILES_REPO:-}" ]] && variant=dotfiles
  OUTPUT_ISO="${OUTPUT_ISO:-$PROJECT_DIR/${iso_file/-live-server-amd64/-$variant}}"

  if [[ ! -f "$ISO_DOWNLOAD" ]]; then
    echo "Downloading $iso_file ..."
    curl -fL --progress-bar --connect-timeout 15 -o "$ISO_DOWNLOAD" "$BASE_URL/$iso_file"
  else
    echo "Found cached ISO: $ISO_DOWNLOAD"
  fi

  echo "Verifying SHA256 ..."
  actual_sha="$(sha256sum "$ISO_DOWNLOAD" | awk '{print $1}')"
  if [[ "$actual_sha" != "$expected_sha" ]]; then
    echo "ERROR: SHA256 mismatch for $ISO_DOWNLOAD (delete it to download again)"
    exit 1
  fi
  echo "SHA256 OK"
}

# One NoCloud autoinstall seed per network x partitioning entry, like render_preseed_variants.
render_autoinstall_variants() {
  echo "Rendering autoinstall variants ..."
  local ssh_pub_key password_hash
  ssh_pub_key="$(resolve_ssh_pubkey)"
  [[ -n "$ssh_pub_key" ]] || { echo "ERROR: No SSH public key found (checked ~/.ssh/ and 1Password agent)"; exit 1; }
  password_hash="$(openssl passwd -6 "$USER_PASSWORD")"

  mkdir -p "$WORK_DIR/sysinit"
  # Values go in as JSON, which YAML reads as flow style: no quoting or escaping
  # problems with Wi-Fi passphrases, keys or the password hash.
  TEMPLATE="$TEMPLATE" OUT_DIR="$WORK_DIR/sysinit" DISK="$DISK" USER_NAME="$USER_NAME" \
    PASSWORD_HASH="$password_hash" SSH_PUB_KEY="$ssh_pub_key" \
    WIFI_SSID="${WIFI_SSID:-}" WIFI_PSK="${WIFI_PSK:-}" python3 -I - <<'PY'
import json, os

e = os.environ
tmpl = open(e["TEMPLATE"]).read()
disk = e["DISK"]
storage = {
    "disk": {"layout": {"name": "lvm", "sizing-policy": "all", "match": {"path": disk}}},
    "free": {"layout": {"name": "direct", "mode": "use_gap", "match": {"path": disk}}},
    "manual": {"layout": {"name": "direct"}},  # the default shown on the storage screen
}
wifi_net = None
if e["WIFI_SSID"]:
    wifi_net = {
        "version": 2,
        "ethernets": {"wired": {"match": {"name": "e*"}, "dhcp4": True, "optional": True}},
        "wifis": {"wifi": {"match": {"name": "wl*"}, "dhcp4": True,
                           "access-points": {e["WIFI_SSID"]: {"password": e["WIFI_PSK"]}}}},
    }

for net in ("wired", "wifi"):
    for part in ("disk", "free", "manual"):
        interactive = []
        if net == "wifi" and not wifi_net:
            interactive.append("network")
        if part == "manual":
            interactive.append("storage")
        out = tmpl
        out = out.replace("@@INTERACTIVE@@", json.dumps(interactive))
        net_line = "network: " + json.dumps(wifi_net) if net == "wifi" and wifi_net else ""
        out = out.replace("  @@NETWORK@@\n", f"  {net_line}\n" if net_line else "")
        out = out.replace("@@STORAGE@@", "storage: " + json.dumps(storage[part]))
        out = out.replace("@@PASSWORD_HASH@@", json.dumps(e["PASSWORD_HASH"]))
        out = out.replace("@@SSH_PUB_KEY@@", json.dumps(e["SSH_PUB_KEY"]))
        out = out.replace("@@USER_NAME@@", e["USER_NAME"])
        assert "@@" not in out.split("autoinstall:", 1)[1], "unrendered placeholder"
        # NoCloud seed per entry: cloud-init needs the #cloud-config header and a meta-data file.
        d = f'{e["OUT_DIR"]}/{net}-{part}'
        os.makedirs(d)
        with open(f"{d}/user-data", "w") as f:
            f.write("#cloud-config\n" + out)
        open(f"{d}/meta-data", "w").close()
PY
  render_iso_seed_files "$SEED_DIR" "$WORK_DIR/sysinit" "$USER_NAME" "${DOTFILES_REPO:-}"
}

# Same menu as the Debian ISO's GRUB: Ethernet/Hyprland installs on top, Wi-Fi and
# i3 under "Advanced options". Ubuntu boots GRUB for both BIOS and UEFI.
configure_grub() {
  echo "Configuring GRUB ..."
  xorriso -osirrox on -indev "$ISO_DOWNLOAD" -extract /boot/grub/grub.cfg "$WORK_DIR/grub.orig.cfg" \
    -extract /md5sum.txt "$WORK_DIR/md5sum.txt" 2>/dev/null
  chmod u+w "$WORK_DIR/grub.orig.cfg" "$WORK_DIR/md5sum.txt"
  # Kernel and initrd paths from the ISO's own first entry (casper/vmlinuz, casper/initrd).
  local kernel initrd
  kernel="$(awk '$1 == "linux" { print $2; exit }' "$WORK_DIR/grub.orig.cfg")"
  initrd="$(awk '$1 == "initrd" { print $2; exit }' "$WORK_DIR/grub.orig.cfg")"
  [[ -n "$kernel" && -n "$initrd" ]] || { echo "ERROR: no linux/initrd line in the ISO's grub.cfg"; exit 1; }

  write_grub_theme "$SEED_DIR" "$WORK_DIR/grub-theme"

  local wifi_label="WiFi"
  [[ -n "${WIFI_SSID:-}" ]] && wifi_label="WiFi, baked-in network"
  local grub_cfg grub_top='' grub_adv='' grub_i3=''
  grub_cfg="$(grub_cfg_header '$prefix/sysinit/theme.txt')"$'\n'

  local desktop desktop_label part part_label net net_label params entry
  for desktop in hyprland i3; do
    case "$desktop" in
      hyprland) desktop_label="Hyprland" ;;
      i3) desktop_label="i3" ;;
    esac
    for part in disk free manual; do
      case "$part" in
        disk) part_label="ERASES WHOLE DISK" ;;
        free) part_label="dual-boot, free space" ;;
        manual) part_label="dual-boot, choose partitions" ;;
      esac
      for net in wired wifi; do
        case "$net" in
          wired) net_label="Ethernet" ;;
          wifi) net_label="$wifi_label" ;;
        esac
        # NoCloud seed on the ISO (`\;` is GRUB's escape for the `;`); `autoinstall` skips the
        # "continue with autoinstall?" confirmation.
        params="autoinstall ds=nocloud\\;s=/cdrom/sysinit/$net-$part/"
        [[ "$desktop" == i3 ]] && params+=" sysinit_desktop=i3"
        entry=$'\n'"menuentry \"$desktop_label - $part_label ($net_label)\" {"$'\n'
        entry+="    linux $kernel $params ---"$'\n'
        entry+="    initrd $initrd"$'\n}\n'
        case "$desktop:$net" in
          hyprland:wired) grub_top+="$entry" ;;
          hyprland:wifi) grub_adv+="$entry" ;;
          i3:*) grub_i3+="$entry" ;;
        esac
      done
    done
  done

  grub_cfg+="$grub_top"
  grub_cfg+=$'\nsubmenu "Advanced options (Wi-Fi, i3)" --hotkey=a {\n'"$grub_adv"
  grub_cfg+=$'\nsubmenu "i3" {\n'"$grub_i3"$'}\n'
  grub_cfg+=$'}\n'
  printf '%s' "$grub_cfg" > "$WORK_DIR/grub.cfg"

  # Keep the ISO's integrity check (md5sum.txt) right for the replaced grub.cfg.
  local sum
  sum="$(md5sum "$WORK_DIR/grub.cfg" | awk '{print $1}')"
  awk -v sum="$sum" '$2 == "./boot/grub/grub.cfg" { $1 = sum } { print }' "$WORK_DIR/md5sum.txt" > "$WORK_DIR/md5sum.new"
  mv "$WORK_DIR/md5sum.new" "$WORK_DIR/md5sum.txt"
}

generate_iso() {
  echo "Building output ISO: $OUTPUT_ISO ..."
  rm -f "$OUTPUT_ISO"
  # replay keeps the original El Torito / hybrid MBR / GPT boot setup.
  xorriso -indev "$ISO_DOWNLOAD" -outdev "$OUTPUT_ISO" \
    -map "$WORK_DIR/sysinit" /sysinit \
    -map "$WORK_DIR/grub-theme" /boot/grub/sysinit \
    -map "$WORK_DIR/grub.cfg" /boot/grub/grub.cfg \
    -map "$WORK_DIR/md5sum.txt" /md5sum.txt \
    -boot_image any replay
  echo "Done: $OUTPUT_ISO"
}

preflight_checks
download_and_verify_iso
render_autoinstall_variants
configure_grub
generate_iso
