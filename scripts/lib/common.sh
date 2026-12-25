# shellcheck shell=bash
# ---------------------------------------------------------------------------
# Host-side helpers, used by scripts/container-run.sh on the host before it
# starts the workspace container. Everything else here runs in the container.
# ---------------------------------------------------------------------------

# Export the host paths and IDs compose.yml uses, passing only bind-mount
# sources that exist: Docker fails on a dangling socket (e.g. a multiplexer with
# no agent forwarded) and creates a missing directory as an empty root-owned one.
export_container_mounts() {
  if [[ ! -S "${SSH_AUTH_SOCK:-}" ]]; then unset SSH_AUTH_SOCK; fi
  if [[ -d "$HOME/.ssh" ]]; then export HOST_SSH_DIR="$HOME/.ssh"; fi
  if [[ -d "$HOME/.1password" ]]; then export HOST_1PASSWORD_DIR="$HOME/.1password"; fi

  HOST_UID="$(id -u)"
  HOST_GID="$(id -g)"
  export HOST_UID HOST_GID
  if [[ -e /dev/kvm ]]; then
    KVM_GID="$(stat -c %g /dev/kvm)"
    export KVM_GID
  fi
}

# Print the public key for an SSH_KEY value: the key itself, or the path of a public
# key file (a private key's path means the .pub next to it).
read_ssh_key_input() {
  local value="${1/#\~\//$HOME/}"
  if [[ "$value" != *$'\n'* && -f "$value" ]]; then
    [[ "$value" == *.pub || ! -f "$value.pub" ]] || value="$value.pub"
    value="$(<"$value")"
  fi
  # Never print the value: it could be a private key.
  if [[ "$value" == *$'\n'* || ! "$value" =~ $SSH_PUBKEY_PATTERN ]]; then
    echo "ERROR: SSH_KEY must be one SSH public key, or the path of a public key file" >&2
    return 1
  fi
  printf '%s\n' "$value"
}
SSH_PUBKEY_PATTERN='^(ssh-|ecdsa-|sk-)[^ ]+ +AAAA'

