# Debian Sysinit

Builds and tests unattended installs of Debian and Ubuntu with the same first-boot bootstrap and dotfiles:

- **installer ISOs** for real hardware: a remastered Debian netinst (preseed) and a remastered Ubuntu
  live-server ISO (autoinstall), with the same boot menu
- **cloud images** for fast desktop testing in VMs: the Debian or Ubuntu cloud image plus a NoCloud seed,
  booting into your dotfiles' i3 or Hyprland desktop

`DISTRO=debian|ubuntu` picks the distro for both. There is no custom live desktop/live-CD build:
the installer ISOs install to disk, while cloud images provide disposable desktop VMs without
running an installer. Ubuntu's upstream image is named **live-server**, but it is still an installer,
not a preconfigured live desktop.

Both workflows need Internet access for packages and dotfiles. The ISO embeds the bootstrap and
the dotfiles repository **reference**, not a checkout of the desktop or an offline package set.
Chezmoi owns the desktop configuration; this repository builds the base install and starts chezmoi.

## What this repository contains

- `Taskfile.yml` — convenience tasks for the ISO and cloud-image build/test flows
- `preseed.cfg.tmpl` — the unattended Debian installer template
- `seed/autoinstall.yaml.tmpl` — the Ubuntu autoinstall template, the counterpart of the preseed
- `seed/user-data` — cloud-init template for the cloud-image flow
- `seed/sysinit-bootstrap.service`, `seed/resolved-fallback-dns.conf` — first-boot unit and DNS fallback
- `seed/ubuntu-wifi-connect.py` — joins the baked-in WiFi network at the start of an Ubuntu install
- `seed/bootstrap.sh` — base bootstrap for Debian and Ubuntu (packages, Docker, AWS SSM plugin, mise,
  chezmoi in `/usr/local/bin`; with `DOTFILES_REPO` set it also applies the dotfiles and reboots).
  The ISOs copy it into the installed system and the cloud image gets it through `user-data`; it runs on
  first boot, and can also be run on its own on a stock install (see below). chezmoi installs the mise
  tools (including uv) and the desktop.
- `reach-plymouth-theme/<theme>/` — Plymouth themes (`reach`, `personal`; `personal` reuses reach's
  progress-bar images); `reach-splash-assets/<theme>/` — matching GRUB/isolinux menu art
- `scripts/make-theme-art.sh` — regenerates the derived art (reach logo, personal banner composition,
  GRUB backgrounds and fonts)
- `scripts/build.sh` — downloads, verifies, modifies, and rebuilds the Debian installer ISO
- `scripts/build-ubuntu.sh` — downloads, verifies and remasters the Ubuntu live-server ISO
- `scripts/test.sh` — boots a generated ISO in QEMU and validates the installed system
  plus first-boot `sysinit` bootstrap behavior (both distros)
- `scripts/test-config.py` — regression checks for inputs, seed rendering and test-task configuration
- `scripts/build-image.sh`, `scripts/test-image.sh`, `scripts/lib/cloud-image-test.sh` — cloud image overlay,
  NoCloud seed and its test
- `scripts/lib/common.sh` — shared SSH key discovery, preseed and cloud-init rendering, GRUB theme and QEMU helpers
- `reference/full-preseed-dump.cfg` — a `debconf-get-selections --installer` dump captured after a
  successful manual install; the master list of valid `d-i` question names, owners, and types for
  cross-checking `preseed.cfg.tmpl` by hand

## What each workflow does

### Boot menu

Each ISO is built for one `DESKTOP`: `hyprland`, `i3` or `none` (base system only).
The default is Hyprland on Debian Testing and Ubuntu 26.10+, and i3 on Ubuntu 26.04.
Hyprland is rejected on Ubuntu releases older than 26.10.

BIOS and UEFI menus each offer these choices for that desktop. Debian has the LUKS pair only when
`LUKS_PASSWORD` is set:

- **ERASES WHOLE DISK (Ethernet)** — LVM installation to `DISK`; asks only for your user info
  (nothing at all when `USER_PASSWORD` is set).
