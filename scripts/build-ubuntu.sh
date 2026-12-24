#!/usr/bin/env bash
# Remaster the Ubuntu live-server ISO into an unattended autoinstall ISO with the
# same boot menu, first-boot bootstrap and splash as the Debian one (scripts/build.sh).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
# shellcheck source=scripts/lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
DISTRO="${DISTRO:-ubuntu}"
configure_install_inputs

USER_NAME="${USER_NAME:-devops}"
# Optional: bakes the user into the ISO. When unset the installer asks for the user info.
USER_PASSWORD="${USER_PASSWORD:-}"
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
  local ssh_pub_key password_hash=""
  ssh_pub_key="$(resolve_ssh_pubkey)"
  [[ -n "$ssh_pub_key" ]] || { echo "ERROR: No SSH public key found in ~/.ssh or an SSH agent; set SSH_KEY to a public key or its path"; exit 1; }
  print_baked_inputs "$ssh_pub_key"
  [[ -z "$USER_PASSWORD" ]] || password_hash="$(openssl passwd -6 "$USER_PASSWORD")"

  mkdir -p "$WORK_DIR/sysinit"
  # Values go in as JSON, which YAML reads as flow style: no quoting or escaping
  # problems with WiFi passphrases, keys or the password hash.
  TEMPLATE="$TEMPLATE" OUT_DIR="$WORK_DIR/sysinit" DISK="$DISK" USER_NAME="$USER_NAME" \
    PASSWORD_HASH="$password_hash" SSH_PUB_KEY="$ssh_pub_key" \
    DESKTOP="$DESKTOP" WORK="$WORK" PLYMOUTH_THEME="$PLYMOUTH_THEME" \
    WIFI_SSID="${WIFI_SSID:-}" WIFI_PASSWORD="${WIFI_PASSWORD:-}" \
    LUKS_PASSWORD="${LUKS_PASSWORD:-}" python3 -I - <<'PY'
import json, os

e = os.environ
tmpl = open(e["TEMPLATE"]).read()
# Guided encrypted LVM in the storage screen defaults to a 100 GiB scaled root LV,
# so grow the root LV to fill the VG after install. Not needed with LUKS_PASSWORD, which
# skips that screen and uses the same full-size layout as the unencrypted entry.
root_lv_fill = """    - |
      set -eu
      curtin in-target -- bash -c '
        set -eu
        root_dev="$(findmnt -no SOURCE /)"
        vg="$(lvs --noheadings -o vg_name "$root_dev" 2>/dev/null | tr -d " ")" || exit 0
        [ -n "$vg" ] || exit 0
        if [ "$(vgs --noheadings -o vg_free_count "$vg" | tr -d " ")" -gt 0 ]; then
          lvextend -r -l +100%FREE "$root_dev"
        fi
      '
"""
storage = {
    "disk": {"layout": {"name": "lvm", "sizing-policy": "all", "match": {"path": e["DISK"]}}},
    "manual": {"layout": {"name": "direct"}},  # the default shown on the storage screen
}
if e["LUKS_PASSWORD"]:
    storage["disk-luks"] = {"layout": {**storage["disk"]["layout"], "password": e["LUKS_PASSWORD"]}}