# Turn SSH_KEY_OP_ITEM into the op://<vault>/<item> form `op read` needs. An item's ID
# or name on its own is looked up; op:// references pass through.
resolve_op_item() {
  local item="$SSH_KEY_OP_ITEM"
  [[ "$item" != op://* ]] || { printf '%s\n' "${item%/}"; return; }
  op item get "$item" --format json |
    python3 -c 'import json, sys; d = json.load(sys.stdin); print("op://" + d["vault"]["id"] + "/" + d["id"])' 2>/dev/null ||
    { echo "ERROR: 1Password item '$item' not found; is op signed in? Try: eval \"\$(op signin)\"" >&2; return 1; }
}

# Export SSH_PUBKEY from SSH_KEY, or else from the "public key" field of 1Password
# item $SSH_KEY_OP_ITEM (an item ID, or e.g. op://Private/ssh). An existing SSH_PUBKEY wins; with
# none set, the container falls back to resolve_ssh_pubkey.
export_ssh_pubkey() {
  [[ -z "${SSH_PUBKEY:-}" ]] || return 0
  if [[ -n "${SSH_KEY:-}" ]]; then
    SSH_PUBKEY="$(read_ssh_key_input "$SSH_KEY")" || return 1
    export SSH_PUBKEY
    return
  fi
  [[ -n "${SSH_KEY_OP_ITEM:-}" ]] || return 0
  local item
  item="$(resolve_op_item)" || return 1
  SSH_PUBKEY="$(op read "$item/public key")" ||
    { echo "ERROR: op read failed for ${SSH_KEY_OP_ITEM}/public key" >&2; return 1; }
  export SSH_PUBKEY
}

# Start a throwaway ssh-agent holding $SSH_KEY_OP_ITEM's private key and point
# SSH_AUTH_SOCK at it. The key is piped from `op read` into ssh-add, so it never
# touches disk. Pair with stop_op_ssh_agent in an EXIT trap.
start_op_ssh_agent() {
  [[ -n "${SSH_KEY_OP_ITEM:-}" ]] || return 0
  local item
  item="$(resolve_op_item)" || return 1
  OP_SSH_AGENT_DIR="$(mktemp -d)"
  local agent_env
  agent_env="$(ssh-agent -s -a "$OP_SSH_AGENT_DIR/agent.sock")"
  eval "$agent_env" >/dev/null
  op read "$item/private key?ssh-format=openssh" | ssh-add -q - ||
    { echo "ERROR: failed to load ${SSH_KEY_OP_ITEM} private key into ssh-agent" >&2; return 1; }
  # This agent holds exactly the item's key, so test scripts should prefer it
  # over key files in ~/.ssh (see setup_ssh_test_auth).
  export SSH_AGENT_ONLY=1
}

stop_op_ssh_agent() {
  [[ -n "${OP_SSH_AGENT_DIR:-}" ]] || return 0
  ssh-agent -k >/dev/null 2>&1 || true
  rm -rf "$OP_SSH_AGENT_DIR"
  OP_SSH_AGENT_DIR=""
  SSH_AGENT_ONLY=""
}

# ---------------------------------------------------------------------------
# Container-side helpers
# ---------------------------------------------------------------------------

configure_install_inputs() {
  DISTRO="${DISTRO:-debian}"
  UBUNTU_RELEASE="${UBUNTU_RELEASE:-26.04}"
  WORK="${WORK:-false}"
  PLYMOUTH_THEME="${PLYMOUTH_THEME:-none}"
  AUTO_INSTALL="${AUTO_INSTALL:-0}"
  case "$DISTRO" in
    debian|ubuntu) ;;
    *) echo "ERROR: DISTRO must be debian or ubuntu" >&2; return 1 ;;
  esac
  [[ "$UBUNTU_RELEASE" =~ ^[0-9]{2}\.(04|10)$ ]] ||
    { echo "ERROR: UBUNTU_RELEASE must look like 26.04 or 26.10" >&2; return 1; }
  case "$WORK" in
    true|false) ;;
    *) echo "ERROR: WORK must be true or false" >&2; return 1 ;;
  esac
  case "$PLYMOUTH_THEME" in
    reach|personal|none) ;;
    *) echo "ERROR: PLYMOUTH_THEME must be reach, personal or none" >&2; return 1 ;;
  esac
  case "$AUTO_INSTALL" in
    0|1) ;;
    *) echo "ERROR: AUTO_INSTALL must be 0 or 1" >&2; return 1 ;;
  esac
  if [[ "$DISTRO" == ubuntu ]] && (( 10#${UBUNTU_RELEASE/./} < 2610 )); then
    DESKTOP="${DESKTOP:-i3}"
    [[ "$DESKTOP" != hyprland ]] ||
      { echo "ERROR: Hyprland requires Ubuntu 26.10 or newer; use DESKTOP=i3" >&2; return 1; }
  else
    DESKTOP="${DESKTOP:-hyprland}"
  fi
  case "$DESKTOP" in
    hyprland|i3|none) ;;
    *) echo "ERROR: DESKTOP must be hyprland, i3 or none" >&2; return 1 ;;
  esac
  check_wifi_inputs && check_luks_input
}

# The passphrase is typed at every boot, before any keyboard layout but US is certain, and
# d-i trims surrounding spaces.
check_luks_input() {
  LUKS_PASSWORD="${LUKS_PASSWORD:-}"
  local LC_ALL=C
  [[ "$LUKS_PASSWORD" != *[!\ -~]* && "$LUKS_PASSWORD" != " "* && "$LUKS_PASSWORD" != *" " ]] ||
    { echo "ERROR: LUKS_PASSWORD must be printable ASCII without leading or trailing spaces" >&2; return 1; }
}