- **ERASES WHOLE DISK (WiFi)** — the same layout, with network prompts unless `WIFI_SSID` is set.
- **ERASES WHOLE DISK + LUKS (Ethernet)** — encrypted whole-disk LVM. With `LUKS_PASSWORD`
  set it installs to `DISK` without asking. Otherwise (Ubuntu only), on the storage screen pick the disk, tick "Encrypt the LVM group with LUKS" and enter a passphrase;
  without that tick the install is not encrypted.
- **ERASES WHOLE DISK + LUKS (WiFi)** — the same encrypted layout, with network prompts.
- **choose partitions (Ethernet)** — opens the installer's partitioning screen.
- **choose partitions (WiFi)** — opens partitioning and network setup.

Partitioning choices (including disk encryption) come from the LUKS and "choose partitions"
entries. The LUKS passphrase, the user and the WiFi network are asked for at install time unless you [bake them in](#bake-your-answers-into-the-iso). Ubuntu's interactive LUKS entry grows the root LV to fill the encrypted volume group,
avoiding Ubuntu Server's default 100 GiB scaled root LV.

Hardware ISOs **wait for an explicit selection**; they do not erase a disk after a countdown.
Only the disposable media built by `iso:test` and `iso:run` automatically starts installation.
There is no automatic free-space/dual-boot mode. Use manual partitioning if you need to keep another OS.

Debian always installs Testing (forky), including when `DESKTOP=i3` or `none`; selecting i3 no longer
switches to stable. `DESKTOP` and `WORK` are written to `~/.config/chezmoi/chezmoi.toml`, so unattended
chezmoi initialization uses the intended desktop and work-machine settings.

### Boot and splash theme

`PLYMOUTH_THEME` selects the installer menu art and the installed system's boot splash together:

- `none` (default) — upstream text/plain installer menus, no custom Plymouth theme, no splash during
  first-boot provisioning and no `splash` added to the kernel command line.
- `reach` — Reach DevOps artwork on the BIOS (isolinux) and UEFI (GRUB) menus, and the `reach` Plymouth theme.
  The ISO menus say "Reach DevOps Installer" (`reach-installer-*` art); the installed system's GRUB
  menu and splash say "Reach DevOps Engineering".
- `personal` — the GitHub banner (`reach-splash-assets/personal/source/github-banner.jpg`) on a starfield
  with a name caption, on the menus and as the `personal` Plymouth theme.

With a theme, only that theme is copied into the installed system (`/usr/share/plymouth/themes/<theme>/`
and `/usr/share/grub/themes/<theme>/`). First boot installs Plymouth, selects the theme, rebuilds the
initramfs and adds `quiet loglevel=3 splash plymouth.ignore-serial-consoles` to `GRUB_CMDLINE_LINUX_DEFAULT` (cloud
images boot with `console=ttyS0`, which otherwise forces Plymouth's text view). It also writes
`/etc/default/grub.d/99-sysinit-theme.cfg`: the themed GRUB menu, shown for 5 seconds (cloud images
hide it by default), `gfxterm` kept alongside any serial terminal.

What covers the screen, from power-on:

1. Firmware logo (not controllable from the OS).
2. Themed GRUB menu, then GRUB's "Loading Linux ..." lines over the same art (`GRUB_BACKGROUND`).
3. About half a second of black while the kernel takes the framebuffer over (Debian kernels have no
   deferred fbcon takeover); `quiet loglevel=3` keeps kernel messages off it.
4. Plymouth from the initramfs, right after udev, until boot finishes.
5. First boot only: the splash stays up through provisioning. Plymouth's quit units are skipped until
   `/opt/sysinit/.bootstrapped` exists, and the bootstrap reports progress on the splash, then reboots
   (with `DOTFILES_REPO`) or quits the splash to show the login prompt (also on failure).

ISO installs run `bootstrap.sh --boot-theme` in the target during the install, so steps 2–5 apply to
the very first boot. Cloud images boot the stock image first: until the bootstrap has installed
Plymouth (seconds into the first boot) that boot shows the console; later boots match the ISO.

The GRUB backgrounds (`reach-splash-assets/<theme>/<theme>-grub-1920x1080.jpg`) leave a clear band
for the menu: reach's is the splash art with its static progress bar blended out, personal's is the
banner composition. ASCII DejaVu menu fonts are in `reach-splash-assets/fonts/`. Regenerate all
derived art with `scripts/make-theme-art.sh` (needs ImageMagick and `grub-mkfont`). GRUB only decodes
baseline JPEGs, not progressive ones. The splash shows no systemd unit names: its status line is static
during boot and shows the bootstrap's progress messages on first boot. It is laid out per display and
follows display changes during boot (the GPU driver replacing the firmware framebuffer, external
monitors). Cloud images get the same theme files through `user-data`.

```bash path=null start=null
task iso:build PLYMOUTH_THEME=personal
task cloud:run PLYMOUTH_THEME=reach
```

The default `DISK` is `/dev/nvme0n1`. Override it for other hardware, e.g. `DISK=/dev/sda`. For QEMU/VM
testing use `DISK=/dev/vda` (virtio); `iso:test` and `iso:run` already force it. The "choose partitions"
entries leave disk selection to you.

### WiFi

For WiFi menu entries the installer prompts for the interface, SSID and WPA passphrase, unless
`WIFI_SSID` and `WIFI_PASSWORD` were set at build time; those entries are then labelled
"WiFi, baked-in network". Prefer a wired connection (a USB-C dock or phone USB tethering both appear as
ethernet and work with the Ethernet entries). Debian's installer `netcfg` only speaks WPA2-PSK; it cannot
negotiate WPA3 or WPA3-transition (PMF) and fails with *"the exchange of keys and association with the
access point failed"*.

Ubuntu uses Subiquity's network screen instead; the Debian `netcfg` limitation does not describe
Ubuntu's WiFi support. If Ubuntu cannot join the baked-in network within about a minute, it shows
the network screen instead. Wireless hardware still needs firmware supported by the chosen upstream ISO.
Debian 13 netinst images include `non-free-firmware`, including Intel wireless firmware.

On Ubuntu's network screen, wait until the WiFi interface shows an IP address before continuing. If
none appears, the passphrase is the first thing to check: the field is masked, and a rejected
passphrase looks like a DHCP failure. To see the reason, press Ctrl+Alt+F2 and run
`journalctl -b | grep -i handshake`; `pre-shared key may be incorrect` means the passphrase was rejected.

### Debian installer ISO

The custom ISO:

- starts from the current Debian 13 `amd64` netinst image
- injects the rendered preseed files (one per network x partitioning variant) into the installer initrd
- rewrites BIOS and UEFI boot entries for the installation choices
- installs Debian Testing (forky), using either whole-disk LVM or manual partitioning.
  The installer itself remains the stable trixie installer
- asks for your full name, username and password at install time (no password hash on the ISO;
  setting `USER_PASSWORD` pre-answers them)
- installs `openssh-server`, `sudo`, `curl`, `git`, `gnupg`, `systemd-resolved`, and `qemu-guest-agent` (no `cloud-init`)
- injects your SSH public key and enables SSH access
- copies `bootstrap.sh`, `sysinit-bootstrap.service` and the DNS fallback from `/cdrom/sysinit/` in its `late_command`
  and enables the service, so it runs on first boot. Debian ISO installs omit cloud-init;
  NetworkManager owns networking

### Ubuntu autoinstall ISO

`DISTRO=ubuntu task iso:build` remasters the newest Ubuntu `UBUNTU_RELEASE` (default `26.04`) live-server
ISO with the same first-boot setup and six installation choices:

- uses the selected release and desktop independently, with i3 as the default for Ubuntu 26.04
- one NoCloud seed per entry in `/sysinit/<net>-<part>/` on the ISO, picked with `ds=nocloud;s=...` on the
  kernel command line, with the autoinstall rendered from `seed/autoinstall.yaml.tmpl`
- whole disk: LVM using all of `DISK`, or an interactive variant that asks for a LUKS
  passphrase and fills the encrypted VG; choose partitions: the storage screen.
  WiFi shows the network screen
- explicitly selects the Ubuntu archive instead of accepting an offline fallback.
  Wired DHCP routes are preserved during installer network reconfiguration; this installer-only
  setting is removed before NetworkManager takes over the installed system
- NetworkManager alone manages the installed system's network; systemd-networkd is disabled
- asks for your name, username and password on the identity screen (no password hash on the ISO;
  setting `USER_PASSWORD` pre-answers them), then installs your SSH
  public key, passwordless sudo, desktop/work answers and the same first-boot bootstrap as Debian
- cloud-init stays installed (Ubuntu's installer uses it) but with its network handling turned off

`DISTRO=ubuntu` works with `iso:test`, `iso:run` and `iso:boot` too.

### Cloud image workflow (desktop testing in VMs)

`task cloud:run` creates and boots a fresh VM from the distro's cloud image, without an installer.
Setup time depends on downloads, upgrades and desktop provisioning:

- downloads the Debian 13 generic or Ubuntu `UBUNTU_RELEASE` server cloud image once and checks its
  published checksum (downloading it again when the image was updated upstream)
- renders `seed/user-data` with your user, SSH key, `DOTFILES_REPO`, `DESKTOP` and `WORK`
  and builds a NoCloud seed ISO with `cloud-localds`
- creates a 40G QCOW2 overlay; `cloud:build` and `cloud:run` replace that overlay,
  while `cloud:boot` preserves and reuses it
- on Debian, upgrades the trixie cloud image to forky regardless of desktop choice
- runs the same first-boot bootstrap, which applies the dotfiles and reboots into the desktop

```bash path=null start=null
task cloud:run DISTRO=ubuntu WORK=true   # new VM with dotfiles; Ubuntu 26.04 defaults to i3
task cloud:boot DISTRO=ubuntu            # reuse that VM
task cloud:ssh                           # connect on localhost:$SSH_PORT
task cloud:test DISTRO=ubuntu            # graphical base-system test; no dotfiles or desktop
```

### Bootstrap a stock Debian or Ubuntu install (no custom ISO)

From this checkout, run as your regular user with sudo on a stock Debian or Ubuntu installation:

```bash path=null start=null
bash seed/bootstrap.sh
chezmoi init --apply kedwards/dotfiles
```

The bootstrap installs the base tools and writes `/opt/sysinit/.bootstrapped` when done.
Chezmoi then asks for your work/desktop choices and installs the mise tools and desktop.
Log out and back in for the `docker` group. This bootstrap is not an Arch installer.

## Prerequisites

For the Task workflows:

- `task`, Bash and Python 3
- Docker Engine with the buildx and Compose plugins, accessible to your user without sudo
- host `qemu-system-x86_64`, `qemu-img` and OpenSSH client tools for VM testing
- a graphical desktop and QEMU's GTK backend for visible VMs; the test tasks also support headless mode
- OVMF firmware for UEFI ISO VMs, plus KVM access for practical VM performance.
  The cloud boot tasks explicitly require KVM
- an SSH public key for builds and its matching private key or agent for automated tests;
  `op` is also required when using `SSH_KEY_OP_ITEM`

Build tools such as `xorriso`, `cpio`, `cloud-localds`, curl, checksum tools and OpenSSL are installed
in the builder container. Running build scripts directly requires those tools on the host too.

On Debian/Ubuntu, `scripts/install-requirements.sh` installs host dependencies and Docker using sudo;
install `task` separately. `bash scripts/check-requirements.sh` checks the tool setup.
After being added to the `docker` group, log out and back in, or use `newgrp docker` for the current shell.

## SSH key handling

The build and test scripts try to discover SSH credentials automatically:

- public key: `SSH_PUBKEY`, then `SSH_KEY`, then `SSH_KEY_OP_ITEM`, then `~/.ssh/id_ed25519.pub`, `~/.ssh/id_rsa.pub`, `~/.ssh/id_ecdsa.pub`,
  then the first key in your SSH agent or the 1Password SSH agent
- private key for tests: `~/.ssh/id_ed25519`, `~/.ssh/id_rsa`, `~/.ssh/id_ecdsa`, then the 1Password SSH agent

1Password is optional: `SSH_KEY` takes a public key or the path of a `.pub` file and needs neither
the desktop app nor `op`. To use a key kept in 1Password, sign in and pass the item's ID or `op://` reference; the build only
reads its public key:

```bash path=null start=null
eval "$(op signin)"
SSH_KEY_OP_ITEM=<item id> task iso:build
```

With `SSH_KEY_OP_ITEM` set, builds use that item's public key and tests use its
private key from the throwaway agent, even when `~/.ssh` also has keys.

If no usable SSH key is found, the build or test command exits with an error.

## Usage

### Build the custom installer ISO

```bash path=null start=null
task iso:build
task iso:build DISTRO=ubuntu UBUNTU_RELEASE=26.04 WORK=true
```

The first-boot service runs the base bootstrap, then fetches and applies `DOTFILES_REPO`
(default `kedwards/dotfiles`) using chezmoi with the preseeded `DESKTOP` and `WORK` answers.
The repository is fetched at provisioning time: local uncommitted dotfiles are not included,
and changing the remote dotfiles alone does not require rebuilding the installer.

Set `DISK` appropriately before building hardware media. To use another repository:

```bash path=null start=null
task iso:build DOTFILES_REPO=you/dotfiles
```

#### Bake your answers into the ISO

By default the installer asks for your user info and, on the WiFi entries, the network. Set any of
these to skip the matching questions:

```bash path=null start=null
USER_NAME=alice USER_PASSWORD='secret' \
WIFI_SSID='my-network' WIFI_PASSWORD='passphrase' \
LUKS_PASSWORD='disk passphrase' \
SSH_KEY=~/.ssh/id_ed25519.pub \
DISK=/dev/nvme0n1 task iso:build DISTRO=ubuntu
```

- `USER_NAME` and `USER_PASSWORD` go together: without a password the installer asks for both.
- `WIFI_SSID` and `WIFI_PASSWORD` go together and apply to the WiFi entries only.
- `LUKS_PASSWORD` applies to the LUKS entries only; the plain "ERASES WHOLE DISK" entries stay
  unencrypted. You still type it at every boot, including the reboots during setup. Use printable
  ASCII. The disk is not overwritten with random data first. Change it after installing with
  `sudo cryptsetup luksChangeKey <partition>` if the ISO may have been seen by others.
- `SSH_KEY` is a public key or the path of one. Some key is always baked in (see
  [SSH key handling](#ssh-key-handling)).

With all of them the "ERASES WHOLE DISK" entries ask nothing once selected. The build prints which
answers the ISO carries. The WiFi password, LUKS passphrase (and on Debian the user password) are stored in plain text,
Ubuntu's user password as a hash: anyone with the ISO can read them, so keep it private.

Setup runs in the background on first boot, then reboots into the configured system.
Do not interrupt package installation. The bootstrap attempts to repair an interrupted dpkg run on retry;
inspect failures on the installed machine with `sudo journalctl -fu sysinit-bootstrap`.
The completion marker at `/opt/sysinit/.bootstrapped` prevents the service from rerunning after success.
`DOTFILES_REPO` also works on a standalone bootstrap run, but the stock-install path above leaves
chezmoi interactive so you can choose desktop/work settings.

The build script alone omits dotfiles application unless `DOTFILES_REPO` is set:

```bash path=null start=null
DOTFILES_REPO=you/dotfiles bash scripts/build.sh
```

### Check configuration without a VM

```bash path=null start=null
task config:test
```

### Test the installer and first boot

```bash path=null start=null
task iso:test
task iso:test DISTRO=ubuntu UBUNTU_RELEASE=26.04 WORK=true KEEP_TEST_DISK=1
```

Both build disposable media targeting the VM's `/dev/vda`; they do not attach your hardware disks.
Builds run in Docker, but the test VM runs on the host and opens a GTK window by default.
ISO tests default to UEFI; use `FIRMWARE=bios` for the legacy path.

The base test installs the OS, boots its disk, waits for SSH and the bootstrap, and checks networking,
tools, SSH/sudo access, theme setup and service health. It does **not** apply dotfiles.
Debian should have no cloud-init; Ubuntu keeps it with network handling disabled.

To also fetch/apply the dotfiles and check the provisioning reboot and display manager:

```bash path=null start=null
task iso:test DISTRO=ubuntu WORK=true FULL_PROVISION=1 KEEP_TEST_DISK=1
```

`FULL_PROVISION` applies only to `iso:test`; `cloud:test` always tests the base bootstrap without a desktop.
Display-manager readiness is not a substitute for visually checking a usable desktop.
For manual inspection:

```bash path=null start=null
task iso:run DISTRO=ubuntu WORK=true
task iso:boot DISTRO=ubuntu
```

`iso:run` replaces its previous VM disk and applies dotfiles; `iso:boot` reuses it.
Similarly, `cloud:run` replaces its overlay, while `cloud:boot` reuses it.

The installer timeout is a maximum, not a fixed delay: 900 seconds for Ubuntu and 600 for Debian.
Bootstrap/provisioning has a separate timeout. Override the install limit or hide the test window when needed:

```bash path=null start=null
task iso:test DISTRO=ubuntu INSTALL_TIMEOUT=1200 QEMU_DISPLAY=none
```

Failed automated ISO tests retain logs under `build/test-logs/`, including guest installer diagnostics
when available. `KEEP_TEST_DISK=1` preserves the ISO test disk and its UEFI variables for diagnosis;
the temporary test ISO is removed after the task.

## Common configuration

These environment variables are supported through `Taskfile.yml` and/or the scripts.
Set them in the shell (`VAR=value task ...`); `task <name> VAR=value` only works for
the variables declared at the top of `Taskfile.yml`.

- `DISTRO` — `debian` (default) or `ubuntu`, for the `iso:*` and `cloud:*` tasks
- `DESKTOP` — desktop answer for both ISO and cloud builds: `hyprland`, `i3` or `none`;
  defaults to i3 on Ubuntu 26.04 and Hyprland on Debian Testing and Ubuntu 26.10+
- `WORK` — chezmoi's work-machine answer, `true` or `false` (default `false`)
- `PLYMOUTH_THEME` — boot menu art and boot splash: `none` (default), `reach` or `personal`
- `UBUNTU_RELEASE` — Ubuntu release for the ISO and cloud image, default `26.04`
- `USER_NAME` — install/bootstrap user name, default `devops`; ISOs use it only with `USER_PASSWORD`
- `USER_PASSWORD` — optional user password, empty by default: ISO installs prompt for full name,
  username and password at install time and cloud images create an SSH-key-only user. It is
  written into the ISO seed or cloud `user-data` (`iso:test`/`iso:run` media default to `devops`)
- `WIFI_SSID`, `WIFI_PASSWORD` — optional WiFi network (WPA, 8–63 characters) for the ISO's WiFi entries
- `SSH_KEY` — public key to inject, or the path of a public key file
- `LUKS_PASSWORD` — optional disk passphrase for the ISO's "ERASES WHOLE DISK + LUKS" entries
- `SSH_KEY_OP_ITEM` — 1Password SSH key item to read the key from instead: its ID, or e.g. `op://Private/ssh`
- `SSH_PUBKEY` — explicit public key content to inject; wins over the two above
- `SSH_PORT` — forwarded host SSH port, default `2222`
- `QEMU_DISPLAY` — test VM display, `gtk` (default) or `none`.
  `iso:run`/`iso:boot` always use GTK; `cloud:run`/`cloud:boot` use GTK with OpenGL
- `FIRMWARE` — ISO VM firmware, `uefi` (default) or `bios`; not used by the cloud workflow
- `FULL_PROVISION` — `1` makes `iso:test` apply dotfiles and check readiness after reboot; default `0`
- `DOTFILES_REPO` — repository to fetch on first boot; public build/run tasks default to `kedwards/dotfiles`
- `INSTALL_TIMEOUT` — ISO installer limit in seconds: 900 for Ubuntu, 600 for Debian
- `KEEP_TEST_DISK` — set to `1` to preserve the ISO test disk as `<distro>-sysinit-test-vda.qcow2`
- `DISK` — whole-disk installer target, default `/dev/nvme0n1`; `iso:test`/`iso:run` force `/dev/vda`
- `OUTPUT_ISO` — output path for `scripts/build.sh` and `scripts/build-ubuntu.sh`
- `OUTPUT_IMAGE`, `OUTPUT_SEED` — cloud overlay and seed ISO paths for `scripts/build-image.sh`
- `IMAGE`, `SEED_ISO` — cloud overlay and seed ISO for `scripts/test-image.sh`
- `TEST_ISO` — ISO path for `scripts/test.sh`
- `TEST_DISK` — ISO test disk path for `scripts/test.sh`

Examples:

```bash path=null start=null
task iso:build USER_NAME=alice DESKTOP=i3
```

```bash path=null start=null
SSH_PORT=2223 QEMU_DISPLAY=none KEEP_TEST_DISK=1 task iso:test
```

## Output artifacts

Typical generated files in the repository root:

- upstream ISOs, for example `debian-13.8.0-amd64-netinst.iso`, `ubuntu-26.04.1-live-server-amd64.iso`
- custom installer ISOs, for example `debian-13.8.0-dotfiles.iso`, `ubuntu-26.04.1-dotfiles.iso`
  (`-sysinit.iso` without `DOTFILES_REPO`)
- installer test disk, `<distro>-sysinit-test-vda.qcow2` (kept when `KEEP_TEST_DISK=1`)
- manual VM disk, `<distro>-sysinit-vm.qcow2`: `task iso:run` installs to it (replacing the last one) and
  `task iso:boot` boots it again later
- ISO VM firmware state, `<disk>.qcow2.uefi/vars.fd`, retained alongside kept disks
- upstream cloud images `debian-13-generic-amd64.qcow2`, `ubuntu-26.04-server-cloudimg-amd64.img`
- cloud VM `sysinit-<distro>-cloud.qcow2` and its seed `sysinit-<distro>-cloud-seed.iso` (`cloud:run`, `cloud:boot`)

`task clean` removes the standard generated ISO, disk and seed filenames listed in `Taskfile.yml`.
It keeps downloaded upstream images, `build/` (including test logs), UEFI state directories, and
outputs saved under custom names or paths. It does not clean the whole workspace.

These artifacts are ignored by git.

## Notable implementation details

- The Debian ISO workflow injects preseed variants into `install.amd/initrd.gz`, making them available early in boot.
- Both `isolinux` and `grub` configs are rewritten, so the ISO works for BIOS and UEFI boots.
- Debian refreshes `md5sum.txt` before repacking; Ubuntu updates the checksum for the changed GRUB configuration.
- The Ubuntu ISO is repacked with `xorriso ... -boot_image any replay`, which keeps the original BIOS and
  UEFI boot setup; Ubuntu boots GRUB for both, so only `grub.cfg` is rewritten.
- GRUB menus use a JPEG splash: Debian's signed UEFI GRUB has a JPEG decoder built in but no PNG one.
- With `PLYMOUTH_THEME=none` no theme directory or GRUB `set theme=` is written; the menus fall back to
  the bootloaders' defaults.
- All three paths install the same `seed/` files (`bootstrap.sh`, the bootstrap unit, the DNS fallback): the ISOs in
  their late commands, the cloud image through `user-data`. Change them in `seed/` and every path stays aligned.

## Notes

- Defaults are for personal testing, not hardened production installs: SSH access and
  passwordless sudo are enabled, and `USER_NAME` defaults to `devops`.
- Hardware ISOs prompt for the user and WiFi credentials at install time unless you bake them in.
  Changing `USER_PASSWORD` does not disable passwordless sudo; that policy is set in the
  installer/cloud templates.
- Treat installation media as private when `USER_PASSWORD`, `WIFI_PASSWORD` or `LUKS_PASSWORD` is set: they are
  readable from the ISO. Ubuntu also keeps a copy of its autoinstall answers in `/var/log/installer/`.
