#!/usr/bin/env bash
# Debian workstation bootstrap. Run as the target user (needs sudo), e.g.:
#   curl -fsSL https://raw.githubusercontent.com/kedwards/debian-sysinit/main/seed/bootstrap.sh | bash
# Copied into the installed system by the ISO and run on first boot.
# Headless base only; mise tools and the optional i3 desktop / GUI apps are installed afterwards by chezmoi.
set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
PLYMOUTH_THEME="${PLYMOUTH_THEME:-none}"
case "$PLYMOUTH_THEME" in
  reach|personal|none) ;;
  *) printf 'PLYMOUTH_THEME must be reach, personal or none\n' >&2; exit 1 ;;
esac

docker_repository_suite() {
  case "$1:$2" in
    # ponytail: testing uses current stable packages; revisit when Docker supports forky.
    debian:forky) printf '%s\n' trixie ;;
    debian:*|ubuntu:*) printf '%s\n' "$2" ;;
    *) printf 'Unsupported Docker distribution: %s\n' "$1" >&2; return 1 ;;
  esac
}

BOOT_THEME_STAMP=/var/lib/sysinit/boot-theme
# Quiet, splash-covered boot. A serial console (cloud images: console=ttyS0)
# forces Plymouth's text details view unless ignored.
BOOT_KERNEL_ARGS=(quiet loglevel=3 splash plymouth.ignore-serial-consoles)

# Plymouth packages and the selected theme as default (cheap: no initramfs rebuild).
install_plymouth_theme() {
  [[ "$PLYMOUTH_THEME" != none ]] || return 0
  local theme_dir="/usr/share/plymouth/themes/$PLYMOUTH_THEME"
  [[ -f "$theme_dir/$PLYMOUTH_THEME.plymouth" && -f "$theme_dir/$PLYMOUTH_THEME.script" ]] ||
    { printf 'Missing Plymouth assets for %s in %s\n' "$PLYMOUTH_THEME" "$theme_dir" >&2; return 1; }
  sudo apt-get install -y plymouth plymouth-themes
  set_plymouth_theme "$PLYMOUTH_THEME"
}

# The themed boot from GRUB onwards: kernel arguments, GRUB menu, theme in the
# initramfs, and the first-boot hold. The ISO installs run this in the target
# (bootstrap.sh --boot-theme) so the very first boot is already covered; the
# stamp then skips the rebuilds when the bootstrap runs it again.
configure_boot_theme() {
  [[ "$PLYMOUTH_THEME" != none ]] || return 0
  if [[ ! -e "$BOOTSTRAP_SENTINEL" ]]; then hold_splash_until_bootstrapped; fi
  [[ "$(cat "$BOOT_THEME_STAMP" 2>/dev/null)" != "$PLYMOUTH_THEME" ]] || return 0
  if [[ -f /etc/default/grub ]]; then
    local arg
    for arg in "${BOOT_KERNEL_ARGS[@]}"; do
      if ! grep -Eq "^GRUB_CMDLINE_LINUX_DEFAULT=\"([^\"]* )?${arg//./\\.}( [^\"]*)?\"" /etc/default/grub; then
        sudo sed -i -E "s/^(GRUB_CMDLINE_LINUX_DEFAULT=\"[^\"]*)\"/\1 $arg\"/" /etc/default/grub
      fi
    done
    configure_grub_theme
  fi
  # Theme into the initramfs so the splash shows from early boot.
  sudo update-initramfs -u
  if [[ -f /etc/default/grub ]]; then sudo update-grub; fi
  sudo mkdir -p "${BOOT_THEME_STAMP%/*}"
  printf '%s\n' "$PLYMOUTH_THEME" | sudo tee "$BOOT_THEME_STAMP" >/dev/null
}

# Keep the boot splash up through first-boot provisioning: Plymouth's quit units
# are skipped until the bootstrap sentinel exists. bootstrap.sh quits the splash
# itself when it finishes without a reboot or fails, and removes the hold.
# Ordering the bootstrap unit before plymouth-quit instead would deadlock boot
# (the unit runs after multi-user.target, which waits for plymouth-quit-wait).
hold_splash_until_bootstrapped() {
  local unit
  for unit in plymouth-quit plymouth-quit-wait; do
    sudo mkdir -p "/etc/systemd/system/$unit.service.d"
    printf '[Unit]\nConditionPathExists=%s\n' "$BOOTSTRAP_SENTINEL" |
      sudo tee "/etc/systemd/system/$unit.service.d/sysinit-first-boot.conf" >/dev/null
  done
}

release_first_boot_hold() {
  sudo rm -f /etc/systemd/system/plymouth-quit.service.d/sysinit-first-boot.conf \
    /etc/systemd/system/plymouth-quit-wait.service.d/sysinit-first-boot.conf
  sudo systemctl daemon-reload || true
}