# WIFI_SSID and WIFI_PASSWORD go together; the limits are WPA's.
check_wifi_inputs() {
  WIFI_SSID="${WIFI_SSID:-}"
  WIFI_PASSWORD="${WIFI_PASSWORD:-}"
  [[ -n "$WIFI_SSID$WIFI_PASSWORD" ]] || return 0
  [[ -n "$WIFI_SSID" && -n "$WIFI_PASSWORD" ]] ||
    { echo "ERROR: set both WIFI_SSID and WIFI_PASSWORD, or neither" >&2; return 1; }
  [[ "$WIFI_SSID$WIFI_PASSWORD" != *$'\n'* ]] ||
    { echo "ERROR: WIFI_SSID and WIFI_PASSWORD must be single lines" >&2; return 1; }
  (( ${#WIFI_PASSWORD} >= 8 && ${#WIFI_PASSWORD} <= 63 )) ||
    { echo "ERROR: WIFI_PASSWORD must be 8 to 63 characters" >&2; return 1; }
}

# Say which answers the ISO carries, so a missing one shows at build time rather
# than as an unexpected installer prompt.
print_baked_inputs() {
  local ssh_pubkey="$1"
  echo "Answers on this ISO:"
  if [[ -n "$USER_PASSWORD" ]]; then
    echo "  user:    $USER_NAME, with password"
  else
    echo "  user:    none, the installer asks (USER_NAME is only used together with USER_PASSWORD)"
  fi
  if [[ -n "${WIFI_SSID:-}" ]]; then
    echo "  WiFi:    $WIFI_SSID, with password"
  else
    echo "  WiFi:    none, the WiFi entries ask (set WIFI_SSID and WIFI_PASSWORD)"
  fi
  if [[ -n "${LUKS_PASSWORD:-}" ]]; then
    echo "  LUKS:    with passphrase, on the LUKS entries"
  else
    echo "  LUKS:    none (set LUKS_PASSWORD)"
  fi
  echo "  SSH key: ${ssh_pubkey%% *} ...${ssh_pubkey: -24}"
  if [[ -n "$USER_PASSWORD${WIFI_SSID:-}${LUKS_PASSWORD:-}" ]]; then
    echo "  Credentials are readable from this ISO: keep it private."
  fi
}

# First public key an agent offers. With no keys, `ssh-add -L` prints a message on
# stdout, which must not be taken for a key.
agent_pubkey() {
  SSH_AUTH_SOCK="$1" ssh-add -L 2>/dev/null | grep -E -m1 "$SSH_PUBKEY_PATTERN" || true
}

resolve_ssh_pubkey() {
  local ssh_pubkey="${SSH_PUBKEY:-}"

  if [[ -z "$ssh_pubkey" && -n "${SSH_KEY:-}" ]]; then
    read_ssh_key_input "$SSH_KEY"
    return
  fi
  if [[ -z "$ssh_pubkey" ]]; then
    local keyfile
    for keyfile in ~/.ssh/id_ed25519.pub ~/.ssh/id_rsa.pub ~/.ssh/id_ecdsa.pub; do
      [[ -f "$keyfile" ]] && ssh_pubkey="$(cat "$keyfile")" && break
    done
  fi
  if [[ -z "$ssh_pubkey" && -n "${SSH_AUTH_SOCK:-}" && -S "${SSH_AUTH_SOCK}" ]]; then
    ssh_pubkey="$(agent_pubkey "$SSH_AUTH_SOCK")"
  fi

  if [[ -z "$ssh_pubkey" && -S "${HOME}/.1password/agent.sock" ]]; then
    ssh_pubkey="$(agent_pubkey "${HOME}/.1password/agent.sock")"
  fi

  printf '%s\n' "$ssh_pubkey"
}

is_truthy() {
  case "$1" in
    1|true|TRUE|yes|YES|on|ON) return 0 ;;
    *) return 1 ;;
  esac
}

warn() {
  echo "WARN: $*" >&2
}

setup_ssh_test_auth() {
  SSH_KEY=""
  SSH_AUTH_SOCK_OVERRIDE=""

  # container-run.sh --agent starts an agent holding only SSH_KEY_OP_ITEM's key;
  # use it even when ~/.ssh also has keys, or the build/test keys disagree.
  if [[ "${SSH_AGENT_ONLY:-}" == "1" && -S "${SSH_AUTH_SOCK:-}" ]]; then
    SSH_AUTH_SOCK_OVERRIDE="${SSH_AUTH_SOCK}"
    return
  fi

  local keyfile
  for keyfile in ~/.ssh/id_ed25519 ~/.ssh/id_rsa ~/.ssh/id_ecdsa; do
    [[ -f "$keyfile" ]] && SSH_KEY="$keyfile" && break
  done
  if [[ -z "$SSH_KEY" && -n "${SSH_AUTH_SOCK:-}" && -S "${SSH_AUTH_SOCK}" ]]; then
    SSH_AUTH_SOCK_OVERRIDE="${SSH_AUTH_SOCK}"
  fi

  if [[ -z "$SSH_KEY" && -S "${HOME}/.1password/agent.sock" ]]; then
    SSH_AUTH_SOCK_OVERRIDE="${HOME}/.1password/agent.sock"
  fi

  if [[ -z "$SSH_KEY" && -z "$SSH_AUTH_SOCK_OVERRIDE" ]]; then
    echo "ERROR: No SSH key found (checked ~/.ssh/ and 1Password agent)"
    exit 1
  fi
}

set_kvm_args() {
  KVM_ARGS=()
  if [[ -w /dev/kvm ]]; then KVM_ARGS=(-enable-kvm); fi
}

set_firmware_args() {
  local state_dir="$1"
  FIRMWARE_ARGS=()
  case "${FIRMWARE:-uefi}" in
    bios) return 0 ;;
    uefi) ;;
    *) echo "ERROR: FIRMWARE must be uefi or bios" >&2; return 1 ;;
  esac
  local code="${OVMF_CODE:-/usr/share/OVMF/OVMF_CODE_4M.fd}"
  local vars="${OVMF_VARS:-/usr/share/OVMF/OVMF_VARS_4M.fd}"
  [[ -r "$code" && -r "$vars" ]] ||
    { echo "ERROR: install ovmf or set readable OVMF_CODE and OVMF_VARS paths" >&2; return 1; }
  mkdir -p "$state_dir"
  [[ -f "$state_dir/vars.fd" ]] || cp "$vars" "$state_dir/vars.fd"
  # shellcheck disable=SC2034 # Consumed by the QEMU launchers sourcing this file.
  FIRMWARE_ARGS=(
    -drive "if=pflash,format=raw,unit=0,readonly=on,file=$code"
    -drive "if=pflash,format=raw,unit=1,file=$state_dir/vars.fd"
  )
}

