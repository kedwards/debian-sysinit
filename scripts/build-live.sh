#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"

USER_NAME="${USER_NAME:-devops}"
DOTFILES_REPO="${DOTFILES_REPO:-kedwards}"
LIVE_WORK_DIR="${REPO_ROOT}/build/live"
OUTPUT_ISO="${OUTPUT_ISO:-${REPO_ROOT}/debian-forky-hyprland-live.iso}"
SSH_PUBKEY="$(resolve_ssh_pubkey)"

if ! command -v lb >/dev/null 2>&1; then
  echo "Error: live-build (lb) is required. Install with: sudo apt-get install -y live-build" >&2
  exit 1
fi

mkdir -p "${LIVE_WORK_DIR}"
cd "${LIVE_WORK_DIR}"

# Clean prior chroot, binary and stage stamps (keeps the bootstrap cache); --chroot
# alone leaves binary_* stamps, so lb skips the binary stage and writes no new ISO.
lb clean || true

lb config \
  --distribution forky \
  --architecture amd64 \
  --archive-areas "main contrib non-free non-free-firmware" \
  --bootappend-live "boot=live components username=${USER_NAME} overlay-size=80%"

# 1. Minimal live & bootstrap dependencies
mkdir -p config/package-lists
cat <<'EOF' > config/package-lists/sysinit-live.list.chroot
live-boot
live-config
live-config-systemd
openssh-server
qemu-guest-agent
sudo
systemd-resolved
ca-certificates
curl
git
gnupg
EOF

# 2. Stage seed files and skeleton configs
mkdir -p config/includes.chroot/usr/local/lib/sysinit
mkdir -p config/includes.chroot/etc/systemd/resolved.conf.d
mkdir -p config/includes.chroot/etc/skel/.config/chezmoi
mkdir -p config/includes.chroot/etc/skel/.ssh

cp "${REPO_ROOT}/seed/bootstrap.sh" config/includes.chroot/usr/local/lib/sysinit/bootstrap.sh
cp "${REPO_ROOT}/seed/resolved-fallback-dns.conf" config/includes.chroot/etc/systemd/resolved.conf.d/99-qemu-dns.conf
chmod 0755 config/includes.chroot/usr/local/lib/sysinit/bootstrap.sh

# Pre-seed chezmoi for Hyprland
cat <<'EOF' > config/includes.chroot/etc/skel/.config/chezmoi/chezmoi.toml
[data]
    desktop = "hyprland"
EOF

# Inject SSH public key if discovered or provided
if [[ -n "${SSH_PUBKEY:-}" ]]; then
  printf '%s\n' "${SSH_PUBKEY}" > config/includes.chroot/etc/skel/.ssh/authorized_keys
  chmod 0700 config/includes.chroot/etc/skel/.ssh
  chmod 0600 config/includes.chroot/etc/skel/.ssh/authorized_keys
fi

# 3. Create chroot build hook to bake bootstrap.sh & dotfiles into /etc/skel
mkdir -p config/hooks/normal
cat <<EOF > config/hooks/normal/0200-sysinit-bootstrap.hook.chroot
#!/usr/bin/env bash
set -euo pipefail

TARGET_USER="${USER_NAME}"
export DOTFILES_REPO="${DOTFILES_REPO}"
EOF

cat <<'EOF' >> config/hooks/normal/0200-sysinit-bootstrap.hook.chroot

useradd -m -s /bin/bash -G sudo "$TARGET_USER"
echo "$TARGET_USER ALL=(ALL) NOPASSWD:ALL" > /etc/sudoers.d/90-live-nopasswd
cp -a /etc/skel/. "/home/$TARGET_USER/"
chown -R "$TARGET_USER:$TARGET_USER" "/home/$TARGET_USER"

# Before running bootstrap.sh, tell mise to install tools into /opt/mise (read-only SquashFS)
export MISE_DATA_DIR="/opt/mise"
mkdir -p "$MISE_DATA_DIR"
chown -R "$TARGET_USER:$TARGET_USER" "$MISE_DATA_DIR"

# su - resets the environment, so MISE_DATA_DIR must be passed explicitly.
su - "$TARGET_USER" -c "SYSINIT_CHROOT=1 MISE_DATA_DIR='$MISE_DATA_DIR' DOTFILES_REPO='$DOTFILES_REPO' /usr/local/lib/sysinit/bootstrap.sh"

# Persist MISE_DATA_DIR globally so the live user uses /opt/mise without copying gigabytes into RAM
echo 'MISE_DATA_DIR="/opt/mise"' >> /etc/environment

# Stage the generated lightweight dotfiles into /etc/skel for live-config
cp -a "/home/$TARGET_USER/." /etc/skel/

# Kill any lingering user processes (e.g. gpg-agent from mise install) before userdel
pkill -u "$TARGET_USER" || true
sleep 1
pkill -9 -u "$TARGET_USER" || true

userdel -r "$TARGET_USER"

# Add live user to docker group on boot
mkdir -p /etc/live/config.conf.d
cat <<'LIVECONF' > /etc/live/config.conf.d/10-sysinit-groups.conf
LIVE_USER_DEFAULT_GROUPS="audio cdrom dip floppy video plugdev netdev powerdev scanner bluetooth docker"
LIVECONF

# Enable services for live boot
systemctl enable docker
systemctl enable systemd-resolved
systemctl enable ssh
# live-build restores /etc/resolv.conf.orig over /etc/resolv.conf when the chroot stage ends.
ln -sf /run/systemd/resolve/stub-resolv.conf /etc/resolv.conf.orig
EOF

chmod 0755 config/hooks/normal/0200-sysinit-bootstrap.hook.chroot

# 4. Build the ISO
lb build
mv -f "${LIVE_WORK_DIR}/live-image-amd64.hybrid.iso" "${OUTPUT_ISO}"
# Hand the ISO back to the host user when built in the (root) container.
if [[ -n "${HOST_UID:-}" ]]; then
  chown "${HOST_UID}:${HOST_GID:-${HOST_UID}}" "${OUTPUT_ISO}"
fi
echo "[build-live] Built ${OUTPUT_ISO}"
