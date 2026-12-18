#!/usr/bin/env bash
set -euo pipefail

if ! command -v apt-get >/dev/null 2>&1; then
  echo "ERROR: apt-get is required to install dependencies on this system" >&2
  exit 1
fi

APT_PACKAGES=(
  bash
  cloud-image-utils
  coreutils
  cpio
  curl
  gzip
  openssh-client
  ovmf
  python3
  qemu-system-x86
  qemu-utils
  # newgrp, to pick up the docker group without logging out; it moved here from `login`
  # in Debian forky and Ubuntu 26.04 (the package exists on older releases too).
  util-linux-extra
  xorriso
)

if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
  APT_CMD=(apt-get)
elif command -v sudo >/dev/null 2>&1; then
  APT_CMD=(sudo apt-get)
else
  echo "ERROR: run as root or install sudo to install dependencies" >&2
  exit 1
fi

if [[ ${EUID:-$(id -u)} -eq 0 ]]; then
  SUDO=()
else
  SUDO=(sudo)
fi

"${APT_CMD[@]}" update
"${APT_CMD[@]}" install -y "${APT_PACKAGES[@]}" ca-certificates

# Docker Engine with buildx and compose: the Taskfile builds and runs everything in containers.
if ! command -v docker >/dev/null 2>&1 || ! docker compose version >/dev/null 2>&1 || ! docker buildx version >/dev/null 2>&1; then
  # shellcheck source=/dev/null
  . /etc/os-release
  case "$ID" in
    ubuntu) fallback_suite="noble" ;; # shortcut: latest LTS Docker publishes; bump on next LTS
    debian) fallback_suite="trixie" ;; # shortcut: current stable; bump on next Debian release
    *)
      echo "ERROR: Docker install supports Debian and Ubuntu only (found $ID)" >&2
      exit 1
      ;;
  esac
  docker_suite="${UBUNTU_CODENAME:-$VERSION_CODENAME}"
  # Docker publishes repos only for releases it supports; new and testing releases use the fallback.
  if ! curl -fsI "https://download.docker.com/linux/${ID}/dists/${docker_suite}/Release" >/dev/null; then
    echo "Docker has no ${ID} ${docker_suite} repo; using ${fallback_suite}"
    docker_suite="$fallback_suite"
  fi
  "${SUDO[@]}" install -m 0755 -d /etc/apt/keyrings
  curl -fsSL "https://download.docker.com/linux/${ID}/gpg" | "${SUDO[@]}" tee /etc/apt/keyrings/docker.asc >/dev/null
  "${SUDO[@]}" chmod a+r /etc/apt/keyrings/docker.asc
  "${SUDO[@]}" tee /etc/apt/sources.list.d/docker.sources >/dev/null <<EOF
Types: deb
URIs: https://download.docker.com/linux/${ID}
Suites: ${docker_suite}
Components: stable
Signed-By: /etc/apt/keyrings/docker.asc
EOF
  "${APT_CMD[@]}" update
  "${APT_CMD[@]}" install -y containerd.io docker-ce docker-ce-cli docker-buildx-plugin docker-compose-plugin
  "${SUDO[@]}" systemctl enable --now docker
fi

# Run docker without sudo; takes effect at the next login (or `newgrp docker`).
target_user="${SUDO_USER:-$(id -un)}"
if [[ "$target_user" != root ]] && ! grep -qw docker <<<"$(id -nG "$target_user")"; then
  "${SUDO[@]}" groupadd -f docker
  "${SUDO[@]}" usermod -aG docker "$target_user"
  echo "Added $target_user to the docker group; log out and back in (or run 'newgrp docker') to use it."
fi