render_cloud_init_user_data() {
  local template_path="$1"
  local output_path="$2"
  local username="$3"
  local user_password="$4"
  local ssh_pubkey="$5"
  local dotfiles_repo="${6:-}"
  local desktop="${7:-none}"
  # Debian suite to dist-upgrade the stable cloud image to before bootstrap, or empty.
  local upgrade_suite="${8:-}"

  local hashed_password="" lock_passwd passwd_line
  if [[ -n "$user_password" ]]; then
    hashed_password="$(openssl passwd -6 "$user_password")"
    lock_passwd=false
    passwd_line="    passwd: $hashed_password"
  else
    lock_passwd=true
    passwd_line=""
  fi

  local seed_dir
  seed_dir="$(dirname "$template_path")"
  local theme_work
  theme_work="$(mktemp -d "$(dirname "$output_path")/theme.XXXXXX")"
  stage_theme_files "$seed_dir" "$theme_work/share" || { rm -rf "$theme_work"; return 1; }
  python3 - "$theme_work/share" > "$theme_work/files" <<'PY'
import base64
import json
from pathlib import Path
import sys

root = Path(sys.argv[1])
for path in sorted(root.rglob("*")):
    if path.is_file():
        entry = {
            "path": "/usr/share/" + path.relative_to(root).as_posix(),
            "permissions": "0644",
            "encoding": "b64",
            "content": base64.b64encode(path.read_bytes()).decode("ascii"),
        }
        print("  - " + json.dumps(entry))
PY

  # Inline seed/<file> at each @@SEED:<file>@@ line, re-indenting it for the YAML
  # block scalar. A missing file is an error, not an empty block.
  awk -v dir="$seed_dir" -v theme_files="$theme_work/files" '
    /^ *@@PLYMOUTH_FILES@@$/ {
      while ((getline line < theme_files) > 0) print line
      close(theme_files); next
    }
    match($0, /^ *@@SEED:[^@]+@@$/) {
      indent = $0; sub(/@@SEED:.*$/, "", indent)
      file = $0; sub(/^ *@@SEED:/, "", file); sub(/@@$/, "", file)
      path = dir "/" file; n = 0
      while ((getline line < path) > 0) { n++; print (line == "" ? "" : indent line) }
      if (n == 0) { print "ERROR: seed file missing or empty: " path > "/dev/stderr"; exit 1 }
      close(path); next
    }
    { print }
  ' "$template_path" |
    sed -e "s|@@USERNAME@@|$username|g" \
        -e "s|@SYSINIT_USERNAME@|$username|g" \
        -e "s|@@SSH_PUBKEY@@|$ssh_pubkey|g" \
        -e "s|@@LOCK_PASSWD@@|$lock_passwd|g" \
        -e "s|@@USER_PASSWORD_HASH_LINE@@|$passwd_line|g" \
        -e "s|@@DOTFILES_REPO@@|$dotfiles_repo|g" \
        -e "s|@@DESKTOP@@|$desktop|g" \
        -e "s|@@WORK@@|${WORK:-false}|g" \
        -e "s|@@PLYMOUTH_THEME@@|${PLYMOUTH_THEME:-none}|g" \
        -e "s|@@UPGRADE_SUITE@@|$upgrade_suite|g" \
        > "$output_path"
  rm -rf "$theme_work"
}

