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

# noeject: live-tools otherwise waits for ENTER at shutdown, a prompt hidden behind the splash.
lb config \
  --distribution forky \
  --architecture amd64 \
  --archive-areas "main contrib non-free non-free-firmware" \
  --bootappend-live "boot=live components username=${USER_NAME} overlay-size=80% quiet splash noeject"

# Boot the default menu entry after 1s; live-build's menus otherwise wait for a keypress.
# Files under config/bootloaders are layered over live-build's own templates.
LB_BOOTLOADERS_DIR=/usr/share/live/build/bootloaders
mkdir -p config/bootloaders/isolinux config/bootloaders/grub-pc
sed 's/^timeout 0$/timeout 10/' "${LB_BOOTLOADERS_DIR}/isolinux/isolinux.cfg" > config/bootloaders/isolinux/isolinux.cfg
{ cat "${LB_BOOTLOADERS_DIR}/grub-pc/config.cfg"; echo 'set timeout=1'; } > config/bootloaders/grub-pc/config.cfg
# Show only the splash image before autoboot: ISOLINUX hides its menu until a key is
# pressed; the GRUB theme draws no menu, title or help text (keys still work).
printf 'menu hidden\nmenu autoboot\n' >> config/bootloaders/isolinux/isolinux.cfg
mkdir -p config/bootloaders/grub-pc/live-theme
printf 'desktop-image: "../splash.png"\ndesktop-color: "#000000"\ntitle-text: ""\n' > config/bootloaders/grub-pc/live-theme/theme.txt
# Custom boot menu backgrounds; a splash.png here stops live-build rendering its default SVG.
# Source art: seed/bootloaders/splash-640x480.svg.
cp "${REPO_ROOT}/seed/bootloaders/splash-640x480.png" config/bootloaders/isolinux/splash.png
cp "${REPO_ROOT}/seed/bootloaders/splash-1920x1080.png" config/bootloaders/grub-pc/splash.png

# 1. Minimal live & bootstrap dependencies
mkdir -p config/package-lists
cat <<'EOF' > config/package-lists/sysinit-live.list.chroot
live-boot
live-config
live-config-systemd
openssh-server
plymouth
plymouth-themes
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

# Boot splash: custom theme, kept up until the greeter takes the screen.
mkdir -p config/includes.chroot/usr/share/plymouth/themes config/includes.chroot/etc/systemd/system/greetd.service.d
cp -r "${REPO_ROOT}/seed/plymouth/sysinit" config/includes.chroot/usr/share/plymouth/themes/
cp "${REPO_ROOT}/seed/bootloaders/splash-1920x1080.png" config/includes.chroot/usr/share/plymouth/themes/sysinit/splash.png
cat <<'EOF' > config/includes.chroot/etc/systemd/system/greetd.service.d/plymouth.conf
# Like gdm: start under the splash and quit it ourselves, so no text console shows
# between the splash and the greeter. The packaged unit's After=plymouth-quit-wait.service
# is dropped by the build hook (drop-ins cannot remove ordering).
[Unit]
After=plymouth-start.service
Conflicts=plymouth-quit.service
OnFailure=plymouth-quit.service

[Service]
ExecStartPre=-/usr/bin/plymouth deactivate
ExecStartPost=-/usr/bin/plymouth quit --retain-splash
EOF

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

# Default desktop and lock-screen wallpaper: the splash art at the paths the dotfiles read.
# Copies, not symlinks: adduser skips skel symlinks that point outside /etc/skel ("Unsafe symlink").
mkdir -p /etc/skel/.local/state
cp /usr/share/plymouth/themes/sysinit/splash.png /etc/skel/.local/state/wallpaper
cp /usr/share/plymouth/themes/sysinit/splash.png /etc/skel/.local/state/lock-wallpaper

# Spinner frames for the splash script; -R rebuilds the initramfs so the splash shows from early boot.
cp /usr/share/plymouth/themes/spinner/throbber-*.png /usr/share/plymouth/themes/sysinit/
plymouth-set-default-theme -R sysinit
# greetd quits the splash itself (greetd.service.d/plymouth.conf); waiting for plymouth-quit-wait would deadlock.
if [[ -f /usr/lib/systemd/system/greetd.service ]]; then
  sed 's/ *plymouth-quit-wait\.service//' /usr/lib/systemd/system/greetd.service > /etc/systemd/system/greetd.service
fi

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
