#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${REPO_ROOT}/scripts/lib/common.sh"
set_kvm_args
[[ ${#KVM_ARGS[@]} -gt 0 ]] && KVM_ARGS+=(-cpu host)

TEST_ISO="${TEST_ISO:-${REPO_ROOT}/debian-forky-hyprland-live.iso}"
USER_NAME="${USER_NAME:-devops}"
SSH_PORT="${SSH_PORT:-2222}"
QEMU_DISPLAY="${QEMU_DISPLAY:-none}"
KEEP_LIVE_VM="${KEEP_LIVE_VM:-0}"
BOOT_TIMEOUT="${BOOT_TIMEOUT:-180}"

if [[ ! -f "${TEST_ISO}" ]]; then
  echo "Error: Live ISO not found at ${TEST_ISO}. Run 'task live:build' first." >&2
  exit 1
fi

QEMU_PID=""
cleanup() {
  if [[ -n "${QEMU_PID}" ]] && kill -0 "${QEMU_PID}" 2>/dev/null; then
    echo "[test-live] Stopping QEMU (PID ${QEMU_PID})"
    kill "${QEMU_PID}" 2>/dev/null || true
    wait "${QEMU_PID}" 2>/dev/null || true
  fi
}
trap cleanup EXIT

# virtio-vga-gl needs a GL-capable display; egl-headless is the headless one.
DISPLAY_ARGS=(-display egl-headless)
if [[ "${QEMU_DISPLAY}" != "none" ]]; then
  DISPLAY_ARGS=(-display "${QEMU_DISPLAY},gl=on")
fi

# INSTALL_DISK=path: attach that qcow2 (created at 40G if missing) for "Install sysinit".
DISK_ARGS=()
if [[ -n "${INSTALL_DISK:-}" ]]; then
  [[ -f "${INSTALL_DISK}" ]] || qemu-img create -f qcow2 "${INSTALL_DISK}" 40G
  DISK_ARGS=(-drive "file=${INSTALL_DISK},if=virtio,format=qcow2")
fi

echo "[test-live] Booting ${TEST_ISO} (SSH port ${SSH_PORT}, display=${QEMU_DISPLAY})"
qemu-system-x86_64 \
  -m 8192 \
  -smp 2 \
  "${KVM_ARGS[@]}" \
  -vga none \
  -device virtio-vga-gl \
  "${DISPLAY_ARGS[@]}" \
  -netdev "user,id=net0,hostfwd=tcp::${SSH_PORT}-:22" \
  -device virtio-net-pci,netdev=net0 \
  "${DISK_ARGS[@]}" \
  -cdrom "${TEST_ISO}" &
QEMU_PID=$!

SSH_OPTS=(
  -o StrictHostKeyChecking=no
  -o UserKnownHostsFile=/dev/null
  -o ConnectTimeout=5
  -o LogLevel=ERROR
  -p "${SSH_PORT}"
)

echo "[test-live] Waiting for SSH on localhost:${SSH_PORT} (timeout ${BOOT_TIMEOUT}s)..."
deadline=$((SECONDS + BOOT_TIMEOUT))
until ssh "${SSH_OPTS[@]}" "${USER_NAME}@localhost" "true" 2>/dev/null; do
  if ! kill -0 "${QEMU_PID}" 2>/dev/null; then
    echo "Error: QEMU exited prematurely." >&2
    exit 1
  fi
  if (( SECONDS >= deadline )); then
    echo "Error: Timed out waiting for SSH on port ${SSH_PORT}." >&2
    exit 1
  fi
  sleep 2
done

echo "[test-live] SSH connected. Running live environment assertions..."
ssh "${SSH_OPTS[@]}" "${USER_NAME}@localhost" bash -s <<'EOF'
set -euo pipefail

assert_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "FAIL: missing command '$1'" >&2
    exit 1
  fi
  echo "OK: command '$1' found at $(command -v "$1")"
}

# 1. Verify bootstrap completion & tools
test -f /opt/sysinit/.bootstrapped || { echo "FAIL: /opt/sysinit/.bootstrapped missing" >&2; exit 1; }
echo "OK: /opt/sysinit/.bootstrapped exists"
export PATH="$HOME/.local/bin:/opt/mise/shims:$PATH"

assert_cmd docker
assert_cmd mise
assert_cmd uv
assert_cmd chezmoi
assert_cmd Hyprland

# 2. Verify user groups & passwordless sudo
sudo -n true || { echo "FAIL: passwordless sudo" >&2; exit 1; }
echo "OK: passwordless sudo works"
id -nG | grep -qw docker || { echo "FAIL: user not in docker group" >&2; exit 1; }
echo "OK: user is in docker group"

# Boot splash configured
grep -qw splash /proc/cmdline || { echo "FAIL: 'splash' missing from kernel command line" >&2; exit 1; }
[[ "$(/usr/sbin/plymouth-set-default-theme)" == sysinit ]] || { echo "FAIL: plymouth theme is not sysinit" >&2; exit 1; }
echo "OK: sysinit boot splash configured"
[[ -f ~/.local/state/wallpaper ]] || { echo "FAIL: default wallpaper missing" >&2; exit 1; }
echo "OK: default wallpaper set"

# 3. Verify systemd services (SSH is up before late units like docker finish starting)
timeout 120 systemctl is-system-running --wait >/dev/null || true
for svc in docker systemd-resolved ssh; do
  systemctl is-active --quiet "$svc" || { echo "FAIL: service $svc is not active" >&2; exit 1; }
  echo "OK: service $svc is active"
done

# 4. Verify Hyprland session auto-started on TTY1
for _ in $(seq 1 15); do
  if pgrep -x Hyprland >/dev/null 2>&1; then
    echo "OK: Hyprland compositor is running"
    exit 0
  fi
  sleep 1
done

echo "FAIL: Hyprland did not auto-start on TTY1" >&2
exit 1
EOF

if [[ "${KEEP_LIVE_VM}" == "1" ]]; then
  echo "[test-live] All assertions passed!"
  echo "[test-live] KEEP_LIVE_VM=1 set; leaving QEMU running (Ctrl+C to exit)..."
  wait "${QEMU_PID}"
  exit 0
fi

# Shutdown must not hang (e.g. on live-tools' "remove the medium and press ENTER").
echo "[test-live] Powering off..."
ssh "${SSH_OPTS[@]}" "${USER_NAME}@localhost" "sudo systemctl poweroff" || true
for _ in $(seq 1 60); do
  kill -0 "${QEMU_PID}" 2>/dev/null || break
  sleep 1
done
if kill -0 "${QEMU_PID}" 2>/dev/null; then
  echo "FAIL: VM did not power off within 60s" >&2
  exit 1
fi
echo "OK: VM powered off"
echo "[test-live] All assertions passed!"