write_cloud_init_meta_data() {
  local output_path="$1"
  local hostname="$2"

  cat > "$output_path" <<EOF
instance-id: iid-$(date +%s)
local-hostname: $hostname
EOF
}

# Path of a PLYMOUTH_THEME menu image, <theme>-<suffix> in reach-splash-assets/<theme>/.
# The installer media (target "media") prefers <theme>-installer-<suffix>, so the ISO
# menus can say "Installer" while the installed system's boot art does not; themes
# without an installer variant use the same art for both.
# Usage: theme_art <seed dir> <suffix, e.g. grub-1920x1080.jpg> [media|system]
theme_art() {
  local dir
  dir="$(dirname "$1")/reach-splash-assets/$PLYMOUTH_THEME"
  if [[ "${3:-media}" == media && -f "$dir/$PLYMOUTH_THEME-installer-$2" ]]; then
    printf '%s\n' "$dir/$PLYMOUTH_THEME-installer-$2"
  else
    printf '%s\n' "$dir/$PLYMOUTH_THEME-$2"
  fi
}

# GRUB menu theme over the PLYMOUTH_THEME artwork, shared by the Debian and Ubuntu
# ISO menus and the installed system's boot menu. Writes nothing for none.
# JPEG: signed UEFI GRUB builds (Debian's at least) have jpeg built in but no png.
# The <theme>-grub art has the splash's static progress bar blended out
# (scripts/make-theme-art.sh); the menu sits in that band. Crop rather than stretch
# the 16:9 art on other aspect ratios.
# Usage: write_grub_theme <seed dir> <theme dir> [timeout text with %d] [media|system]
# media (default, the ISO menus) uses theme_art's installer variant; system (the
# installed boot menu) uses the boot art.
write_grub_theme() {
  local seed_dir="$1" theme_dir="$2"
  local timeout_text="${3:-Installing the highlighted entry in %d seconds}"
  local target="${4:-media}"
  [[ "${PLYMOUTH_THEME:-none}" != none ]] || return 0
  local menu_top
  case "$PLYMOUTH_THEME" in
    reach) menu_top=62% ;;
    personal) menu_top=71% ;;
  esac
  local assets
  assets="$(dirname "$seed_dir")/reach-splash-assets"
  mkdir -p "$theme_dir"
  cp "$(theme_art "$seed_dir" grub-1920x1080.jpg "$target")" "$theme_dir/splash.jpg"
  # Fonts must be loaded before the theme: update-grub's 00_header loads every
  # <theme dir>/*.pf2; the ISO menus load them in grub_cfg_header. Without them
  # GRUB falls back to its default font.
  cp "$assets"/fonts/dejavu-sans-*.pf2 "$theme_dir/"
  sed -e "s|@@TIMEOUT_TEXT@@|$timeout_text|" -e "s|@@MENU_TOP@@|$menu_top|" > "$theme_dir/theme.txt" <<'EOF'
desktop-image: "splash.jpg"
desktop-image-scale-method: "crop"
desktop-color: "#05061a"
title-text: ""
+ boot_menu {
  left = 20%
  top = @@MENU_TOP@@
  width = 60%
  height = 15%
  item_font = "DejaVu Sans Regular 22"
  selected_item_font = "DejaVu Sans Regular 22"
  item_color = "#c9d0e4"
  selected_item_color = "#ff5c8a"
  item_height = 28
  item_spacing = 4
}
+ label {
  id = "__timeout__"
  left = 6%
  top = 4%
  width = 88%
  align = "center"
  font = "DejaVu Sans Regular 18"
  color = "#c9d0e4"
  text = "@@TIMEOUT_TEXT@@"
}
EOF
}

