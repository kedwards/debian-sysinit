#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
source "$SCRIPT_DIR/lib/common.sh"
configure_install_inputs

# ---------------------------------------------------------------------------
# Configuration — all overridable via environment
# ---------------------------------------------------------------------------
PROJECT_DIR="$(dirname "$SCRIPT_DIR")"

ISO="${TEST_ISO:-}"
SSH_HOST="${SSH_HOST:-127.0.0.1}"
SSH_PORT="${SSH_PORT:-2222}"
SSH_USER="${SSH_USER:-devops}"
KEEP_TEST_DISK="${KEEP_TEST_DISK:-0}"
QEMU_DISPLAY="${QEMU_DISPLAY:-gtk}"
# What the default menu entry should install: forky or Ubuntu, with the selected desktop.
EXPECT_SUITE="${EXPECT_SUITE:-forky}"
EXPECT_DESKTOP="${EXPECT_DESKTOP:-$DESKTOP}"
FULL_PROVISION="${FULL_PROVISION:-0}"
case "$FULL_PROVISION" in
  0|1) ;;
  *) echo "ERROR: FULL_PROVISION must be 0 or 1" >&2; exit 1 ;;
esac

INSTALL_TIMEOUT="${INSTALL_TIMEOUT:-300}"
BOOT_TIMEOUT="${BOOT_TIMEOUT:-60}"
BOOTSTRAP_TIMEOUT="${BOOTSTRAP_TIMEOUT:-3600}"

# Determine ISO name dynamically if not provided
if [[ -z "$ISO" ]]; then
  ISO="$(resolve_sysinit_iso "$PROJECT_DIR")" || { echo "ERROR: Failed to determine sysinit ISO name"; exit 1; }
fi

# If TEST_DISK is not set, create a temp disk and remove it on exit
REMOVE_TEST_DISK_ON_EXIT=0
if [[ -z "${TEST_DISK:-}" ]]; then
  TEST_DISK="$(mktemp -u /tmp/sysinit-test-XXXXXX.qcow2)"
  REMOVE_TEST_DISK_ON_EXIT=1
else
  # TEST_DISK was provided, ensure it uses the correct ISO name
  REMOVE_TEST_DISK_ON_EXIT=0
fi

# Serial log captures installer + first-boot console output for debugging
mkdir -p "$PROJECT_DIR/build/test-logs"
SERIAL_LOG="$(mktemp "$PROJECT_DIR/build/test-logs/${DISTRO}-iso-XXXXXX.log")"
INSTALLER_LOG="${SERIAL_LOG%.log}-installer.log"
FIRMWARE_DIR="$TEST_DISK.uefi"
BOOT_ID=""

# Test counters — initialised early so set -u never fires on them
PASS=0
FAIL=0

# QEMU process tracking
QEMU_PID=""

# SSH auth — populated by setup_ssh_test_auth (from common.sh)
SSH_KEY=""
SSH_AUTH_SOCK_OVERRIDE=""

# ---------------------------------------------------------------------------
cleanup() {
  local status=$?
  if [[ $status -ne 0 ]]; then
    ssh_cmd "sudo journalctl -u sysinit-bootstrap --no-pager -n 200" > "${SERIAL_LOG%.log}-journal.log" || true
    printf '\nFailure logs: %s\n' "$SERIAL_LOG"
  fi
  if [[ -n "$QEMU_PID" ]] && kill -0 "$QEMU_PID" 2>/dev/null; then
    kill "$QEMU_PID" 2>/dev/null || true
    wait "$QEMU_PID" 2>/dev/null || true
  fi
  if [[ "$REMOVE_TEST_DISK_ON_EXIT" == "1" && "$KEEP_TEST_DISK" != "1" ]]; then
    rm -f "$TEST_DISK"
    rm -rf "$FIRMWARE_DIR"
  fi
  if [[ $status -eq 0 ]]; then rm -f "$SERIAL_LOG" "$INSTALLER_LOG"; fi
  return "$status"
}
trap cleanup EXIT

# ---------------------------------------------------------------------------
preflight_checks() {
  local required_cmds=(qemu-system-x86_64 qemu-img ssh)
  for cmd in "${required_cmds[@]}"; do
    command -v "$cmd" &>/dev/null || { echo "ERROR: $cmd not found"; exit 1; }
  done

  [[ -n "$ISO" && -f "$ISO" ]] || {
    echo "ERROR: ISO not found — set TEST_ISO or run scripts/build.sh first"
    exit 1
  }
}

