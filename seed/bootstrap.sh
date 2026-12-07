#!/usr/bin/env bash
# Debian workstation bootstrap. Run as the target user (needs sudo), e.g.:
#   curl -fsSL https://raw.githubusercontent.com/kedwards/debian-sysinit/main/seed/bootstrap.sh | bash
# Also embedded into seed/user-data at build time (see render_cloud_init_user_data).
# Headless base only; mise tools and the optional i3 desktop / GUI apps are installed afterwards by chezmoi.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive

USER_NAME="${USER_NAME:-$(id -un)}"
if [[ "$USER_NAME" == "root" ]]; then
  echo "Run as a regular user with sudo, or set USER_NAME" >&2
  exit 1
fi
USER_HOME="$(getent passwd "$USER_NAME" | cut -d: -f6)"
BOOTSTRAP_ROOT="/opt/sysinit"
BOOTSTRAP_SENTINEL="${BOOTSTRAP_ROOT}/.bootstrapped"

log() {
  printf '[sysinit-bootstrap] %s\n' "$*"
  if [[ -n "${SPLASH:-}" ]]; then sudo plymouth display-message --text="$*" || true; fi
}

sudo mkdir -p "$BOOTSTRAP_ROOT"
sudo chown "$USER_NAME:$USER_NAME" "$BOOTSTRAP_ROOT"

log "Installing base packages"
# First boot races apt-daily (and the dotfiles' own apt calls race each other):
# make every apt run on this machine wait for the dpkg lock instead of failing.
printf 'DPkg::Lock::Timeout "900";\n' | sudo tee /etc/apt/apt.conf.d/90sysinit-lock-wait >/dev/null
# Finish a dpkg run cut short by a reboot, or every apt call below fails.
if [[ -n "$(sudo dpkg --audit)" ]]; then
  sudo dpkg --configure -a
fi
sudo apt-get update

# The sysinit look, when the image shipped its theme (installer ISO late_command, live build):
# boot splash, and the same art as the default desktop and lock-screen wallpaper.
SYSINIT_THEME=/usr/share/plymouth/themes/sysinit
if [[ -f "$SYSINIT_THEME/splash.png" ]]; then
  sudo apt-get install -y plymouth plymouth-themes
  sudo cp /usr/share/plymouth/themes/spinner/throbber-*.png "$SYSINIT_THEME/"
  sudo plymouth-set-default-theme sysinit
  # Paths the dotfiles' `wallpaper` script manages; real files (adduser skips skel symlinks).
  mkdir -p "$USER_HOME/.local/state"
  for f in wallpaper lock-wallpaper; do
    [[ -e "$USER_HOME/.local/state/$f" ]] || cp "$SYSINIT_THEME/splash.png" "$USER_HOME/.local/state/$f"
  done
fi

# SYSINIT_CHROOT=1: baking into a live image chroot (scripts/build-live.sh), so no splash, daemons or reboot.
if [[ -n "${DOTFILES_REPO:-}" && -z "${SYSINIT_CHROOT:-}" ]]; then
  # Fully automated install: cover the console with a splash until the reboot into
  # the desktop. Started here rather than at boot because boot has finished by now
  # (this unit runs after multi-user.target).
  sudo apt-get install -y plymouth plymouth-themes
  [[ -f "$SYSINIT_THEME/splash.png" ]] || sudo plymouth-set-default-theme bgrt
  # Without "splash" on the kernel command line plymouthd falls back to text mode,
  # which just prints the messages; the installed system boots with only "quiet".
  sudo plymouthd --mode=boot --kernel-command-line="quiet splash"
  sudo plymouth show-splash
  SPLASH=1
  # On failure drop the splash, so the console shows the error and the login prompt.
  trap 'if [[ $? -ne 0 ]]; then sudo plymouth quit || true; fi' EXIT
fi

sudo apt-get install -y \
  ca-certificates \
  curl \
  gcc \
  git \
  gnupg \
  make \
  unzip

log "Installing AWS Session Manager plugin"
if ! command -v session-manager-plugin >/dev/null 2>&1 && ! command -v sessionmanagerplugin >/dev/null 2>&1; then
  tmp_deb="$(mktemp /tmp/session-manager-plugin.XXXXXX.deb)"
  curl -fsSL -o "$tmp_deb" https://s3.amazonaws.com/session-manager-downloads/plugin/latest/ubuntu_64bit/session-manager-plugin.deb
  sudo dpkg -i "$tmp_deb"
  rm -f "$tmp_deb"
fi

