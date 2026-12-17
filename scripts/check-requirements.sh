#!/usr/bin/env bash
set -euo pipefail

MISSING=0

check_cmd() {
  local cmd="$1"
  if command -v "$cmd" >/dev/null 2>&1; then
    printf 'OK: %s\n' "$cmd"
  else
    printf 'MISSING: %s\n' "$cmd" >&2
    MISSING=1
  fi
}

REQUIRED_CMDS=(
  bash
  cloud-localds
  curl
  ssh
  qemu-system-x86_64
  qemu-img
  sha256sum
  sha512sum
  python3
  xorriso
  cpio
  gzip
  dd
)

for cmd in "${REQUIRED_CMDS[@]}"; do
  check_cmd "$cmd"
done

# The Taskfile builds and runs everything through Docker with buildx and compose.
check_cmd docker
if command -v docker >/dev/null 2>&1; then
  for plugin in buildx compose; do
    if docker "$plugin" version >/dev/null 2>&1; then
      printf 'OK: docker %s\n' "$plugin"
    else
      printf 'MISSING: docker %s\n' "$plugin" >&2
      MISSING=1
    fi
  done
  if ! docker info >/dev/null 2>&1; then
    printf 'WARN: docker daemon not reachable (not running, or %s not in the docker group)\n' "$(id -un)" >&2
  fi
fi

if [[ "$MISSING" -ne 0 ]]; then
  echo "One or more required tools are missing." >&2
  exit 1
fi

echo "All required tools are installed."