# Themed, visible GRUB menu: a drop-in sorting after the distro's own
# /etc/default/grub.d files (cloud images set GRUB_TIMEOUT=0 there). Keeps a
# serial terminal next to gfxterm; GRUB_TERMINAL would override both lists.
# Prints nothing and returns 0 when the theme shipped no GRUB files.
configure_grub_theme() {
  local theme_file="/usr/share/grub/themes/$PLYMOUTH_THEME/theme.txt"
  [[ -f /etc/default/grub && -f "$theme_file" ]] || return 0
  sudo mkdir -p /etc/default/grub.d
  sudo tee /etc/default/grub.d/99-sysinit-theme.cfg >/dev/null <<EOF
# Written by sysinit bootstrap.sh (PLYMOUTH_THEME=$PLYMOUTH_THEME). Run update-grub after changes.
GRUB_THEME=$theme_file
GRUB_TIMEOUT=5
GRUB_TIMEOUT_STYLE=menu
# The theme art is 1920x1080; "auto" alone often picks 640x480 under BIOS.
GRUB_GFXMODE="\${GRUB_GFXMODE:-1920x1080,1280x720,auto}"
# Keep the art behind GRUB's "Loading Linux ..." lines, and hand the kernel
# GRUB's graphics mode instead of switching back to text before Plymouth starts.
GRUB_BACKGROUND=${theme_file%/*}/splash.jpg
GRUB_GFXPAYLOAD_LINUX=keep
if [ -n "\${GRUB_TERMINAL:-}" ]; then
  GRUB_TERMINAL_INPUT="\${GRUB_TERMINAL_INPUT:-\$GRUB_TERMINAL}"
  GRUB_TERMINAL_OUTPUT="\$GRUB_TERMINAL"
  GRUB_TERMINAL=
fi
sysinit_output=gfxterm
for sysinit_terminal in \${GRUB_TERMINAL_OUTPUT:-}; do
  case "\$sysinit_terminal" in console|gfxterm) ;; *) sysinit_output="\$sysinit_output \$sysinit_terminal" ;; esac
done
GRUB_TERMINAL_OUTPUT="\$sysinit_output"
unset sysinit_output sysinit_terminal
EOF
}

set_plymouth_theme() {
  if command -v plymouth-set-default-theme >/dev/null 2>&1; then
    sudo plymouth-set-default-theme "$1"
  else
    local theme="/usr/share/plymouth/themes/$1/$1.plymouth"
    sudo update-alternatives --install /usr/share/plymouth/themes/default.plymouth default.plymouth "$theme" 100
    sudo update-alternatives --set default.plymouth "$theme"
  fi
}

BOOTSTRAP_ROOT="/opt/sysinit"
BOOTSTRAP_SENTINEL="${BOOTSTRAP_ROOT}/.bootstrapped"

# Installer late command, as root in the target: theme the boot before first boot.
if [[ "${1:-}" == --boot-theme ]]; then
  if (( EUID == 0 )); then sudo() { "$@"; }; fi
  install_plymouth_theme
  configure_boot_theme
  exit 0
fi

USER_NAME="${USER_NAME:-$(id -un)}"
if [[ "$USER_NAME" == "root" ]]; then
  echo "Run as a regular user with sudo, or set USER_NAME" >&2
  exit 1
fi
USER_HOME="$(getent passwd "$USER_NAME" | cut -d: -f6)"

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

install_plymouth_theme

if [[ "$PLYMOUTH_THEME" != none ]]; then
  # Cover the console with the splash until provisioning is done. ISO installs
  # are themed at install time and still show the boot splash (held by
  # configure_boot_theme); otherwise (cloud images) start it now, as early as
  # Plymouth is installed. Without "splash" on its command line plymouthd falls
  # back to text mode, which just prints the messages.
  if ! sudo plymouth --ping 2>/dev/null; then
    sudo plymouthd --mode=boot --kernel-command-line="${BOOT_KERNEL_ARGS[*]}"
  fi
  sudo plymouth show-splash
  SPLASH=1
  # On failure drop the splash, so the console shows the error and the login prompt.
  trap 'if [[ $? -ne 0 ]]; then sudo plymouth quit || true; fi' EXIT
fi
log "Configuring the boot splash and menu"
configure_boot_theme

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
  docker_suite="$(docker_repository_suite "$ID" "${UBUNTU_CODENAME:-$VERSION_CODENAME}")"
  if ! curl -fsI "https://download.docker.com/linux/${ID}/dists/${docker_suite}/Release" >/dev/null; then
    log "Cannot reach Docker's ${ID}/${docker_suite} repository; check network and release support"
    exit 1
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
sudo systemctl start docker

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

log "Completing bootstrap"
cat /proc/sys/kernel/random/boot_id > "$BOOTSTRAP_SENTINEL"
sudo rm -f /etc/issue.d/sysinit.issue
if [[ "$PLYMOUTH_THEME" != none ]]; then release_first_boot_hold; fi
if [[ -n "${SPLASH:-}" && -z "${DOTFILES_REPO:-}" ]]; then
  # No reboot follows: uncover the console and its login prompt.
  sudo plymouth quit || true
fi

if [[ -n "${DOTFILES_REPO:-}" ]]; then
  # Boot into the configured desktop (login manager, docker group) instead of the tty left from first boot.
  log "Rebooting into the configured system"
  sudo systemctl reboot --no-block
fi