# Stage the selected theme's installed-system files under <share_dir>, mirroring
# /usr/share: plymouth/themes/<theme>/ and grub/themes/<theme>/. bootstrap.sh
# selects them on first boot. Only <share_dir> itself is created for none.
stage_theme_files() {
  local seed_dir="$1" share_dir="$2"
  mkdir -p "$share_dir"
  [[ "${PLYMOUTH_THEME:-none}" != none ]] || return 0
  stage_plymouth_assets "$seed_dir" "$share_dir/plymouth/themes" || return 1
  write_grub_theme "$seed_dir" "$share_dir/grub/themes/$PLYMOUTH_THEME" \
    "Booting the highlighted entry in %d seconds" system
}

# GRUB config header: graphical theme when a font loads, then default/timeout.
# Usage: grub_cfg_header <theme path on the ISO, e.g. /boot/grub/sysinit/theme.txt>
grub_cfg_header() {
  # Ubuntu ships the "unicode" font, Debian $prefix/font.pf2. Without either GRUB keeps its text menu.
  # Missing modules just fail their insmod (signed GRUB builds embed what they have).
  if [[ "${PLYMOUTH_THEME:-none}" != none ]]; then
    printf '%s\n' \
    'if loadfont unicode; then set sysinit_gfx=y; elif loadfont $prefix/font.pf2; then set sysinit_gfx=y; fi' \
    'if [ x$sysinit_gfx = xy ]; then' \
    '  set gfxmode=1920x1080,1280x720,auto' \
    '  insmod efi_gop' \
    '  insmod efi_uga' \
    '  insmod video_bochs' \
    '  insmod video_cirrus' \
    '  insmod all_video' \
    '  insmod gfxterm' \
    '  insmod jpeg' \
    '  terminal_output gfxterm' \
    "  loadfont ${1%/*}/dejavu-sans-18.pf2" \
    "  loadfont ${1%/*}/dejavu-sans-22.pf2" \
    "  set theme=$1" \
    'fi'
  fi
  printf '%s\n' 'set default=0'
  if [[ "${AUTO_INSTALL:-0}" == 1 ]]; then
    printf '%s\n' 'set timeout=5'
  else
    printf '%s\n' 'set timeout=-1'
  fi
}

# Stage the selected Plymouth theme as <output_dir>/<theme>/ (installed under
# /usr/share/plymouth/themes/). Nothing is staged for PLYMOUTH_THEME=none.
# The personal theme shares reach's progress-bar images.
stage_plymouth_assets() {
  local seed_dir="$1" output_dir="$2"
  local themes_dir
  themes_dir="$(dirname "$seed_dir")/reach-plymouth-theme"
  mkdir -p "$output_dir"
  case "${PLYMOUTH_THEME:-none}" in
    none) return 0 ;;
    reach)
      cp -R "$themes_dir/reach" "$output_dir/" || return 1
      ;;
    personal)
      cp -R "$themes_dir/personal" "$output_dir/" || return 1
      cp "$themes_dir"/reach/bar-{track,fill,glow}.png "$output_dir/personal/" || return 1
      ;;
    *) echo "ERROR: PLYMOUTH_THEME must be reach, personal or none" >&2; return 1 ;;
  esac
}

# Render the first-boot files the ISO install copies into the target in its
# late_command.
render_iso_seed_files() {
  local seed_dir="$1"
  local output_dir="$2"
  local dotfiles_repo="${3:-}"

  mkdir -p "$output_dir"
  cp "$seed_dir/bootstrap.sh" "$seed_dir/resolved-fallback-dns.conf" "$output_dir/"
  # @SYSINIT_USERNAME@ is filled in by the installer's late command with the user
  # actually created (which may differ from any build-time default).
  sed -e "s|@@DOTFILES_REPO@@|$dotfiles_repo|g" \
    -e "s|@@PLYMOUTH_THEME@@|${PLYMOUTH_THEME:-none}|g" \
    "$seed_dir/sysinit-bootstrap.service" > "$output_dir/sysinit-bootstrap.service"
  stage_theme_files "$seed_dir" "$output_dir/share"
}