check_installer_failure() {
  if [[ -f "$INSTALLER_LOG" ]] && grep -q '^SYSINIT_INSTALL_FAILED$' "$INSTALLER_LOG"; then
    printf '\nERROR: Installer failed. Diagnostics: %s\n' "$INSTALLER_LOG" >&2
    cat "$INSTALLER_LOG"
    return 1
  fi
}

wait_for_desktop() {
  echo "Waiting for provisioning reboot and desktop readiness ..."
  local elapsed=0 current_boot
  while :; do
    if [[ -z "$BOOT_ID" ]]; then
      BOOT_ID="$(ssh_cmd cat /opt/sysinit/.bootstrapped || true)"
    fi
    current_boot="$(ssh_cmd cat /proc/sys/kernel/random/boot_id || true)"
    if [[ -n "$BOOT_ID" && -n "$current_boot" && "$current_boot" != "$BOOT_ID" ]] &&
      ssh_cmd "test -f /opt/sysinit/.bootstrapped"; then
      if [[ "$DESKTOP" == none ]] || ssh_cmd "systemctl is-active display-manager"; then
        return 0
      fi
    fi
    if [[ $elapsed -ge $BOOTSTRAP_TIMEOUT ]]; then
      echo "ERROR: Timed out waiting for the provisioned system after reboot" >&2
      return 1
    fi
    sleep 5
    elapsed=$((elapsed + 5))
  done
}

# ---------------------------------------------------------------------------
# Run a command over SSH to the booted VM.
# ---------------------------------------------------------------------------
ssh_cmd() {
  local ssh_args=(
    -F /dev/null
    -o StrictHostKeyChecking=no
    -o UserKnownHostsFile=/dev/null
    -o ConnectTimeout=5
    -o BatchMode=yes
    -p "$SSH_PORT"
  )
  [[ -n "$SSH_KEY" ]] && ssh_args+=(-i "$SSH_KEY")

  # shellcheck disable=SC2029
  if [[ -n "$SSH_AUTH_SOCK_OVERRIDE" ]]; then
    SSH_AUTH_SOCK="$SSH_AUTH_SOCK_OVERRIDE" ssh "${ssh_args[@]}" "${SSH_USER}@${SSH_HOST}" "$@" 2>/dev/null
  else
    ssh "${ssh_args[@]}" "${SSH_USER}@${SSH_HOST}" "$@" 2>/dev/null
  fi
}

# ---------------------------------------------------------------------------
# assert <description> <ssh command...>
#   Runs the command over SSH and records pass/fail.
#
# assert_output <description> <expected_output> <ssh command...>
#   Runs the command over SSH and checks stdout matches expected_output exactly.
# ---------------------------------------------------------------------------
assert() {
  local desc="$1"; shift
  if ssh_cmd "$@"; then
    echo "  PASS: $desc"
    PASS=$((PASS + 1))
  else
    echo "  FAIL: $desc"
    FAIL=$((FAIL + 1))
  fi
}

assert_output() {
  local desc="$1"
  local expected="$2"
  shift 2
  local actual
  actual="$(ssh_cmd "$@" || true)"
  if [[ "$actual" == "$expected" ]]; then
    echo "  PASS: $desc"
    PASS=$((PASS + 1))
  else
    echo "  FAIL: $desc (expected: '$expected', got: '$actual')"
    FAIL=$((FAIL + 1))
  fi
}

# ---------------------------------------------------------------------------
# Boot QEMU and wait for the installer to complete (QEMU exits on its own
# because the install image is launched with -no-reboot).
# ---------------------------------------------------------------------------
run_installer() {
  echo "Creating test disk: $TEST_DISK"
  mkdir -p "$(dirname "$TEST_DISK")"
  rm -f "$TEST_DISK"
  rm -f "$FIRMWARE_DIR/vars.fd"
  set_firmware_args "$FIRMWARE_DIR"
  qemu-img create -f qcow2 "$TEST_DISK" 40G

  echo "Starting installer (up to ${INSTALL_TIMEOUT}s) ..."
  qemu-system-x86_64 \
    "${KVM_ARGS[@]}" \
    "${FIRMWARE_ARGS[@]}" \
    -m 4096 \
    -smp 2 \
    -drive "file=$ISO,media=cdrom,readonly=on" \
    -chardev "file,id=installer-log,path=$INSTALLER_LOG" \
    -device virtio-serial-pci \
    -device virtserialport,chardev=installer-log,name=sysinit.installer-log \
    -drive "file=$TEST_DISK,format=qcow2,if=virtio" \
    -netdev "user,id=net0,hostfwd=tcp:${SSH_HOST}:${SSH_PORT}-:22" \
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
    check_installer_failure
    sleep 10
    elapsed=$((elapsed + 10))
    printf "\r  ...%ss elapsed" "$elapsed"
    if [[ $elapsed -ge $INSTALL_TIMEOUT ]]; then
      echo ""
      echo "ERROR: Timed out after ${INSTALL_TIMEOUT}s waiting for installer"
      echo "Serial log tail:"
      tail -30 "$SERIAL_LOG" 2>/dev/null || true
      exit 1
    fi
  done

  wait "$QEMU_PID" || true
  check_installer_failure
  QEMU_PID=""
  echo ""
  echo "  Installer finished after ${elapsed}s"
}

