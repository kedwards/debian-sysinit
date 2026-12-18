#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"
# shellcheck source=scripts/lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"

ISO="${TEST_ISO:-}"
SSH_PORT="${SSH_PORT:-2222}"
SSH_USER="${SSH_USER:-devops}"
QEMU_DISPLAY="${QEMU_DISPLAY:-gtk}"
TEST_DISK="${TEST_DISK:-}"
INSTALL_TIMEOUT="${INSTALL_TIMEOUT:-300}"
SERIAL_LOG="$(mktemp /tmp/sysinit-serial-XXXXXX.log)"
QEMU_PID=""
BOOT_ONLY="${BOOT_ONLY:-0}"

cleanup() {
  if [[ -n "$QEMU_PID" ]] && kill -0 "$QEMU_PID" 2>/dev/null; then
    echo ""
    echo "Stopping VM..."
    kill "$QEMU_PID" 2>/dev/null || true
    wait "$QEMU_PID" 2>/dev/null || true
  fi
  rm -f "$SERIAL_LOG"
}
trap cleanup EXIT

preflight_checks() {
  for cmd in qemu-system-x86_64 qemu-img; do
    command -v "$cmd" &>/dev/null || { echo "ERROR: $cmd not found"; exit 1; }
  done

  if [[ "$BOOT_ONLY" == 1 ]]; then
    [[ -n "$TEST_DISK" && -f "$TEST_DISK" ]] ||
      { echo "ERROR: TEST_DISK must identify an installed VM disk" >&2; exit 1; }
    return
  fi
  if [[ -z "$ISO" ]]; then
    ISO="$(resolve_sysinit_iso "$PROJECT_DIR")" || { echo "ERROR: Failed to determine sysinit ISO name"; exit 1; }
  fi

  [[ -n "$ISO" && -f "$ISO" ]] || { echo "ERROR: ISO not found — set TEST_ISO or use 'task iso:run'"; exit 1; }

  if [[ -z "$TEST_DISK" ]]; then
    TEST_DISK="${ISO/.iso/.qcow2}"
  fi

  [[ -n "$TEST_DISK" ]] || { echo "ERROR: TEST_DISK not set"; exit 1; }
}

run_installer() {
  echo "Creating disk: $TEST_DISK"
  mkdir -p "$(dirname "$TEST_DISK")"
  rm -f "$TEST_DISK"
  rm -f "$TEST_DISK.uefi/vars.fd"
  set_firmware_args "$TEST_DISK.uefi"
  qemu-img create -f qcow2 "$TEST_DISK" 40G

  echo "Starting installer (up to ${INSTALL_TIMEOUT}s) ..."
  qemu-system-x86_64 \
    "${KVM_ARGS[@]}" \
    "${FIRMWARE_ARGS[@]}" \
    -m 4096 \
    -smp 2 \
    -drive "file=$ISO,media=cdrom,readonly=on" \
    -drive "file=$TEST_DISK,format=qcow2,if=virtio" \
    -netdev "user,id=net0,hostfwd=tcp::${SSH_PORT}-:22" \
    -device e1000,netdev=net0 \
    -device virtio-rng-pci \
    -device virtio-vga \
    -serial "file:$SERIAL_LOG" \
    -boot once=d \
    -no-reboot \
    -display "$QEMU_DISPLAY" \
    &
  QEMU_PID=$!

  local elapsed=0
  while kill -0 "$QEMU_PID" 2>/dev/null; do
    sleep 10
    elapsed=$((elapsed + 10))
    printf "\r  ...%ss elapsed" "$elapsed"
    if [[ $elapsed -ge $INSTALL_TIMEOUT ]]; then
      echo ""
      echo "ERROR: Timed out after ${INSTALL_TIMEOUT}s waiting for installer"
      tail -30 "$SERIAL_LOG" 2>/dev/null || true
      exit 1
    fi
  done

  wait "$QEMU_PID" || true
  QEMU_PID=""
  echo ""
  echo "  Installer finished after ${elapsed}s"
}

boot_for_login() {
  echo ""
  echo "Booting installed disk..."
  qemu-system-x86_64 \
    "${KVM_ARGS[@]}" \
    "${FIRMWARE_ARGS[@]}" \
    -m 4096 \
    -smp 2 \
    -drive "file=$TEST_DISK,format=qcow2,if=virtio" \
    -netdev "user,id=net0,hostfwd=tcp::${SSH_PORT}-:22" \
    -device e1000,netdev=net0 \
    -device virtio-rng-pci \
    -serial "file:$SERIAL_LOG" \
    -display "$QEMU_DISPLAY" \
    &
  QEMU_PID=$!

  echo ""
  echo "  Disk:  $TEST_DISK"
  echo "  SSH:   ssh -p ${SSH_PORT} ${SSH_USER}@localhost"
  echo ""
  echo "  Close the VM window or Ctrl-C to stop."
  echo ""

  wait "$QEMU_PID" || true
  QEMU_PID=""
}

preflight_checks
set_kvm_args
if [[ "$BOOT_ONLY" != 1 ]]; then run_installer; fi
set_firmware_args "$TEST_DISK.uefi"
boot_for_login