resolve_debian_netinst_iso() {
  local isoarch="amd64"
  local base_url="https://cdimage.debian.org/debian-cd/current/$isoarch/iso-cd"
  local sha256_url="$base_url/SHA256SUMS"

  local checksum_content
  checksum_content="$(curl -fsSL --connect-timeout 5 --max-time 30 "$sha256_url" 2>/dev/null || true)"
  [[ -z "$checksum_content" ]] && { echo "ERROR: Failed to fetch SHA256SUMS from $sha256_url" >&2; return 1; }

  local iso_file expected_sha
  iso_file="$(awk '!/edu/ && !/mac/ && /netinst/ { print $2; exit }' <<<"$checksum_content")"
  [[ -z "$iso_file" ]] && { echo "ERROR: Could not determine ISO filename from $sha256_url" >&2; return 1; }

  expected_sha="$(awk -v name="$iso_file" '$2 == name { print $1; exit }' <<<"$checksum_content")"

  echo "$iso_file|$expected_sha"
}

resolve_sysinit_iso() {
  local project_dir="$1"
  local iso_info
  iso_info="$(resolve_debian_netinst_iso)" || return 1

  local iso_file="${iso_info%|*}"
  local sysinit_iso="${iso_file/-amd64-netinst/-sysinit}"
  echo "$project_dir/$sysinit_iso"
}

# ---------------------------------------------------------------------------
# Render the preseed template with shared substitutions, replacing the
# @@NETWORK_CONFIG@@ and @@PARTITIONING@@ placeholders with the contents of the
# given snippet files.
_render_preseed_variant() {
  local template="$1" net_snippet="$2" part_snippet="$3" output="$4"
  local disk="$5" user_snippet="$6" ssh_pub_key="$7"

  sed -e "s|@@DISK@@|$disk|g" \
      -e "s|@@SSH_PUB_KEY@@|$ssh_pub_key|g" \
      -e "s|@@DESKTOP@@|${DESKTOP:-hyprland}|g" \
      -e "s|@@WORK@@|${WORK:-false}|g" \
      -e "s|@@PLYMOUTH_THEME@@|${PLYMOUTH_THEME:-none}|g" \
      "$template" \
    | awk -v net="$net_snippet" -v part="$part_snippet" -v user="$user_snippet" '
        /@@NETWORK_CONFIG@@/ { while ((getline ln < net) > 0) print ln; close(net); next }
        /@@PARTITIONING@@/   { while ((getline ln < part) > 0) print ln; close(part); next }
        /@@USER_SECTION@@/   { while ((getline ln < user) > 0) print ln; close(user); next }
        { print }
      ' > "$output"
}