# ---------------------------------------------------------------------------
# Boot the installed disk and wait for SSH to become available.
# ---------------------------------------------------------------------------
boot_installed_disk() {
  echo "Booting installed disk ..."
  qemu-system-x86_64 \
    "${KVM_ARGS[@]}" \
    "${FIRMWARE_ARGS[@]}" \
    -m 4096 \
    -smp 2 \
    -drive "file=$TEST_DISK,format=qcow2,if=virtio" \
    -netdev "user,id=net0,hostfwd=tcp:${SSH_HOST}:${SSH_PORT}-:22" \
    -device e1000,netdev=net0 \
    -device virtio-rng-pci \
    -device virtio-vga \
    -serial "file:$SERIAL_LOG" \
    -display "$QEMU_DISPLAY" \
    &
  QEMU_PID=$!

  echo "Waiting for SSH on port $SSH_PORT (up to ${BOOT_TIMEOUT}s) ..."
  local elapsed=0
  while ! ssh_cmd true; do
    if ! kill -0 "$QEMU_PID" 2>/dev/null; then
      echo ""
      echo "ERROR: QEMU exited unexpectedly during first boot"
      echo "Serial log tail:"
      tail -30 "$SERIAL_LOG" 2>/dev/null || true
      exit 1
    fi
    sleep 5
    elapsed=$((elapsed + 5))
    printf "\r  ...%ss elapsed" "$elapsed"
    if [[ $elapsed -ge $BOOT_TIMEOUT ]]; then
      echo ""
      echo "ERROR: Timed out after ${BOOT_TIMEOUT}s waiting for SSH"
      echo "Serial log tail:"
      tail -30 "$SERIAL_LOG" 2>/dev/null || true
      exit 1
    fi
  done
  echo ""
  echo "  SSH available after ${elapsed}s"
}

# ---------------------------------------------------------------------------
wait_for_bootstrap() {
  echo "Waiting for sysinit bootstrap service (up to ${BOOTSTRAP_TIMEOUT}s) ..."
  local elapsed=0
  while ! ssh_cmd "test -f /opt/sysinit/.bootstrapped"; do
    if ssh_cmd "systemctl is-failed sysinit-bootstrap.service" 2>/dev/null; then
      echo ""
      echo "ERROR: sysinit-bootstrap.service failed:"
      ssh_cmd "journalctl -u sysinit-bootstrap --no-pager -n 50" || true
      exit 1
    fi
    sleep 15
    elapsed=$((elapsed + 15))
    printf "\r  ...%ss elapsed" "$elapsed"
    if [[ $elapsed -ge $BOOTSTRAP_TIMEOUT ]]; then
      echo ""
      echo "ERROR: Timed out after ${BOOTSTRAP_TIMEOUT}s waiting for bootstrap"
      ssh_cmd "journalctl -u sysinit-bootstrap --no-pager -n 50" || true
      exit 1
    fi
  done
  echo ""
  echo "  Bootstrap complete after ${elapsed}s"
}