# No password hash means the identity section must be omitted and the identity
# screen shown; Subiquity requires a complete identity section when present.
identity = {
    "hostname": "ubuntu",
    "realname": e["USER_NAME"],
    "username": e["USER_NAME"],
    "password": e["PASSWORD_HASH"],
} if e["PASSWORD_HASH"] else None
wired_net = {
    "version": 2,
    "ethernets": {"wired": {"match": {"name": "e*"}, "dhcp4": True, "critical": True}},
}
# "wifi" is a placeholder: seed/ubuntu-wifi-connect.py renames it to the real interface.
wifi_net = {
    "version": 2,
    "ethernets": {"wired": {"match": {"name": "e*"}, "dhcp4": True, "optional": True}},
    "wifis": {"wifi": {"dhcp4": True, "critical": True,
                       "access-points": {e["WIFI_SSID"]: {"password": e["WIFI_PASSWORD"]}}}},
} if e["WIFI_SSID"] else None
networks = {"wired": wired_net, "wifi": wifi_net}
for net, network in networks.items():
    for part in ("disk", "disk-luks", "manual"):
        interactive = []
        if network is None:
            interactive.append("network")
        if part == "manual" or part not in storage:
            interactive.append("storage")
        if identity is None:
            interactive.append("identity")
        out = tmpl
        out = out.replace("@@INTERACTIVE@@", json.dumps(interactive))
        identity_line = "identity: " + json.dumps(identity) if identity else ""
        out = out.replace("  @@IDENTITY@@\n", f"  {identity_line}\n" if identity_line else "")
        out = out.replace(
            "  @@EARLY_COMMANDS@@\n",
            "  early-commands: [/usr/bin/python3 /cdrom/sysinit/ubuntu-wifi-connect.py]\n"
            if net == "wifi" and network else "")
        out = out.replace("  @@ROOT_LV_FILL@@\n", root_lv_fill if part not in storage else "")
        out = out.replace("@@SSH_PUB_KEY@@", json.dumps(e["SSH_PUB_KEY"]))
        out = out.replace("@@DESKTOP@@", e["DESKTOP"])
        out = out.replace("@@WORK@@", e["WORK"])
        out = out.replace("@@PLYMOUTH_THEME@@", e["PLYMOUTH_THEME"])
        # Sections with passphrases go in after the check: those may contain anything.
        before, after = out.split("  @@NETWORK@@\n  @@STORAGE@@\n")
        assert "@@" not in before.split("autoinstall:", 1)[1] + after, "unrendered placeholder"
        sections = {"network": network, "storage": storage.get(part)}
        out = before + "".join(
            f"  {key}: {json.dumps(value)}\n" for key, value in sections.items() if value) + after
        # NoCloud seed per entry: cloud-init needs the #cloud-config header and a meta-data file.
        d = f'{e["OUT_DIR"]}/{net}-{part}'
        os.makedirs(d)
        with open(f"{d}/user-data", "w") as f:
            f.write("#cloud-config\n" + out)
        open(f"{d}/meta-data", "w").close()
PY
  render_iso_seed_files "$SEED_DIR" "$WORK_DIR/sysinit" "${DOTFILES_REPO:-}"
  cp "$SEED_DIR/ubuntu-wifi-connect.py" "$WORK_DIR/sysinit/"
}

# Same selected-desktop choices as Debian, plus a LUKS whole-disk entry even without LUKS_PASSWORD.
# Ubuntu boots GRUB for BIOS and UEFI.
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
  [[ -z "${WIFI_SSID:-}" ]] || wifi_label="WiFi, baked-in network"
  local grub_cfg
  grub_cfg="$(grub_cfg_header '$prefix/sysinit/theme.txt')"$'\n'

  local desktop_label part part_label net net_label params entry
  case "$DESKTOP" in
    hyprland) desktop_label="Hyprland" ;;
    i3) desktop_label="i3" ;;
    none) desktop_label="Headless" ;;
  esac
  for part in disk disk-luks manual; do
    case "$part" in
      disk) part_label="ERASES WHOLE DISK" ;;
      disk-luks) part_label="ERASES WHOLE DISK + LUKS" ;;
      manual) part_label="choose partitions" ;;
    esac
    for net in wired wifi; do
      case "$net" in
        wired) net_label="Ethernet" ;;
        wifi) net_label="$wifi_label" ;;
      esac
      # NoCloud seed on the ISO (`\;` is GRUB's escape for the `;`); `autoinstall` skips the
      # "continue with autoinstall?" confirmation.
      params="autoinstall ds=nocloud\\;s=/cdrom/sysinit/$net-$part/"
      entry=$'\n'"menuentry \"$desktop_label - $part_label ($net_label)\" {"$'\n'
      entry+="    linux $kernel $params ---"$'\n'
      entry+="    initrd $initrd"$'\n}\n'
      grub_cfg+="$entry"
    done
  done
  printf '%s' "$grub_cfg" > "$WORK_DIR/grub.cfg"

  # Keep the ISO's integrity check (md5sum.txt) right for the replaced grub.cfg.
  local sum
  sum="$(md5sum "$WORK_DIR/grub.cfg" | awk '{print $1}')"
  awk -v sum="$sum" '$2 == "./boot/grub/grub.cfg" { $1 = sum } { print }' "$WORK_DIR/md5sum.txt" > "$WORK_DIR/md5sum.new"
  mv "$WORK_DIR/md5sum.new" "$WORK_DIR/md5sum.txt"
}

generate_iso() {
  echo "Building output ISO: $OUTPUT_ISO ..."
  local theme_args=()
  if [[ -d "$WORK_DIR/grub-theme" ]]; then
    theme_args=(-map "$WORK_DIR/grub-theme" /boot/grub/sysinit)
  fi
  rm -f "$OUTPUT_ISO"
  # replay keeps the original El Torito / hybrid MBR / GPT boot setup.
  xorriso -indev "$ISO_DOWNLOAD" -outdev "$OUTPUT_ISO" \
    -map "$WORK_DIR/sysinit" /sysinit \
    "${theme_args[@]}" \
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