# Render every preseed variant from the shared template into work_dir, one file
# per network x partitioning combination: preseed-<net>-<part>.cfg
#
# Network:
#   wired  DHCP over ethernet, fully unattended
#   wifi   interactive: prompts for interface/SSID/passphrase, unless WIFI_SSID and
#          WIFI_PASSWORD are set, which stores them in plain text on the ISO
#
# Partitioning:
#   disk    LVM on the whole disk, erasing it (unattended)
#   disk-luks  the same, encrypted with LUKS_PASSWORD; only rendered when that is set
#   manual  the installer's partitioning screen (interactive)
#
# User:
#   USER_PASSWORD empty (default) -> d-i asks for full name, username and password
#   USER_PASSWORD set             -> USER_NAME and USER_PASSWORD are pre-answered
#
# d-i's netcfg only speaks WPA2-PSK — it cannot negotiate WPA3 or
# WPA3-transition (PMF) and fails with "the exchange of keys and association
# with the access point failed".
render_preseed_variants() {
  local template="$1" work_dir="$2"
  local disk="$3" user_name="$4" user_password="$5" ssh_pub_key="$6"

  # Wired — leave the choice to d-i's auto interface selection.
  local wired_net="$work_dir/net-wired.cfg"
  {
    printf 'd-i netcfg/choose_interface select auto\n'
    printf 'd-i netcfg/get_hostname string debian\n'
    printf 'd-i netcfg/get_domain string local\n'
    printf 'd-i netcfg/disable_dhcp boolean false\n'
  } > "$wired_net"

  # WiFi — un-preseeded interface/SSID/passphrase make d-i prompt for them
  # (boot priority=high surfaces only those). WIFI_SSID/WIFI_PASSWORD answer them.
  local wifi_net="$work_dir/net-wifi.cfg"
  {
    printf 'd-i netcfg/get_hostname string debian\n'
    printf 'd-i netcfg/get_domain string local\n'
    if [[ -n "${WIFI_SSID:-}" ]]; then
      printf 'd-i netcfg/choose_interface select auto\n'
      printf 'd-i netcfg/disable_dhcp boolean false\n'
      # netcfg first asks this scan-list question (no default); only "manual" makes it read wireless_essid.
      printf 'd-i netcfg/wireless_show_essids select manual\n'
      printf 'd-i netcfg/wireless_essid string %s\n' "$WIFI_SSID"
      printf 'd-i netcfg/wireless_essid_again string %s\n' "$WIFI_SSID"
      printf 'd-i netcfg/wireless_security_type select wpa\n'
      printf 'd-i netcfg/wireless_wpa string %s\n' "$WIFI_PASSWORD"
    fi
  } > "$wifi_net"

  local part_disk="$work_dir/part-disk.cfg"
  {
    printf 'd-i partman-auto/disk string %s\n' "$disk"
    printf 'd-i partman-auto/method string lvm\n'
    printf 'd-i partman-auto-lvm/guided_size string max\n'
    printf 'd-i partman-auto/choose_recipe select atomic\n'
    printf 'd-i partman-lvm/confirm boolean true\n'
    printf 'd-i partman-lvm/confirm_nooverwrite boolean true\n'
    printf 'd-i partman-lvm/device_remove_lvm boolean true\n'
    printf 'd-i partman-md/device_remove_md boolean true\n'
    printf 'd-i partman-partitioning/confirm_write_new_label boolean true\n'
    printf 'd-i partman/confirm boolean true\n'
    printf 'd-i partman/confirm_nooverwrite boolean true\n'
    printf 'd-i partman/choose_partition select finish\n'
    printf 'd-i grub-installer/only_debian boolean true\n'
    printf 'd-i grub-installer/bootdev string %s\n' "$disk"
  } > "$part_disk"

  local parts=(disk manual)
  if [[ -n "${LUKS_PASSWORD:-}" ]]; then
    parts+=(disk-luks)
    {
      sed 's|^\(d-i partman-auto/method string\) lvm$|\1 crypto|' "$part_disk"
      printf 'd-i partman-crypto/passphrase password %s\n' "$LUKS_PASSWORD"
      printf 'd-i partman-crypto/passphrase-again password %s\n' "$LUKS_PASSWORD"
      printf 'd-i partman-crypto/weak_passphrase boolean true\n'
      printf 'd-i partman-crypto/confirm boolean true\n'
      printf 'd-i partman-crypto/confirm_nooverwrite boolean true\n'
      # Overwriting the whole disk with random data first can take hours.
      printf 'd-i partman-auto-crypto/erase_disks boolean false\n'
    } > "$work_dir/part-disk-luks.cfg"
  fi

  local part_manual="$work_dir/part-manual.cfg"
  {
    printf 'd-i grub-installer/only_debian boolean false\n'
    printf 'd-i grub-installer/with_other_os boolean true\n'
  } > "$part_manual"

  # Leaving the user questions un-preseeded makes d-i ask for full name, username
  # and password at install time; no credentials are stored on the ISO.
  local user_snippet="$work_dir/user.cfg"
  if [[ -n "$user_password" ]]; then
    {
      printf 'd-i passwd/user-fullname string %s\n' "$user_name"
      printf 'd-i passwd/username string %s\n' "$user_name"
      printf 'd-i passwd/user-password password %s\n' "$user_password"
      printf 'd-i passwd/user-password-again password %s\n' "$user_password"
    } > "$user_snippet"
  else
    : > "$user_snippet"
  fi

  local net part
  for net in wired wifi; do
    for part in "${parts[@]}"; do
      _render_preseed_variant "$template" "$work_dir/net-$net.cfg" "$work_dir/part-$part.cfg" \
        "$work_dir/preseed-$net-$part.cfg" "$disk" "$user_snippet" "$ssh_pub_key"
    done
  done
}