# ---------------------------------------------------------------------------
run_assertions() {
  echo "Running assertions ..."
  # Debian installs without cloud-init; Ubuntu keeps it but the installer turns off its network handling.
  assert       "cloud-init absent or off the network" "! dpkg -s cloud-init >/dev/null 2>&1 || test -e /etc/cloud/cloud.cfg.d/subiquity-disable-cloudinit-networking.cfg"
  assert       "NetworkManager active"               "systemctl is-active NetworkManager"
  assert       "systemd-networkd not running"         "! systemctl is-active systemd-networkd.service systemd-networkd.socket"
  assert       "interfaces has only loopback"        "! grep -qE '^(auto|allow-hotplug|iface) +[^l]' /etc/network/interfaces"
  assert       "installed suite is ${EXPECT_SUITE}"      "grep -qw ${EXPECT_SUITE} /etc/os-release"
  assert       "chezmoi desktop is ${EXPECT_DESKTOP}"    "grep -q 'desktop = \"${EXPECT_DESKTOP}\"' ~/.config/chezmoi/chezmoi.toml"
  assert       "chezmoi work is ${WORK}"              "grep -q 'work = ${WORK}' ~/.config/chezmoi/chezmoi.toml"
  if [[ "${FIRMWARE:-uefi}" == uefi ]]; then
    assert     "installed system boots with UEFI"     "test -d /sys/firmware/efi"
  fi
  if [[ "$FULL_PROVISION" == 1 ]]; then
    assert     "dotfiles source was initialized"      "test -d ~/.local/share/chezmoi/.git"
    if [[ "$DESKTOP" != none ]]; then
      assert   "display manager active after reboot" "systemctl is-active display-manager"
    fi
  fi
  assert       "bootstrap sentinel exists"           "test -f /opt/sysinit/.bootstrapped"
  assert       "bootstrap script installed"          "test -x /usr/local/lib/sysinit/bootstrap.sh"
  if [[ "$PLYMOUTH_THEME" != none ]]; then
    assert     "Plymouth theme is $PLYMOUTH_THEME"   "if test -x /usr/sbin/plymouth-set-default-theme; then test \"\$(/usr/sbin/plymouth-set-default-theme)\" = $PLYMOUTH_THEME; else test \"\$(readlink -f /usr/share/plymouth/themes/default.plymouth)\" = /usr/share/plymouth/themes/$PLYMOUTH_THEME/$PLYMOUTH_THEME.plymouth; fi"
    assert     "boot splash on next boot cmdline"   "grep -q '^GRUB_CMDLINE_LINUX_DEFAULT=.*splash' /etc/default/grub && sudo grep -qw splash /boot/grub/grub.cfg"
    assert     "splash ignores serial consoles"     "sudo grep -q 'plymouth.ignore-serial-consoles' /boot/grub/grub.cfg"
    assert     "GRUB menu uses the theme"           "sudo grep -q 'set theme=.*/grub/themes/$PLYMOUTH_THEME/theme.txt' /boot/grub/grub.cfg"
    assert     "quiet themed boot cmdline"          "sudo grep -E 'linux.*quiet.*loglevel=3' /boot/grub/grub.cfg >/dev/null && grep -q GRUB_GFXPAYLOAD_LINUX=keep /etc/default/grub.d/99-sysinit-theme.cfg"
    assert     "first-boot splash hold released"    "test ! -e /etc/systemd/system/plymouth-quit-wait.service.d/sysinit-first-boot.conf && ! pgrep -x plymouthd"
  else
    assert     "no custom Plymouth theme staged"    "test ! -e /usr/share/plymouth/themes/reach/reach.plymouth && test ! -e /usr/share/plymouth/themes/personal/personal.plymouth"
  fi
  assert       "mise installed"                      "test -x \$HOME/.local/bin/mise"
  assert       "chezmoi installed"                   "test -x /usr/local/bin/chezmoi"
  assert       "systemd-resolved active"             "systemctl is-active systemd-resolved"
  assert       "AWS SSM installed"                   "command -v session-manager-plugin >/dev/null 2>&1 || command -v sessionmanagerplugin >/dev/null 2>&1"
  assert       "docker installed"                    "command -v docker >/dev/null 2>&1"
  assert       "docker service active"               "systemctl is-active docker"
  assert       "$SSH_USER is in docker group"        "id -nG | grep -qw docker"
  assert       "$SSH_USER has NOPASSWD sudo"         "sudo -n true"
  assert       "authorized_keys present"             "test -s \$HOME/.ssh/authorized_keys"
  assert_output "home directory owner"               "$SSH_USER" "stat -c %U \$HOME"
  if [[ "$FULL_PROVISION" == 0 ]]; then
    assert     "bootstrap service active/exited"     "systemctl is-active sysinit-bootstrap.service"
  fi
  assert       "bootstrap service not failed"        "! systemctl is-failed sysinit-bootstrap.service"
  assert       "/opt/sysinit owned by $SSH_USER"     "[ \"\$(stat -c %U /opt/sysinit)\" = $SSH_USER ]"

  echo ""
  echo "Results: ${PASS} passed, ${FAIL} failed"
  if [[ $FAIL -eq 0 ]]; then
    echo "ALL TESTS PASSED"
  else
    echo "SOME TESTS FAILED"
    echo "Serial log: $SERIAL_LOG"
    exit 1
  fi
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
preflight_checks
setup_ssh_test_auth
set_kvm_args
run_installer
boot_installed_disk
wait_for_bootstrap
if [[ "$FULL_PROVISION" == 1 ]]; then
  wait_for_desktop
fi
run_assertions
