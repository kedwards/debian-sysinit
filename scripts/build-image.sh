#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
SEED_TEMPLATE="$PROJECT_DIR/seed/user-data"

# shellcheck source=scripts/lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
configure_install_inputs

USER_NAME="${USER_NAME:-devops}"
# Optional: when unset the cloud user is SSH-key only (no password hash in the seed).
USER_PASSWORD="${USER_PASSWORD:-}"
# debian (trixie generic cloud image) or ubuntu (UBUNTU_RELEASE server cloud image)
DISTRO="${DISTRO:-debian}"
UBUNTU_RELEASE="${UBUNTU_RELEASE:-26.04}"

OUTPUT_IMAGE="${OUTPUT_IMAGE:-$PROJECT_DIR/sysinit-$DISTRO-cloud.qcow2}"
OUTPUT_SEED="${OUTPUT_SEED:-$PROJECT_DIR/sysinit-$DISTRO-cloud-seed.iso}"

UPGRADE_SUITE=""
case "$DISTRO" in
  debian)
    BASE_URL="https://cloud.debian.org/images/cloud/trixie/latest"
    SUMS_FILE="SHA512SUMS"
    SUM_CMD=sha512sum
    IMAGE_NAME="debian-13-generic-amd64.qcow2"
    # Match the hardware install, independent of desktop selection.
    UPGRADE_SUITE=forky
    ;;
  ubuntu)
    BASE_URL="https://cloud-images.ubuntu.com/releases/$UBUNTU_RELEASE/release"
    SUMS_FILE="SHA256SUMS"
    SUM_CMD=sha256sum
    IMAGE_NAME="ubuntu-$UBUNTU_RELEASE-server-cloudimg-amd64.img"
    ;;
  *) echo "ERROR: DISTRO must be debian or ubuntu, got '$DISTRO'" >&2; exit 1 ;;
esac
case "$DESKTOP" in
  hyprland | i3 | none) ;;
  *) echo "ERROR: DESKTOP must be hyprland, i3 or none, got '$DESKTOP'" >&2; exit 1 ;;
esac
IMAGE_CACHED="$PROJECT_DIR/$IMAGE_NAME"

WORK_DIR="$(mktemp -d /tmp/sysinit-image-build.XXXXXX)"
trap 'rm -rf "$WORK_DIR"' EXIT

preflight_checks() {
  local cmd
  for cmd in cloud-localds qemu-img curl "$SUM_CMD" openssl; do
    command -v "$cmd" &>/dev/null || { echo "ERROR: $cmd not found"; exit 1; }
  done
  [[ -f "$SEED_TEMPLATE" ]] || { echo "ERROR: Seed template not found at $SEED_TEMPLATE"; exit 1; }
}

download_and_verify_image() {
  echo "[1/4] Resolving $IMAGE_NAME checksum..."
  local checksum_content expected_sha actual_sha
  checksum_content="$(curl -fsSL --connect-timeout 5 --max-time 30 "$BASE_URL/$SUMS_FILE")"
  # Debian lists "<sum>  <name>", Ubuntu "<sum> *<name>".
  expected_sha="$(awk -v name="$IMAGE_NAME" '{ f = $2; sub(/^\*/, "", f) } f == name { print $1; exit }' <<<"$checksum_content")"
  [[ -n "$expected_sha" ]] || { echo "ERROR: Could not resolve checksum for $IMAGE_NAME"; exit 1; }

  echo "[2/4] Downloading and verifying $IMAGE_NAME..."
  # The "latest"/"release" images are replaced in place, so a cached copy that no
  # longer matches is stale: download it again once before failing.
  local attempt
  for attempt in 1 2; do
    if [[ -f "$IMAGE_CACHED" ]]; then
      actual_sha="$("$SUM_CMD" "$IMAGE_CACHED" | awk '{print $1}')"
      if [[ "$actual_sha" == "$expected_sha" ]]; then
        echo "      Checksum OK"
        return
      fi
      echo "      Cached image does not match the published checksum"
      [[ $attempt -eq 2 ]] && { echo "ERROR: checksum mismatch after download"; exit 1; }
      rm -f "$IMAGE_CACHED"
    fi
    curl -fL --progress-bar -o "$IMAGE_CACHED" "$BASE_URL/$IMAGE_NAME"
  done
}

create_seed_iso() {
  echo "[3/4] Generating seed ISO (user=$USER_NAME, desktop=$DESKTOP${UPGRADE_SUITE:+, upgrade to $UPGRADE_SUITE})..."
  local user_data="$WORK_DIR/user-data"
  local meta_data="$WORK_DIR/meta-data"
  local ssh_pubkey

  mkdir -p "$(dirname "$OUTPUT_SEED")"

  ssh_pubkey="$(resolve_ssh_pubkey)"
  [[ -n "$ssh_pubkey" ]] || { echo "ERROR: No SSH public key found in ~/.ssh or an SSH agent; set SSH_KEY to a public key or its path"; exit 1; }

  render_cloud_init_user_data "$SEED_TEMPLATE" "$user_data" "$USER_NAME" "$USER_PASSWORD" "$ssh_pubkey" \
    "${DOTFILES_REPO:-}" "$DESKTOP" "$UPGRADE_SUITE"
  write_cloud_init_meta_data "$meta_data" "$DISTRO-sysinit"

  cloud-localds "$WORK_DIR/seed.iso" "$user_data" "$meta_data"
  cp "$WORK_DIR/seed.iso" "$OUTPUT_SEED"
}

create_overlay_image() {
  echo "[4/4] Creating QCOW2 overlay (40G)..."
  mkdir -p "$(dirname "$OUTPUT_IMAGE")"
  rm -f "$OUTPUT_IMAGE"

  local output_dir backing_file
  output_dir="$(dirname "$OUTPUT_IMAGE")"
  backing_file="$(python3 -c 'import os,sys; print(os.path.relpath(sys.argv[1], sys.argv[2]))' "$IMAGE_CACHED" "$output_dir")"

  # A desktop, Docker and the mise tools don't fit the image's default size.
  qemu-img create -f qcow2 -F qcow2 -b "$backing_file" "$OUTPUT_IMAGE" 40G
}

preflight_checks
download_and_verify_image
create_seed_iso
create_overlay_image

echo ""
echo "Cloud image: $OUTPUT_IMAGE"
echo "Seed ISO:    $OUTPUT_SEED"
echo "Base:        $IMAGE_CACHED"
