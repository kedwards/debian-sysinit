#!/usr/bin/env python3
import base64
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import textwrap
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
             "UBUNTU_RELEASE": "26.04", "AUTO_INSTALL": "0", "PLYMOUTH_THEME": "none",
             "WIFI_SSID": "", "WIFI_PASSWORD": "", "LUKS_PASSWORD": "", "SSH_KEY": "", **env},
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
                "for key in ['QEMU_DISPLAY', 'INSTALL_TIMEOUT', 'TEST_ISO', 'TEST_DISK', 'PLYMOUTH_THEME']}}, stream)\n"
                " stream.write('\\n')\n"
            )
            recorder.chmod(0o755)
            capture = directory / "calls.jsonl"
            env = {**os.environ, "PATH": f"{tmp}:{os.environ['PATH']}",
                   "CAPTURE": str(capture)}
            for key in ["QEMU_DISPLAY", "INSTALL_TIMEOUT", "PLYMOUTH_THEME"]:
                env.pop(key, None)
            for task, distro, overrides, display, timeout in [
                ("iso:test", "ubuntu", [], "gtk", "900"),
                ("iso:test", "debian", [], "gtk", "600"),
                ("cloud:test", "ubuntu", [], "gtk", None),
                ("iso:test", "ubuntu",
                 ["QEMU_DISPLAY=none", "INSTALL_TIMEOUT=1200", "PLYMOUTH_THEME=reach"], "none", "1200"),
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
                    self.assertEqual(call["env"]["PLYMOUTH_THEME"], "reach" if overrides else "none")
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

    def test_theme_selection_defaults_to_none_and_rejects_unknown_names(self):
        for theme in ["", "none", "personal", "reach"]:
            result = bash(
                'configure_install_inputs; printf "%s" "$PLYMOUTH_THEME"',
                PLYMOUTH_THEME=theme,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout, theme or "none")
        self.assertNotEqual(
            bash("configure_install_inputs", PLYMOUTH_THEME="../reach").returncode, 0,
        )

    def test_iso_stages_only_the_selected_theme(self):
        for theme in ["none", "personal", "reach"]:
            with self.subTest(theme=theme), tempfile.TemporaryDirectory() as tmp:
                result = bash(
                    f'render_iso_seed_files "{ROOT}/seed" "{tmp}" owner/dotfiles',
                    PLYMOUTH_THEME=theme,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                unit = (Path(tmp) / "sysinit-bootstrap.service").read_text()
                self.assertIn("User=@SYSINIT_USERNAME@", unit)
                self.assertIn(f"Environment=PLYMOUTH_THEME={theme}", unit)
                share = Path(tmp) / "share"
                self.assertTrue(share.is_dir(), "late commands copy share/. unconditionally")
                files = [path for path in share.rglob("*") if path.is_file()]
                if theme == "none":
                    self.assertEqual(files, [])
                    continue
                self.assertEqual(
                    {path.relative_to(share).parts[:3] for path in files},
                    {("plymouth", "themes", theme), ("grub", "themes", theme)},
                )
                grub = share / "grub/themes" / theme
                self.assertIn('desktop-image: "splash.jpg"', (grub / "theme.txt").read_text())
                self.assertIn("Booting the highlighted entry", (grub / "theme.txt").read_text())
                self.assertEqual(
                    (grub / "splash.jpg").read_bytes(),
                    (ROOT / f"reach-splash-assets/{theme}/{theme}-grub-1920x1080.jpg").read_bytes(),
                )
                theme_dir = share / "plymouth/themes" / theme
                descriptor = (theme_dir / f"{theme}.plymouth").read_text()
                self.assertIn(f"ImageDir=/usr/share/plymouth/themes/{theme}", descriptor)
                self.assertIn(f"/{theme}/{theme}.script", descriptor)
                self.assertFalse(any(path.suffix in [".svg", ".md"] for path in files))
                script = (theme_dir / f"{theme}.script").read_text()
                # Bootstrap progress (`plymouth display-message`) must reach the splash.
                self.assertIn("Plymouth.SetMessageFunction(", script)
                # Boot status updates are systemd unit names; the splash keeps its static line.
                self.assertNotIn("Plymouth.SetUpdateStatusFunction(", script)
                # Displays change during boot (GPU driver takeover, external monitors): sizes are
                # read per display and re-checked every frame, never once for the whole canvas.
                self.assertNotRegex(script, r"Window\.Get(Width|Height)\(\)")
                self.assertRegex(script, r"fun refresh_callback\(\)\s*\{\s*update_layouts\(\);")
                # Every image the script loads ships with the theme.
                images = set(re.findall(r'Image\("([^"]+)"\)', script))
                self.assertIn("background.png", images)
                for image in images:
                    self.assertTrue((theme_dir / image).is_file(), image)
                self.assertEqual(theme == "reach", (theme_dir / "reach-mark.png").is_file())

    def test_cloud_embeds_only_selected_theme_files(self):
        for theme in ["none", "personal", "reach"]:
            with self.subTest(theme=theme), tempfile.TemporaryDirectory() as tmp:
                output = Path(tmp) / "user-data"
                result = bash(
                    f'render_cloud_init_user_data "{ROOT}/seed/user-data" "{output}" '
                    'tester unused "ssh-ed25519 AAAA test" owner/dotfiles i3 forky',
                    PLYMOUTH_THEME=theme,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                content = output.read_text()
                self.assertIn(f"Environment=PLYMOUTH_THEME={theme}", content)
                files = [
                    json.loads(line[4:]) for line in content.splitlines()
                    if line.startswith("  - {")
                ]
                if theme == "none":
                    self.assertEqual(files, [])
                else:
                    self.assertTrue(files, "cloud seed must include actual theme assets")
                    expected = f"/usr/share/plymouth/themes/{theme}/"
                    grub = f"/usr/share/grub/themes/{theme}/"
                    self.assertTrue(all(
                        entry["path"].startswith((expected, grub)) for entry in files
                    ))
                    self.assertIn(grub + "theme.txt", [entry["path"] for entry in files])
                    self.assertIn(grub + "splash.jpg", [entry["path"] for entry in files])
                    descriptor = next(
                        entry for entry in files if entry["path"].endswith(".plymouth")
                    )
                    self.assertEqual(descriptor["encoding"], "b64")
                    self.assertIn(
                        expected.encode(), base64.b64decode(descriptor["content"]),
                    )

    def test_boot_menu_uses_selected_artwork_or_no_custom_art(self):
        for theme in ["none", "personal", "reach"]:
            with self.subTest(theme=theme), tempfile.TemporaryDirectory() as tmp:
                result = bash(
                    f'write_grub_theme "{ROOT}/seed" "{tmp}/grub"; '
                    'grub_cfg_header /custom/theme.txt',
                    PLYMOUTH_THEME=theme,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                if theme == "none":
                    self.assertFalse((Path(tmp) / "grub").exists())
                    self.assertNotIn("set theme=", result.stdout)
                else:
                    self.assertIn("set theme=/custom/theme.txt", result.stdout)
                    theme_txt = (Path(tmp) / "grub/theme.txt").read_text()
                    self.assertIn("Installing the highlighted entry", theme_txt)
                    # Every font the theme names ships as a .pf2 with that internal
                    # name, and the ISO header loads it before setting the theme.
                    shipped = {}
                    for pf2 in (Path(tmp) / "grub").glob("*.pf2"):
                        data = pf2.read_bytes()
                        at = data.index(b"NAME") + 4
                        size = int.from_bytes(data[at:at + 4], "big")
                        shipped[data[at + 4:at + 4 + size].rstrip(b"\0").decode()] = pf2.name
                    wanted = set(re.findall(r'font = "([^"]+)"', theme_txt))
                    self.assertTrue(wanted)
                    self.assertLessEqual(wanted, set(shipped))
                    header = result.stdout
                    for name in wanted:
                        self.assertIn(f"loadfont /custom/{shipped[name]}", header)
                        self.assertLess(
                            header.index(f"loadfont /custom/{shipped[name]}"),
                            header.index("set theme="),
                        )
                    # The ISO menus use the installer variant where the theme has one.
                    art = ROOT / f"reach-splash-assets/{theme}"
                    media = art / f"{theme}-installer-grub-1920x1080.jpg"
                    if not media.is_file():
                        media = art / f"{theme}-grub-1920x1080.jpg"
                    self.assertEqual(theme == "reach", "installer" in media.name)
                    self.assertEqual((Path(tmp) / "grub/splash.jpg").read_bytes(), media.read_bytes())

    def test_grub_splash_jpegs_are_baseline(self):
        # GRUB's jpeg module decodes only baseline (SOF0) JPEGs; a progressive
        # (SOF2) file fails the theme load with "error: invalid argument".
        for path in sorted((ROOT / "reach-splash-assets").glob("*/*.jpg")):
            with self.subTest(path=path.name):
                data = path.read_bytes()
                index, frames = 2, []
                while index + 4 <= len(data) and data[index] == 0xFF:
                    marker = data[index + 1]
                    if marker == 0xDA:  # start of scan: frame header seen by now
                        break
                    if 0xC0 <= marker <= 0xCF and marker not in (0xC4, 0xC8, 0xCC):
                        frames.append(marker)
                    index += 2 + int.from_bytes(data[index + 2:index + 4], "big")
                self.assertEqual(frames, [0xC0])

    def test_grub_drop_in_shows_themed_menu_and_keeps_serial(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "etc/default").mkdir(parents=True)
            (root / "etc/default/grub").write_text("GRUB_TIMEOUT=5\n")
            theme = root / "usr/share/grub/themes/reach"
            theme.mkdir(parents=True)
            (theme / "theme.txt").write_text("")
            body = (
                function("seed/bootstrap.sh", "configure_grub_theme")
                .replace("/etc/default", f"{tmp}/etc/default")
                .replace("/usr/share/grub", f"{tmp}/usr/share/grub")
            )
            result = bash(
                body + '\nsudo() { "$@"; }\nconfigure_grub_theme',
                PLYMOUTH_THEME="reach",
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            drop_in = root / "etc/default/grub.d/99-sysinit-theme.cfg"
            for before, output, terminal_input in [
                ("", "gfxterm", ""),
                # Debian cloud image
                ('GRUB_TERMINAL_OUTPUT="gfxterm serial"; GRUB_TIMEOUT=0', "gfxterm serial", ""),
                ('GRUB_TERMINAL="console serial"', "gfxterm serial", "console serial"),
                ('GRUB_TERMINAL=console; GRUB_TIMEOUT_STYLE=hidden', "gfxterm", "console"),
            ]:
                with self.subTest(before=before):
                    shown = subprocess.run(
                        ["sh", "-c", f'{before}\n. "{drop_in}"\n'
                         'printf "%s|%s|%s|%s|%s|%s|%s" "$GRUB_THEME" "$GRUB_TIMEOUT" '
                         '"$GRUB_TIMEOUT_STYLE" "${GRUB_TERMINAL:-}" '
                         '"$GRUB_TERMINAL_OUTPUT" "${GRUB_TERMINAL_INPUT:-}" "$GRUB_GFXMODE"'],
                        text=True, capture_output=True, check=True,
                    ).stdout
                    self.assertEqual(
                        shown,
                        f"{theme}/theme.txt|5|menu||{output}|{terminal_input}"
                        "|1920x1080,1280x720,auto",
                    )
            # Without shipped GRUB theme files (e.g. bootstrap.sh run on its own) nothing is written.
            drop_in.unlink()
            (theme / "theme.txt").unlink()
            result = bash(body + '\nsudo() { "$@"; }\nconfigure_grub_theme', PLYMOUTH_THEME="reach")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertFalse(drop_in.exists())

    def test_install_time_boot_theme_is_complete_and_idempotent(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            binary = root / "bin"
            binary.mkdir()
            (root / "etc/default").mkdir(parents=True)
            grub = root / "etc/default/grub"
            grub.write_text('GRUB_CMDLINE_LINUX_DEFAULT=" splash"\nGRUB_CMDLINE_LINUX="console=ttyS0"\n')
            share = root / "usr/share"
            result = bash(f'stage_theme_files "{ROOT}/seed" "{share}"', PLYMOUTH_THEME="reach")
            self.assertEqual(result.returncode, 0, result.stderr)
            for name in ["plymouth-set-default-theme"]:
                (binary / name).write_text("#!/bin/sh\nexit 0\n")
                (binary / name).chmod(0o755)
            # sudo runs file edits inside the sandbox and records everything.
            (binary / "sudo").write_text('''#!/usr/bin/env bash
printf '%s\\n' "$*" >> "$COMMAND_LOG"
case "$1" in
  mkdir|tee|sed|rm) for arg in "$@"; do [[ "$arg" != /* || "$arg" == "$SANDBOX"/* ]] || exit 99; done; "$@" ;;
esac
''')
            (binary / "sudo").chmod(0o755)
            script = root / "bootstrap.sh"
            text = (ROOT / "seed/bootstrap.sh").read_text()
            for path in ["/etc/default", "/etc/systemd/system", "/var/lib/sysinit",
                         "/usr/share/plymouth/themes", "/usr/share/grub/themes", "/opt/sysinit"]:
                text = text.replace(path, f"{tmp}{path}")
            script.write_text(text)
            log = root / "commands"
            env = {**os.environ, "PATH": f"{binary}:{os.environ['PATH']}",
                   "PLYMOUTH_THEME": "reach", "SANDBOX": tmp, "COMMAND_LOG": str(log)}
            for run in [1, 2]:
                log.write_text("")
                result = subprocess.run(["bash", str(script), "--boot-theme"],
                                        env=env, text=True, capture_output=True)
                self.assertEqual(result.returncode, 0, result.stderr)
                commands = log.read_text()
                self.assertIn("apt-get install -y plymouth plymouth-themes", commands)
                self.assertIn("plymouth-set-default-theme reach", commands)
                for unit in ["plymouth-quit", "plymouth-quit-wait"]:
                    hold = root / f"etc/systemd/system/{unit}.service.d/sysinit-first-boot.conf"
                    self.assertIn(f"ConditionPathExists={tmp}/opt/sysinit/.bootstrapped", hold.read_text())
                if run == 1:
                    self.assertIn("update-initramfs -u", commands)
                    self.assertIn("update-grub", commands)
                else:
                    # The first-boot bootstrap finds the stamp and skips the rebuilds.
                    self.assertNotIn("update-initramfs", commands)
                    self.assertNotIn("update-grub", commands)
            self.assertEqual(
                grub.read_text().splitlines()[0],
                'GRUB_CMDLINE_LINUX_DEFAULT=" splash quiet loglevel=3 plymouth.ignore-serial-consoles"',
            )
            drop_in = (root / "etc/default/grub.d/99-sysinit-theme.cfg").read_text()
            self.assertIn(f"GRUB_THEME={tmp}/usr/share/grub/themes/reach/theme.txt", drop_in)
            self.assertIn(f"GRUB_BACKGROUND={tmp}/usr/share/grub/themes/reach/splash.jpg", drop_in)
            self.assertIn("GRUB_GFXPAYLOAD_LINUX=keep", drop_in)

    def test_no_theme_bootstrap_does_not_run_branding_commands(self):
        result = bash(
            function("seed/bootstrap.sh", "install_plymouth_theme") + '''
sudo() { printf "unexpected branding command"; return 99; }
set_plymouth_theme() { printf "unexpected theme selection"; return 99; }
install_plymouth_theme
''',
            PLYMOUTH_THEME="none",
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, "")

    def test_complete_none_bootstrap_skips_all_branding(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            home = root / "home/tester"
            binary = home / ".local/bin"
            binary.mkdir(parents=True)
            (root / "etc/apt/sources.list.d").mkdir(parents=True)
            (root / "etc/apt/apt.conf.d").mkdir()
            (root / "etc/apt/sources.list.d/docker.sources").touch()
            for name in ["mise", "chezmoi", "session-manager-plugin", "sessionmanagerplugin"]:
                path = binary / name
                path.write_text("#!/bin/sh\nexit 0\n")
                path.chmod(0o755)
            getent = binary / "getent"
            getent.write_text('#!/bin/sh\nprintf "tester:x:1000:1000::%s:/bin/bash\\n" "$TEST_HOME"\n')
            getent.chmod(0o755)
            sudo = binary / "sudo"
            sudo.write_text('''#!/usr/bin/env bash
printf '%s\\n' "$*" >> "$COMMAND_LOG"
case "$1" in
  mkdir|tee)
    [[ "${@: -1}" == "$SANDBOX/"* ]] || exit 99
    "$@" ;;
esac
''')
            sudo.chmod(0o755)
            script = root / "bootstrap.sh"
            script.write_text(
                (ROOT / "seed/bootstrap.sh").read_text()
                .replace("/opt/sysinit", f"{tmp}/opt/sysinit")
                .replace("/etc/apt", f"{tmp}/etc/apt")
            )
            for repo in ["", "owner/dotfiles"]:
                log = root / "commands"
                log.write_text("")
                result = subprocess.run(
                    ["bash", str(script)],
                    env={**os.environ, "PATH": f"{binary}:{os.environ['PATH']}",
                         "PLYMOUTH_THEME": "none", "USER_NAME": "tester",
                         "DOTFILES_REPO": repo, "SPLASH": "", "TEST_HOME": str(home),
                         "SANDBOX": tmp, "COMMAND_LOG": str(log)},
                    text=True, capture_output=True,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertTrue((root / "opt/sysinit/.bootstrapped").is_file())
                for command in ["plymouth", "update-initramfs", "update-grub"]:
                    self.assertNotIn(command, log.read_text())

    def test_invalid_inputs_are_rejected(self):
        for env in [
            {"DISTRO": "arch"}, {"WORK": "yes"}, {"DESKTOP": "typo"},
            {"UBUNTU_RELEASE": "26.04/../../"},
            {"DISTRO": "ubuntu", "DESKTOP": "hyprland"},
            {"AUTO_INSTALL": "yes"},
            {"WIFI_SSID": "net"}, {"WIFI_PASSWORD": "long enough"},
            {"WIFI_SSID": "net", "WIFI_PASSWORD": "short"},
            {"LUKS_PASSWORD": "caf\u00e9"}, {"LUKS_PASSWORD": "trailing "}, {"LUKS_PASSWORD": "a\nb"},
        ]:
            with self.subTest(env=env):
                result = bash("configure_install_inputs", **env)
                self.assertNotEqual(result.returncode, 0)

    def test_debian_seed_preserves_testing_for_i3_and_work_answer(self):
        with tempfile.TemporaryDirectory() as tmp:
            result = bash(
                f'render_preseed_variants "{ROOT}/preseed.cfg.tmpl" "{tmp}" '
                '/dev/vda tester unused "ssh-ed25519 AAAA test"',
                DESKTOP="i3", WORK="true", PLYMOUTH_THEME="reach",
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            seeds = sorted(Path(tmp).glob("preseed-*.cfg"))
            self.assertEqual(len(seeds), 4)
            content = (Path(tmp) / "preseed-wired-disk.cfg").read_text()
            self.assertIn("mirror/suite string forky", content)
            self.assertNotIn("debconf-set mirror/suite trixie", content)
            self.assertIn('desktop = "i3"', content)
            self.assertIn("work = true", content)
            # The boot is themed in the target, before the resolver stub breaks chroot DNS,
            # and a theming failure must not abort the install.
            theme = "in-target env PLYMOUTH_THEME=reach /usr/local/lib/sysinit/bootstrap.sh --boot-theme || true;"
            self.assertIn(theme, content)
            self.assertLess(content.index(theme), content.index("apt-get install -y systemd-resolved"))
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

    def test_cloud_seed_locks_password_when_user_password_is_unset(self):
        with tempfile.TemporaryDirectory() as tmp:
            output = Path(tmp) / "user-data"
            for password, lock, has_hash in [("", "true", False), ("test-pass", "false", True)]:
                with self.subTest(password=password):
                    result = bash(
                        f'render_cloud_init_user_data "{ROOT}/seed/user-data" "{output}" '
                        f'tester "{password}" "ssh-ed25519 AAAA test" owner/dotfiles i3 forky',
                    )
                    self.assertEqual(result.returncode, 0, result.stderr)
                    content = output.read_text()
                    self.assertIn(f"lock_passwd: {lock}", content)
                    self.assertEqual("passwd: $6$" in content, has_hash)
                    self.assertIn("User=tester", content)
                    self.assertNotIn("@SYSINIT_USERNAME@", content)
                    self.assertNotIn("@@", "\n".join(
                        line for line in content.splitlines()
                        if not line.lstrip().startswith("#")
                    ))

    def test_debian_interactive_user_info_by_default(self):
        for password in ("", "test-pass"):
            with self.subTest(password=password), tempfile.TemporaryDirectory() as tmp:
                result = bash(
                    f'render_preseed_variants "{ROOT}/preseed.cfg.tmpl" "{tmp}" '
                    f'/dev/vda tester "{password}" "ssh-ed25519 AAAA test"'
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                seeds = sorted(Path(tmp).glob("preseed-*.cfg"))
                self.assertEqual(len(seeds), 4)
                content = (Path(tmp) / "preseed-wired-disk.cfg").read_text()
                self.assertIn('u="$(awk -F:', content)
                self.assertIn('sed "s|@SYSINIT_USERNAME@|$u|g"', content)
                self.assertNotIn("@@USER_NAME@@", content)
                self.assertEqual("d-i passwd/username string " in content, bool(password))
                self.assertEqual("d-i passwd/user-password password " in content, bool(password))
                self.assertNotIn("@@", "\n".join(
                    line for line in content.splitlines()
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
                PLYMOUTH_THEME="personal",
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            seeds = list(Path(tmp).glob("sysinit/*/user-data"))
            self.assertEqual(len(seeds), 6)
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
                self.assertIn(
                    "curtin in-target -- env PLYMOUTH_THEME=personal "
                    "/usr/local/lib/sysinit/bootstrap.sh --boot-theme || true",
                    rendered,
                )
            self.assertNotIn("@@", "\n".join(
                line for line in content.splitlines()
                if not line.lstrip().startswith("#")
            ))

    def test_ubuntu_identity_is_interactive_unless_user_password_is_set(self):
        render = (
            function("scripts/build-ubuntu.sh", "render_autoinstall_variants")
            + '\nrender_autoinstall_variants'
        )
        for password in ("", "test-pass"):
            with self.subTest(password=password), tempfile.TemporaryDirectory() as tmp:
                result = bash(
                    render, TEMPLATE=str(ROOT / "seed/autoinstall.yaml.tmpl"),
                    SEED_DIR=str(ROOT / "seed"), WORK_DIR=tmp,
                    DISK="/dev/vda", USER_NAME="tester", USER_PASSWORD=password,
                    SSH_PUBKEY="ssh-ed25519 AAAA test", DESKTOP="i3", WORK="false",
                    PLYMOUTH_THEME="none",
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                seeds = sorted(Path(tmp).glob("sysinit/*/user-data"))
                self.assertEqual(len(seeds), 6)
                for seed in seeds:
                    content = seed.read_text()
                    interactive = json.loads(re.search(
                        r"^  interactive-sections: (.+)$", content, re.MULTILINE
                    ).group(1))
                    self.assertEqual("identity" in interactive, not password)
                    identity = re.search(r"^  identity: (.+)$", content, re.MULTILINE)
                    if password:
                        self.assertIsNotNone(identity)
                        data = json.loads(identity.group(1))
                        self.assertEqual(data["username"], "tester")
                        self.assertEqual(data["hostname"], "ubuntu")
                        self.assertTrue(data["password"].startswith("$6$"))
                        self.assertNotIn(password, content)
                    else:
                        self.assertIsNone(identity)
                        self.assertNotIn("$6$", content)
                    self.assertIn('u="$(awk -F:', content)
                    self.assertIn('sed "s|@SYSINIT_USERNAME@|$u|g"', content)
                    self.assertNotIn("@@", "\n".join(
                        line for line in content.splitlines()
                        if not line.lstrip().startswith("#")
                    ))

    def test_ubuntu_interactive_luks_whole_disk_option(self):
        render = (
            function("scripts/build-ubuntu.sh", "render_autoinstall_variants")
            + '\nrender_autoinstall_variants'
        )
        with tempfile.TemporaryDirectory() as tmp:
            result = bash(
                render, TEMPLATE=str(ROOT / "seed/autoinstall.yaml.tmpl"),
                SEED_DIR=str(ROOT / "seed"), WORK_DIR=tmp,
                DISK="/dev/vda", USER_NAME="tester", USER_PASSWORD="unused",
                SSH_PUBKEY="ssh-ed25519 AAAA test", DESKTOP="i3", WORK="false",
                PLYMOUTH_THEME="none",
            )
            self.assertEqual(result.returncode, 0, result.stderr)

            def seed(name):
                return (Path(tmp) / f"sysinit/{name}/user-data").read_text()

            def interactive(name):
                line = re.search(r"^  interactive-sections: (.+)$", seed(name), re.MULTILINE)
                self.assertIsNotNone(line)
                return json.loads(line.group(1))

            def storage(name):
                line = re.search(r"^  storage: (.+)$", seed(name), re.MULTILINE)
                return json.loads(line.group(1)) if line else None

            self.assertEqual(interactive("wired-disk"), [])
            self.assertEqual(storage("wired-disk")["layout"]["sizing-policy"], "all")
            self.assertNotIn("lvextend", seed("wired-disk"))

            self.assertEqual(interactive("wired-disk-luks"), ["storage"])
            self.assertEqual(interactive("wifi-disk-luks"), ["network", "storage"])
            self.assertIsNone(storage("wired-disk-luks"))
            self.assertIn("lvextend -r -l +100%FREE", seed("wired-disk-luks"))

            self.assertEqual(interactive("wired-manual"), ["storage"])
            self.assertEqual(storage("wired-manual"), {"layout": {"name": "direct"}})
            self.assertNotIn("lvextend", seed("wired-manual"))

    def test_debian_wifi_is_answered_only_when_baked_in(self):
        password = 'pa$ @@W|&"\\z'
        for ssid in ["", "My 'Net"]:
            with self.subTest(ssid=ssid), tempfile.TemporaryDirectory() as tmp:
                result = bash(
                    f'render_preseed_variants "{ROOT}/preseed.cfg.tmpl" "{tmp}" '
                    '/dev/vda tester "" "ssh-ed25519 AAAA test"',
                    WIFI_SSID=ssid, WIFI_PASSWORD=password if ssid else "",
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                for part in ["disk", "manual"]:
                    wifi = (Path(tmp) / f"preseed-wifi-{part}.cfg").read_text().splitlines()
                    self.assertEqual(f"d-i netcfg/wireless_essid string {ssid}" in wifi, bool(ssid))
                    self.assertEqual(f"d-i netcfg/wireless_wpa string {password}" in wifi, bool(ssid))
                    wired = (Path(tmp) / f"preseed-wired-{part}.cfg").read_text()
                    self.assertNotIn("netcfg/wireless", wired)

    def test_debian_wifi_entry_is_unattended_only_when_baked_in(self):
        for ssid in ["", "net"]:
            with self.subTest(ssid=ssid), tempfile.TemporaryDirectory() as tmp:
                for subdir in ["isolinux", "boot/grub"]:
                    (Path(tmp) / subdir).mkdir(parents=True)
                result = bash(
                    function("scripts/build.sh", "configure_bootloaders")
                    + '\nconfigure_bootloaders',
                    ISO_EXTRACT=tmp, SEED_DIR=str(ROOT / "seed"), DESKTOP="i3", WIFI_SSID=ssid,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                grub = (Path(tmp) / "boot/grub/grub.cfg").read_text()
                line = next(l for l in grub.splitlines() if "preseed-wifi-disk.cfg" in l)
                self.assertEqual("priority=critical" in line, bool(ssid))
                self.assertEqual("(WiFi, baked-in network)" in grub, bool(ssid))
                line = next(l for l in grub.splitlines() if "preseed-wifi-manual.cfg" in l)
                self.assertIn("priority=high", line)

    def test_ubuntu_wifi_is_answered_only_when_baked_in(self):
        password = 'pa$ @@W|&"\\z'
        for ssid in ["", "My 'Net"]:
            with self.subTest(ssid=ssid), tempfile.TemporaryDirectory() as tmp:
                result = bash(
                    function("scripts/build-ubuntu.sh", "render_autoinstall_variants")
                    + '\nrender_autoinstall_variants',
                    TEMPLATE=str(ROOT / "seed/autoinstall.yaml.tmpl"),
                    SEED_DIR=str(ROOT / "seed"), WORK_DIR=tmp,
                    DISK="/dev/vda", USER_NAME="tester", USER_PASSWORD="unused",
                    SSH_PUBKEY="ssh-ed25519 AAAA test", DESKTOP="i3", WORK="false",
                    WIFI_SSID=ssid, WIFI_PASSWORD=password if ssid else "",
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertNotIn(password, result.stdout)
                seeds = Path(tmp) / "sysinit"
                wifi = (seeds / "wifi-disk/user-data").read_text()
                interactive = json.loads(re.search(
                    r"^  interactive-sections: (.+)$", wifi, re.MULTILINE).group(1))
                self.assertEqual(interactive, [] if ssid else ["network"])
                network = re.search(r"^  network: (.+)$", wifi, re.MULTILINE)
                self.assertEqual("  early-commands:" in wifi, bool(ssid))
                if ssid:
                    device = json.loads(network.group(1))["wifis"]["wifi"]
                    # networkd cannot match WiFi by pattern; the early command names the device.
                    self.assertNotIn("match", device)
                    self.assertEqual(device["access-points"], {ssid: {"password": password}})
                    self.assertTrue((seeds / "ubuntu-wifi-connect.py").is_file())
                else:
                    self.assertIsNone(network)
                wired = (seeds / "wired-disk/user-data").read_text()
                self.assertNotIn("early-commands:", wired)
                self.assertNotIn("access-points", wired)

    def test_ubuntu_wifi_connects_by_interface_name_or_asks(self):
        source = (ROOT / "seed/ubuntu-wifi-connect.py").read_text()
        device = {"dhcp4": True, "access-points": {"net": {"password": "unused-pass"}}}
        for connected in [True, False]:
            with self.subTest(connected=connected), tempfile.TemporaryDirectory() as tmp:
                root = Path(tmp)
                (root / "sys/wlp9s0/phy80211").mkdir(parents=True)
                (root / "sys/enp1s0").mkdir()
                autoinstall = root / "autoinstall.yaml"
                autoinstall.write_text(json.dumps({"autoinstall": {
                    "interactive-sections": ["storage"],
                    "network": {"version": 2, "wifis": {"wifi": device}},
                }}))
                # JSON stands in for YAML, so the tests need no PyYAML.
                (root / "yaml.py").write_text(
                    "import json\nsafe_load = json.loads\n"
                    "def safe_dump(data, sort_keys): return json.dumps(data)\n"
                )
                binary = root / "bin"
                binary.mkdir()
                for name, body in {
                    "apt-get": "exit 0", "netplan": "exit 0",
                    "ip": "echo default via 192.0.2.1" if connected else "exit 0",
                }.items():
                    (binary / name).write_text(f"#!/bin/sh\n{body}\n")
                    (binary / name).chmod(0o755)
                script = (
                    source.replace('"/autoinstall.yaml"', repr(str(autoinstall)))
                    .replace('"/etc/netplan/60-sysinit-wifi.yaml"', repr(str(root / "wifi.yaml")))
                    .replace('"/sys/class/net"', repr(str(root / "sys")))
                    .replace("time.sleep(1)", "pass")
                )
                result = subprocess.run(
                    [sys.executable, "-c", script], text=True, capture_output=True,
                    env={**os.environ, "PYTHONPATH": tmp, "PATH": f"{binary}:{os.environ['PATH']}"},
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                config = json.loads(autoinstall.read_text())["autoinstall"]
                self.assertEqual((root / "wifi.yaml").exists(), connected)
                if connected:
                    self.assertEqual(config["network"]["wifis"], {"wlp9s0": device})
                    self.assertEqual(config["interactive-sections"], ["storage"])
                else:
                    self.assertNotIn("network", config)
                    self.assertEqual(config["interactive-sections"], ["network", "storage"])

    def test_ssh_key_accepts_a_key_or_a_public_key_file(self):
        key = "ssh-ed25519 AAAAtest me@host"
        with tempfile.TemporaryDirectory() as tmp:
            private = Path(tmp) / "id"
            private.write_text("-----BEGIN OPENSSH PRIVATE KEY-----\nsecret\n")
            lonely = Path(tmp) / "lonely"
            lonely.write_text(private.read_text())
            Path(f"{private}.pub").write_text(key + "\n")
            for value, ok in [
                (key, True), (f"{private}.pub", True), (str(private), True), ("~/id.pub", True),
                (str(lonely), False), ("/missing.pub", False), ("not a key", False),
            ]:
                # The host wrapper and a directly run build script agree.
                for script in ['export_ssh_pubkey; printf "%s" "$SSH_PUBKEY"', "resolve_ssh_pubkey"]:
                    with self.subTest(value=value, script=script):
                        result = bash(script, SSH_KEY=value, SSH_PUBKEY="", HOME=tmp)
                        self.assertEqual(result.returncode == 0, ok, result.stderr)
                        self.assertEqual(result.stdout.strip(), key if ok else "")
                        self.assertNotIn("secret", result.stderr)

    def test_empty_ssh_agent_is_not_taken_for_a_key(self):
        with tempfile.TemporaryDirectory() as tmp:
            result = bash(
                f'eval "$(ssh-agent -s -a "{tmp}/agent")" >/dev/null\n'
                'resolve_ssh_pubkey\nssh-agent -k >/dev/null',
                HOME=tmp, SSH_PUBKEY="", SSH_KEY_OP_ITEM="",
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(result.stdout.strip(), "")

    def test_ssh_key_is_read_from_the_1password_item(self):
        with tempfile.TemporaryDirectory() as tmp:
            op = Path(tmp) / "op"
            op.write_text("""#!/bin/sh
case "$*" in
  "read op://Private/ssh/public key"|"read op://vault1/abc123/public key") echo "ssh-ed25519 AAAAop" ;;
  "item get abc123 --format json") echo '{"id": "abc123", "vault": {"id": "vault1"}}' ;;
  *) exit 1 ;;
esac
""")
            op.chmod(0o755)
            for item, ok in [("op://Private/ssh", True), ("abc123", True), ("unknown", False)]:
                with self.subTest(item=item):
                    result = bash(
                        'export_ssh_pubkey; printf "%s" "$SSH_PUBKEY"',
                        SSH_KEY_OP_ITEM=item, SSH_PUBKEY="",
                        PATH=f"{tmp}:{os.environ['PATH']}",
                    )
                    self.assertEqual(result.returncode == 0, ok, result.stderr)
                    self.assertEqual(result.stdout, "ssh-ed25519 AAAAop" if ok else "")

    def test_debian_luks_entries_exist_only_with_a_passphrase(self):
        passphrase = 'lu $ @@W|&"\\z'
        for luks in ["", passphrase]:
            with self.subTest(luks=luks), tempfile.TemporaryDirectory() as tmp:
                for subdir in ["isolinux", "boot/grub"]:
                    (Path(tmp) / subdir).mkdir(parents=True)
                result = bash(
                    function("scripts/build.sh", "configure_bootloaders")
                    + f'\nconfigure_bootloaders\nrender_preseed_variants "{ROOT}/preseed.cfg.tmpl" '
                    f'"{tmp}" /dev/vda tester pw "ssh-ed25519 AAAA test"',
                    ISO_EXTRACT=tmp, SEED_DIR=str(ROOT / "seed"), DESKTOP="i3", LUKS_PASSWORD=luks,
                )
                self.assertEqual(result.returncode, 0, result.stderr)
                grub = (Path(tmp) / "boot/grub/grub.cfg").read_text()
                self.assertEqual("ERASES WHOLE DISK + LUKS (Ethernet)" in grub, bool(luks))
                # Every menu entry's preseed file exists.
                for name in re.findall(r"preseed/file=/(\S+)", grub):
                    self.assertTrue((Path(tmp) / name).is_file(), name)
                plain = (Path(tmp) / "preseed-wired-disk.cfg").read_text()
                self.assertIn("partman-auto/method string lvm", plain)
                self.assertNotIn("partman-crypto", plain)
                if luks:
                    lines = (Path(tmp) / "preseed-wired-disk-luks.cfg").read_text().splitlines()
                    self.assertIn("d-i partman-auto/method string crypto", lines)
                    self.assertNotIn("d-i partman-auto/method string lvm", lines)
                    self.assertIn(f"d-i partman-crypto/passphrase password {luks}", lines)

    def test_ubuntu_luks_passphrase_makes_the_luks_entry_unattended(self):
        passphrase = 'lu $ @@W|&"\\z'
        with tempfile.TemporaryDirectory() as tmp:
            result = bash(
                function("scripts/build-ubuntu.sh", "render_autoinstall_variants")
                + '\nrender_autoinstall_variants',
                TEMPLATE=str(ROOT / "seed/autoinstall.yaml.tmpl"),
                SEED_DIR=str(ROOT / "seed"), WORK_DIR=tmp,
                DISK="/dev/vda", USER_NAME="tester", USER_PASSWORD="unused",
                SSH_PUBKEY="ssh-ed25519 AAAA test", DESKTOP="i3", WORK="false",
                LUKS_PASSWORD=passphrase,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertNotIn(passphrase, result.stdout)
            seeds = {p.parent.name: p.read_text() for p in Path(tmp).glob("sysinit/*/user-data")}
            luks = seeds["wired-disk-luks"]
            self.assertIn("  interactive-sections: []\n", luks)
            layout = json.loads(re.search(r"^  storage: (.+)$", luks, re.MULTILINE).group(1))["layout"]
            self.assertEqual(layout, {"name": "lvm", "sizing-policy": "all",
                                      "match": {"path": "/dev/vda"}, "password": passphrase})
            self.assertNotIn("lvextend", luks)
            for name in ["wired-disk", "wired-manual"]:
                self.assertNotIn(json.dumps(passphrase), seeds[name])

    def test_ubuntu_menu_offers_interactive_luks_entry(self):
        with tempfile.TemporaryDirectory() as tmp:
            result = bash(
                function("scripts/build-ubuntu.sh", "configure_grub")
                + '''
xorriso() {
  if [[ "$*" == *"-osirrox"* ]]; then
    printf 'linux /casper/vmlinuz ---\\ninitrd /casper/initrd\\n' > "$WORK_DIR/grub.orig.cfg"
    printf 'abc ./boot/grub/grub.cfg\\n' > "$WORK_DIR/md5sum.txt"
  fi
}
write_grub_theme() { :; }
grub_cfg_header() { printf 'set timeout=-1'; }
configure_grub
''',
                WORK_DIR=tmp, ISO_DOWNLOAD="unused", SEED_DIR=str(ROOT / "seed"),
                DESKTOP="i3", AUTO_INSTALL="0",
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            grub = (Path(tmp) / "grub.cfg").read_text()
            self.assertEqual(grub.count("menuentry "), 6)
            self.assertIn("i3 - ERASES WHOLE DISK + LUKS (Ethernet)", grub)
            self.assertIn("i3 - ERASES WHOLE DISK + LUKS (WiFi)", grub)
            self.assertIn("/cdrom/sysinit/wired-disk-luks/", grub)
            self.assertIn("/cdrom/sysinit/wifi-disk-luks/", grub)

    def test_ubuntu_restores_dhcp_dropped_by_the_network_screen(self):
        template = (ROOT / "seed/autoinstall.yaml.tmpl").read_text()
        repair = textwrap.dedent(
            re.search(r"python3 - <<'PY'\n(.*?)\n +PY\n", template, re.DOTALL).group(1)
        )
        ap = {"access-points": {"net": {"password": "unused-pass"}}}
        with tempfile.TemporaryDirectory() as tmp:
            config = Path(tmp) / "etc/netplan/00-installer-config.yaml"
            config.parent.mkdir(parents=True)
            # JSON stands in for YAML, so the tests need no PyYAML.
            config.write_text(json.dumps({"network": {
                "version": 2,
                "ethernets": {
                    "unplugged": {"match": {"macaddress": "02:00:00:00:00:01"}},
                    "static": {"addresses": ["192.0.2.2/24"]},
                    "member": {},
                },
                "bonds": {"bond0": {"interfaces": ["member"], "dhcp4": True}},
                "wifis": {"wlan0": {**ap, "critical": True}},
            }}))
            (Path(tmp) / "yaml.py").write_text(
                "from json import load as safe_load, dump as safe_dump\n"
            )
            result = subprocess.run(
                [sys.executable, "-c", repair.replace("/target/", f"{tmp}/")],
                env={**os.environ, "PYTHONPATH": tmp}, text=True, capture_output=True,
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            net = json.loads(config.read_text())["network"]
        self.assertEqual(net["wifis"]["wlan0"], {**ap, "dhcp4": True})
        self.assertTrue(net["ethernets"]["unplugged"]["dhcp4"])
        self.assertEqual(net["ethernets"]["static"], {"addresses": ["192.0.2.2/24"]})
        self.assertEqual(net["ethernets"]["member"], {})

    def test_hardware_waits_but_test_media_can_autostart(self):
        for auto, timeout in [("0", "-1"), ("1", "5")]:
            result = bash('grub_cfg_header /theme', AUTO_INSTALL=auto)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn(f"set timeout={timeout}", result.stdout)

    def test_debian_menu_has_only_selected_desktop_and_supported_storage(self):
        with tempfile.TemporaryDirectory() as tmp:
            for subdir in ["isolinux", "boot/grub"]:
                (Path(tmp) / subdir).mkdir(parents=True)
            (Path(tmp) / "isolinux/vesamenu.c32").write_bytes(b"upstream BIOS menu module")
            result = bash(
                function("scripts/build.sh", "configure_bootloaders")
                + '\nconfigure_bootloaders',
                ISO_EXTRACT=tmp, SEED_DIR=str(ROOT / "seed"), DESKTOP="i3",
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            grub = (Path(tmp) / "boot/grub/grub.cfg").read_text()
            bios = (Path(tmp) / "isolinux/isolinux.cfg").read_text()
            renderer = re.search(r"^ui (.+)$", bios, re.MULTILINE).group(1)
            self.assertTrue((Path(tmp) / "isolinux" / renderer).is_file())
            self.assertEqual(grub.count("menuentry "), 4)
            self.assertNotIn("Hyprland", grub)
            self.assertNotIn("free space", grub)
            self.assertNotIn("sysinit_desktop=i3", grub)
            self.assertIn("timeout 0", bios)

    def test_installer_menus_say_installer_and_boot_art_does_not(self):
        art = ROOT / "reach-splash-assets/reach"
        with tempfile.TemporaryDirectory() as tmp:
            for subdir in ["isolinux", "boot/grub"]:
                (Path(tmp) / subdir).mkdir(parents=True)
            (Path(tmp) / "isolinux/vesamenu.c32").write_bytes(b"upstream BIOS menu module")
            result = bash(
                function("scripts/build.sh", "configure_bootloaders")
                + '\nconfigure_bootloaders',
                ISO_EXTRACT=tmp, SEED_DIR=str(ROOT / "seed"), DESKTOP="i3",
                PLYMOUTH_THEME="reach",
            )
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(
                (Path(tmp) / "isolinux/splash.png").read_bytes(),
                (art / "reach-installer-640x480.png").read_bytes(),
            )
            self.assertEqual(
                (Path(tmp) / "boot/grub/sysinit/splash.jpg").read_bytes(),
                (art / "reach-installer-grub-1920x1080.jpg").read_bytes(),
            )
        script = (ROOT / "reach-plymouth-theme/reach/reach.script").read_text()
        self.assertIn('"Reach DevOps Engineering"', script)
        self.assertNotIn("Installer", script)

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