if command -v session-manager-plugin >/dev/null 2>&1 && ! command -v sessionmanagerplugin >/dev/null 2>&1; then
  sudo ln -sf "$(command -v session-manager-plugin)" /usr/local/bin/sessionmanagerplugin
fi

log "Installing Docker"
if [[ ! -f /etc/apt/sources.list.d/docker.sources ]]; then
  . /etc/os-release
  docker_suite="${UBUNTU_CODENAME:-$VERSION_CODENAME}"
  # Docker publishes no repo for Debian testing (forky); its stable-release packages run there.
  if ! curl -fsI "https://download.docker.com/linux/${ID}/dists/${docker_suite}/Release" >/dev/null; then
    log "Docker has no ${docker_suite} repo; using trixie"
    docker_suite="trixie" # shortcut: hardcoded stable; bump when Debian releases forky or Docker adds it
  fi
  sudo install -m 0755 -d /etc/apt/keyrings
  curl -fsSL "https://download.docker.com/linux/${ID}/gpg" | sudo tee /etc/apt/keyrings/docker.asc >/dev/null
  sudo chmod a+r /etc/apt/keyrings/docker.asc
  sudo tee /etc/apt/sources.list.d/docker.sources >/dev/null <<EOF
Types: deb
URIs: https://download.docker.com/linux/${ID}
Suites: ${docker_suite}
Components: stable
Signed-By: /etc/apt/keyrings/docker.asc
EOF
fi

sudo apt-get update
sudo apt-get install -y \
  bash-completion \
  containerd.io \
  docker-buildx-plugin \
  docker-ce \
  docker-ce-cli \
  docker-compose-plugin
sudo groupadd -f docker
sudo usermod -aG docker "$USER_NAME"
sudo systemctl enable docker
[[ -n "${SYSINIT_CHROOT:-}" ]] || sudo systemctl start docker

log "Installing mise"
if [[ ! -x "$USER_HOME/.local/bin/mise" ]]; then
  tmp_dir="$(mktemp -d /tmp/mise-install.XXXXXX)"
  mkdir -p "$USER_HOME/.local/bin"
  gpg --batch --keyserver hkps://keyserver.ubuntu.com --recv-keys 0x7413A06D
  curl -fsSL https://mise.jdx.dev/install.sh.sig | gpg --decrypt >"$tmp_dir/mise-install.sh"
  chmod +x "$tmp_dir/mise-install.sh"
  MISE_INSTALL_PATH="$USER_HOME/.local/bin/mise" sh "$tmp_dir/mise-install.sh"
  rm -rf "$tmp_dir"
fi

log "Installing uv"
env PATH="$USER_HOME/.local/bin:$PATH" "$USER_HOME/.local/bin/mise" use --global --yes uv

# Native binary on the system PATH (Debian only packages chezmoi from forky on).
log "Installing chezmoi"
if ! command -v chezmoi >/dev/null 2>&1; then
  curl -fsSL https://get.chezmoi.io | sudo sh -s -- -b /usr/local/bin
fi

if [[ -n "${DOTFILES_REPO:-}" ]]; then
  log "Applying dotfiles from ${DOTFILES_REPO}"
  # Unattended: the desktop answer is pre-seeded in chezmoi.toml; any other prompt takes its default.
  env PATH="$USER_HOME/.local/bin:$USER_HOME/.local/share/mise/shims:$PATH" \
    chezmoi init --apply --force --no-tty --promptDefaults "$DOTFILES_REPO"
fi

if [[ -f "$SYSINIT_THEME/splash.png" ]]; then
  log "Enabling the boot splash"
  # Theme into the initramfs so the splash shows from early boot.
  sudo update-initramfs -u
  # Installed systems boot with just "quiet"; the live image sets its own kernel command line.
  if [[ -z "${SYSINIT_CHROOT:-}" && -f /etc/default/grub ]] && ! grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=.*splash' /etc/default/grub; then
    sudo sed -i -E 's/^(GRUB_CMDLINE_LINUX_DEFAULT="[^"]*)"/\1 splash"/' /etc/default/grub
    sudo update-grub
  fi
fi

log "Completing bootstrap"
touch "$BOOTSTRAP_SENTINEL"
sudo rm -f /etc/issue.d/sysinit.issue

if [[ -n "${DOTFILES_REPO:-}" && -z "${SYSINIT_CHROOT:-}" ]]; then
  # Boot into the configured desktop (login manager, docker group) instead of the tty left from first boot.
  log "Rebooting into the configured system"
  sudo systemctl reboot --no-block
fi
