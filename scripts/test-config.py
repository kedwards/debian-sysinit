#!/usr/bin/env python3
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import unittest


ROOT = Path(__file__).resolve().parent.parent


def function(path, name):
    # Load just the real function, without starting downloads or an installation.
    match = re.search(
        rf"^{name}\(\) \{{\n.*?^\}}(?=\n\n|\n?\Z)",
        (ROOT / path).read_text(),
        re.MULTILINE | re.DOTALL,
    )
    return match.group() if match else f"{name}() {{ return 127; }}"


def bash(script, **env):
    return subprocess.run(
        ["bash", "-eu", "-o", "pipefail", "-c",
         f'source "{ROOT}/scripts/lib/common.sh"\n{script}'],
        env={**os.environ, "DISTRO": "debian", "DESKTOP": "", "WORK": "false",
             "UBUNTU_RELEASE": "26.04", "AUTO_INSTALL": "0",
             "WIFI_SSID": "", "WIFI_PSK": "", **env},
        text=True, capture_output=True,
    )


class InstallerConfigTests(unittest.TestCase):
    @unittest.skipUnless(shutil.which("task"), "requires the project's task runner")
    def test_vm_tasks_use_host_display_and_allow_timeout_overrides(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            shutil.copyfile(ROOT / "Taskfile.yml", directory / "Taskfile.yml")
            docker = directory / "docker"
            docker.write_text("#!/bin/sh\nexit 0\n")
            docker.chmod(0o755)
            recorder = directory / "record"
            recorder.write_text(
                f"#!{sys.executable}\nimport json, os, sys\n"
                "with open(os.environ['CAPTURE'], 'a') as stream:\n"
                " json.dump({'args': sys.argv[1:], 'env': {key: os.getenv(key) "
                "for key in ['QEMU_DISPLAY', 'INSTALL_TIMEOUT', 'TEST_ISO', 'TEST_DISK']}}, stream)\n"
                " stream.write('\\n')\n"
            )
            recorder.chmod(0o755)
            capture = directory / "calls.jsonl"
            env = {**os.environ, "PATH": f"{tmp}:{os.environ['PATH']}",
                   "CAPTURE": str(capture)}
            for key in ["QEMU_DISPLAY", "INSTALL_TIMEOUT"]:
                env.pop(key, None)
            for task, distro, overrides, display, timeout in [
                ("iso:test", "ubuntu", [], "gtk", "900"),
                ("iso:test", "debian", [], "gtk", "600"),
                ("cloud:test", "ubuntu", [], "gtk", None),
                ("iso:test", "ubuntu",
                 ["QEMU_DISPLAY=none", "INSTALL_TIMEOUT=1200"], "none", "1200"),
            ]:
                with self.subTest(task=task, distro=distro, overrides=overrides):
                    capture.unlink(missing_ok=True)
                    result = subprocess.run(
                        ["task", task, f"DISTRO={distro}", "KEEP_TEST_DISK=1",
                         f"CONTAINER_RUN={recorder}", *overrides],
                        cwd=tmp, env=env, text=True, capture_output=True,
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)
                    call = json.loads(capture.read_text().splitlines()[-1])
                    self.assertEqual(call["args"][:2], ["--host", "--agent"])
                    self.assertEqual(call["env"]["QEMU_DISPLAY"], display)
                    if timeout:
                        self.assertEqual(call["env"]["INSTALL_TIMEOUT"], timeout)
                        self.assertFalse(call["env"]["TEST_ISO"].startswith("/workspace/"))
                        self.assertFalse(call["env"]["TEST_DISK"].startswith("/workspace/"))

    def test_host_wrapper_runs_command_without_docker(self):
        with tempfile.TemporaryDirectory() as tmp:
            docker = Path(tmp) / "docker"
            docker.write_text("#!/bin/sh\nexit 99\n")
            docker.chmod(0o755)
            result = subprocess.run(
                ["bash", str(ROOT / "scripts/container-run.sh"),
                 "--host", "--agent", "bash", "-c", "printf host-command"],
                env={**os.environ, "PATH": f"{tmp}:{os.environ['PATH']}",
                     "SSH_KEY_OP_ITEM": ""},
                text=True, capture_output=True,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout, "host-command")

    def test_defaults_and_explicit_desktop(self):
        for distro, release, desktop, expected in [
            ("debian", "26.04", "", "hyprland"),
            ("debian", "26.04", "i3", "i3"),
            ("ubuntu", "26.04", "", "i3"),
            ("ubuntu", "26.10", "", "hyprland"),
            ("ubuntu", "26.10", "none", "none"),
        ]:
            with self.subTest(distro=distro, release=release, desktop=desktop):
                result = bash(
                    'configure_install_inputs; printf "%s" "$DESKTOP"',
                    DISTRO=distro, UBUNTU_RELEASE=release, DESKTOP=desktop,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout, expected)

    def test_invalid_inputs_are_rejected(self):
        for env in [
            {"DISTRO": "arch"}, {"WORK": "yes"}, {"DESKTOP": "typo"},
            {"UBUNTU_RELEASE": "26.04/../../"},
            {"DISTRO": "ubuntu", "DESKTOP": "hyprland"},
            {"AUTO_INSTALL": "yes"},
        ]:
            with self.subTest(env=env):
                result = bash("configure_install_inputs", **env)
                self.assertNotEqual(result.returncode, 0)

    def test_debian_seed_preserves_testing_for_i3_and_work_answer(self):
        with tempfile.TemporaryDirectory() as tmp:
            result = bash(
                f'render_preseed_variants "{ROOT}/preseed.cfg.tmpl" "{tmp}" '
                '/dev/vda tester unused "ssh-ed25519 AAAA test"',
                DESKTOP="i3", WORK="true",
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            seeds = sorted(Path(tmp).glob("preseed-*.cfg"))
            self.assertEqual(len(seeds), 4)
            content = (Path(tmp) / "preseed-wired-disk.cfg").read_text()
            self.assertIn("mirror/suite string forky", content)
            self.assertNotIn("debconf-set mirror/suite trixie", content)
            self.assertIn('desktop = "i3"', content)
            self.assertIn("work = true", content)
            self.assertNotIn("@@", "\n".join(
                line for line in content.splitlines()
                if not line.lstrip().startswith("#")
            ))

    def test_cloud_seed_contains_work_answer(self):
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "user-data"
            result = bash(
                f'render_cloud_init_user_data "{ROOT}/seed/user-data" "{output}" '
                'tester unused "ssh-ed25519 AAAA test" owner/dotfiles i3 forky',
                WORK="true",
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn("work = true", output.read_text())
            self.assertNotIn("@@", "\n".join(
                line for line in output.read_text().splitlines()
                if not line.lstrip().startswith("#")
            ))

    def test_ubuntu_seed_contains_selected_desktop_and_work(self):
        with tempfile.TemporaryDirectory() as tmp:
            result = bash(
                function("scripts/build-ubuntu.sh", "render_autoinstall_variants")
                + '\nrender_autoinstall_variants',
                TEMPLATE=str(ROOT / "seed/autoinstall.yaml.tmpl"),
                SEED_DIR=str(ROOT / "seed"), WORK_DIR=tmp,
                DISK="/dev/vda", USER_NAME="tester", USER_PASSWORD="unused",
                SSH_PUBKEY="ssh-ed25519 AAAA test", DESKTOP="i3", WORK="true",
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            seeds = list(Path(tmp).glob("sysinit/*/user-data"))
            self.assertEqual(len(seeds), 4)
            content = (Path(tmp) / "sysinit/wired-disk/user-data").read_text()
            self.assertIn('desktop = "i3"', content)
            self.assertIn("work = true", content)
            self.assertNotIn("use_gap", content)
            for seed in seeds:
                rendered = seed.read_text()
                self.assertIn("fallback: abort", rendered)
                self.assertIn("geoip: false", rendered)
                self.assertIn("uri: http://archive.ubuntu.com/ubuntu", rendered)
                self.assertIn("preserve_sources_list: false", rendered)
                if seed.parent.name.startswith("wired-"):
                    network = re.search(r"^  network: (.+)$", rendered, re.MULTILINE)
                    self.assertIsNotNone(network)
                    wired = json.loads(network.group(1))["ethernets"]["wired"]
                    self.assertTrue(wired["dhcp4"])
                    self.assertTrue(wired["critical"])
                self.assertIn(
                    "netplan set --root-dir /target ethernets.wired.critical=null",
                    rendered,
                )
                self.assertIn("network: {config: disabled}", rendered)
                self.assertIn("subiquity-disable-cloudinit-networking.cfg", rendered)
            self.assertNotIn("@@", "\n".join(
                line for line in content.splitlines()
                if not line.lstrip().startswith("#")
            ))

    def test_hardware_waits_but_test_media_can_autostart(self):
        for auto, timeout in [("0", "-1"), ("1", "5")]:
            result = bash('grub_cfg_header /theme', AUTO_INSTALL=auto)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn(f"set timeout={timeout}", result.stdout)

    def test_debian_menu_has_only_selected_desktop_and_supported_storage(self):
        with tempfile.TemporaryDirectory() as tmp:
            for subdir in ["isolinux", "boot/grub"]:
                (Path(tmp) / subdir).mkdir(parents=True)
            result = bash(
                function("scripts/build.sh", "configure_bootloaders")
                + '\nconfigure_bootloaders',
                ISO_EXTRACT=tmp, SEED_DIR=str(ROOT / "seed"), DESKTOP="i3",
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            grub = (Path(tmp) / "boot/grub/grub.cfg").read_text()
            bios = (Path(tmp) / "isolinux/isolinux.cfg").read_text()
            self.assertEqual(grub.count("menuentry "), 4)
            self.assertNotIn("Hyprland", grub)
            self.assertNotIn("free space", grub)
            self.assertNotIn("sysinit_desktop=i3", grub)
            self.assertIn("timeout 0", bios)

    def test_docker_suite_never_crosses_distributions(self):
        policy = function("seed/bootstrap.sh", "docker_repository_suite")
        for distro, suite, expected in [
            ("debian", "forky", "trixie"), ("debian", "trixie", "trixie"),
            ("ubuntu", "resolute", "resolute"),
            ("ubuntu", "unknown", "unknown"),
        ]:
            with self.subTest(distro=distro, suite=suite):
                result = bash(policy + f"\ndocker_repository_suite {distro} {suite}")
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.strip(), expected)
        self.assertNotEqual(
            bash(policy + "\ndocker_repository_suite arch rolling").returncode, 0,
        )

    def test_plymouth_theme_selection_supports_both_distros(self):
        select = function("seed/bootstrap.sh", "set_plymouth_theme")
        for selector, expected in [
            ("yes", ["plymouth-set-default-theme sysinit"]),
            ("no", [
                "update-alternatives --install /usr/share/plymouth/themes/default.plymouth default.plymouth /usr/share/plymouth/themes/sysinit/sysinit.plymouth 100",
                "update-alternatives --set default.plymouth /usr/share/plymouth/themes/sysinit/sysinit.plymouth",
            ]),
        ]:
            with self.subTest(debian_selector=selector):
                result = bash(select + '''
command() {
  if [[ "$*" == "-v plymouth-set-default-theme" ]]; then
    [[ "$SELECTOR" == yes ]]
  else
    builtin command "$@"
  fi
}
sudo() { printf "%s\\n" "$*"; }
set_plymouth_theme sysinit
''', SELECTOR=selector)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(result.stdout.splitlines(), expected)

    def test_uefi_uses_private_writable_variables(self):
        with tempfile.TemporaryDirectory() as tmp:
            code = Path(tmp) / "code.fd"
            variables = Path(tmp) / "vars.fd"
            code.write_bytes(b"firmware")
            variables.write_bytes(b"pristine variables")
            result = bash(
                f'set_firmware_args "{tmp}/vm"; printf "%s\\n" "${{FIRMWARE_ARGS[@]}}"',
                FIRMWARE="uefi", OVMF_CODE=str(code), OVMF_VARS=str(variables),
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn(f"readonly=on,file={code}", result.stdout)
            self.assertIn(f"file={tmp}/vm/vars.fd", result.stdout)
            private = Path(tmp) / "vm/vars.fd"
            private.write_bytes(b"changed by guest")
            self.assertEqual(variables.read_bytes(), b"pristine variables")

    def test_failed_installer_retains_serial_log(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "serial.log"
            log.write_text("installer failure evidence")
            result = bash(
                function("scripts/test.sh", "cleanup")
                + '\nssh_cmd() { return 1; }\nset +e\nfalse\ncleanup',
                QEMU_PID="", REMOVE_TEST_DISK_ON_EXIT="0", SERIAL_LOG=str(log),
                FIRMWARE_DIR=tmp + "/firmware",
            )
            self.assertNotEqual(result.returncode, 0)
            self.assertTrue(log.exists())

    def test_installer_failure_report_requires_completion_marker(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = Path(tmp) / "installer.log"
            check = function("scripts/test.sh", "check_installer_failure")
            log.write_text("collecting network diagnostics\n")
            self.assertEqual(
                bash(check + "\ncheck_installer_failure", INSTALLER_LOG=str(log)).returncode,
                0,
            )
            log.write_text("E: Package has no installation candidate\nSYSINIT_INSTALL_FAILED\n")
            result = bash(check + "\ncheck_installer_failure", INSTALLER_LOG=str(log))
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("no installation candidate", result.stdout)

    def test_desktop_check_waits_for_new_boot_and_times_out(self):
        wait = function("scripts/test.sh", "wait_for_desktop")
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp) / "polls"
            state.write_text("0")
            # Only replace the remote transport and clock, not the wait logic.
            transport = '''
ssh_cmd() {
  if [[ "$*" == "cat /proc/sys/kernel/random/boot_id" ]]; then
    if [[ "$(cat "$STATE")" == 0 ]]; then printf old; else printf new; fi
  else
    [[ "$(cat "$STATE")" != 0 ]]
  fi
}
sleep() { printf 1 > "$STATE"; }
'''
            result = bash(
                wait + transport + '\nwait_for_desktop',
                STATE=str(state), BOOT_ID="old", BOOTSTRAP_TIMEOUT="30",
                DESKTOP="i3", FULL_PROVISION="1",
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(state.read_text(), "1")
            result = bash(
                wait + '\nssh_cmd() { printf old; }\nsleep() { :; }\nwait_for_desktop',
                BOOT_ID="old", BOOTSTRAP_TIMEOUT="0", DESKTOP="i3",
                FULL_PROVISION="1",
            )
            self.assertNotEqual(result.returncode, 0)

    def test_desktop_check_retries_marker_read_across_reboot(self):
        with tempfile.TemporaryDirectory() as tmp:
            state = Path(tmp) / "reconnected"
            state.write_text("0")
            result = bash(
                function("scripts/test.sh", "wait_for_desktop") + '''
ssh_cmd() {
  case "$*" in
    "cat /opt/sysinit/.bootstrapped")
      [[ "$(cat "$STATE")" != 0 ]] || return 255
      printf old ;;
    "cat /proc/sys/kernel/random/boot_id")
      if [[ "$(cat "$STATE")" == 0 ]]; then printf old; else printf new; fi ;;
    *) return 0 ;;
  esac
}
sleep() { printf 1 > "$STATE"; }
wait_for_desktop
printf "%s" "$BOOT_ID"
''',
                STATE=str(state), BOOT_ID="", BOOTSTRAP_TIMEOUT="30",
                DESKTOP="i3",
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(state.read_text(), "1")
            self.assertTrue(result.stdout.endswith("old"))


if __name__ == "__main__":
    unittest.main()
