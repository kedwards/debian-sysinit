# Debian Sysinit

Builds and tests unattended installs of Debian and Ubuntu with the same first-boot bootstrap and dotfiles:

- **installer ISOs** for real hardware: a remastered Debian netinst (preseed) and a remastered Ubuntu
  live-server ISO (autoinstall), with the same boot menu
- **cloud images** for fast desktop testing in VMs: the Debian or Ubuntu cloud image plus a NoCloud seed,
  booting into your dotfiles' i3 or Hyprland desktop

`DISTRO=debian|ubuntu` picks the distro for both. Everything is validated locally in QEMU.

## What this repository contains

- `Taskfile.yml` — convenience tasks for the ISO and cloud-image build/test flows
- `preseed.cfg.tmpl` — the unattended Debian installer template
- `seed/autoinstall.yaml.tmpl` — the Ubuntu autoinstall template, the counterpart of the preseed
- `seed/user-data` — cloud-init template for the cloud-image flow
- `seed/sysinit-bootstrap.service`, `seed/resolved-fallback-dns.conf` — first-boot unit and DNS fallback
- `seed/bootstrap.sh` — headless bootstrap for Debian and Ubuntu (packages, Docker, AWS SSM plugin, mise + uv, chezmoi in /usr/local/bin; with `DOTFILES_REPO` set it also applies the dotfiles and reboots).
  The ISOs copy it into the installed system and the cloud image gets it through `user-data`; it runs on
  first boot, and can also be run on its own on a stock install (see below). chezmoi installs the mise
  tools and the desktop.
- `seed/bootloaders/`, `seed/plymouth/` — boot menu art and the Plymouth boot splash theme
- `scripts/build.sh` — downloads, verifies, modifies, and rebuilds the Debian installer ISO
- `scripts/build-ubuntu.sh` — downloads, verifies and remasters the Ubuntu live-server ISO
- `scripts/test.sh` — boots a generated ISO in QEMU and validates the installed system
  plus first-boot `sysinit` bootstrap behavior (both distros)
- `scripts/build-image.sh`, `scripts/test-image.sh`, `scripts/lib/cloud-image-test.sh` — cloud image overlay,
  NoCloud seed and its test
- `scripts/lib/common.sh` — shared SSH key discovery, preseed and cloud-init rendering, GRUB theme and QEMU helpers
- `reference/full-preseed-dump.cfg` — a `debconf-get-selections --installer` dump captured after a
  successful manual install; the master list of valid `d-i` question names, owners, and types for
  cross-checking `preseed.cfg.tmpl` by hand

## What each workflow does

### Boot menu

The custom ISO has one entry per desktop, partitioning mode and network type. Under UEFI the three
Ethernet/Hyprland installs are on the top level and everything else (WiFi, i3) is under
**Advanced options**; the legacy BIOS menu still lists all twelve. The desktop picks the Debian
release:

- **Hyprland** (listed first, default) installs forky; Hyprland and Quickshell only exist there.
- **i3, Debian stable** installs trixie, for when testing is broken. These entries add the boot argument
  `sysinit_desktop=i3`; you can also add it by hand to any entry (press `e` in GRUB, `Tab` in isolinux).

Either way the matching desktop is written to `~/.config/chezmoi/chezmoi.toml`, so `chezmoi init` doesn't
ask for it. Within each desktop:

| Partitioning | Ethernet | WiFi |
|---|---|---|
| **ERASES WHOLE DISK** — LVM on `DISK`, unattended | default entry, auto-selected after a short timeout | prompts for network |
| **dual-boot, free space** — regular partitions in the largest free area of `DISK`, other OSes kept, unattended | unattended | prompts for network |
| **dual-boot, choose partitions** — the installer's partitioning screen | prompts for partitioning only | prompts for network and partitioning |

For a Windows/Debian dual boot, shrink the Windows partition first (from Windows, Disk Management),
then use either dual-boot entry. "Biggest free space" is fully automatic; "choose partitions" lets you
reuse an existing EFI partition or pick the layout yourself. GRUB runs os-prober, so Windows is added to
the boot menu. The "free space" mode has not been tried against a real Windows disk; check the result
before relying on it.

The default `DISK` is `/dev/nvme0n1`. Override it for other hardware, e.g. `DISK=/dev/sda`. For QEMU/VM
testing use `DISK=/dev/vda` (virtio); `task iso:test` already builds with it. The dual-boot "choose
partitions" entries ignore `DISK`.

### WiFi

By default WiFi credentials are not baked into the image: the installer prompts for the interface, SSID,
and WPA passphrase. Prefer a wired connection (a USB-C dock or phone USB tethering both appear as
ethernet and work with the Ethernet entries). The installer's `netcfg` only speaks WPA2-PSK; it cannot
negotiate WPA3 or WPA3-transition (PMF) and fails with *"the exchange of keys and association with the
access point failed"*.

WiFi also requires wireless firmware in the installer. Current Debian 13 netinst images bundle
`non-free-firmware` (including `firmware-iwlwifi`), so Intel adapters appear automatically.

**Private hands-off wireless build.** Set `WIFI_SSID` and `WIFI_PSK` at build time and the WiFi entries
use them instead of prompting, so they run as unattended as the Ethernet ones:

```bash path=null start=null
WIFI_SSID='my-network' WIFI_PSK='passphrase' task iso:build
```

The credentials are stored in plain text inside the ISO,
so it works only for that network and the ISO must not be shared. Build it, use it, delete it. WPA2-PSK
networks only. The label of the WiFi entries changes to "WiFi, baked-in network".

### Installer ISO workflow

The custom ISO:

- starts from the current Debian 13 `amd64` netinst image
- injects the rendered preseed files (one per network x partitioning variant) into the installer initrd
- rewrites BIOS and UEFI boot entries so the installer runs automatically
- installs Debian testing (forky) with LVM on the target disk, or alongside an existing OS (see the boot menu).
  The trixie installer is used; only the installed suite is forky, because Hyprland and Quickshell only exist there
- creates a `devops` user by default
- installs `openssh-server`, `sudo`, `curl`, `git`, `gnupg`, `systemd-resolved`, and `qemu-guest-agent` (no `cloud-init`)
- injects your SSH public key and enables SSH access
- copies `bootstrap.sh`, `sysinit-bootstrap.service` and the DNS fallback from `/cdrom/sysinit/` in its `late_command`
  and enables the service, so it runs on first boot. No cloud-init on installed hardware: it would rewrite the
  network config on every boot (`/etc/network/interfaces.d/50-cloud-init`) and keep NetworkManager off the ethernet port

### Ubuntu autoinstall ISO

`DISTRO=ubuntu task iso:build` remasters the newest Ubuntu `UBUNTU_RELEASE` (default `26.04`) live-server
ISO into the same installer as the Debian one:

- the same boot menu, splash and twelve entries (desktop x partitioning x network). The desktop does not
  change the release here; Hyprland and i3 both install on Ubuntu, so the i3 entries only change chezmoi's answer
- one NoCloud seed per entry in `/sysinit/<net>-<part>/` on the ISO, picked with `ds=nocloud;s=...` on the
  kernel command line, with the autoinstall rendered from `seed/autoinstall.yaml.tmpl`
- whole disk: LVM using all of `DISK`; free space: Subiquity's `use_gap` mode in the largest gap on `DISK`;
  choose partitions: the storage screen. Wi-Fi without baked-in credentials shows the network screen
- the same packages, user, SSH key, passwordless sudo, desktop answer and first-boot bootstrap as Debian,
  through `late-commands`. NetworkManager manages every interface, and os-prober is on for dual-boot
- cloud-init stays installed (Ubuntu's installer uses it) but with its network handling turned off

`DISTRO=ubuntu` works with `iso:test`, `iso:run` and `iso:boot` too.

### Cloud image workflow (desktop testing in VMs)

`task cloud:run` boots a fresh VM from the distro's cloud image in about a minute, no installer:

- downloads the Debian 13 generic or Ubuntu `UBUNTU_RELEASE` server cloud image once and checks its
  published checksum (downloading it again when the image was updated upstream)
- renders `seed/user-data` with your user, SSH key, `DOTFILES_REPO` and `DESKTOP` (chezmoi's answer)
  and builds a NoCloud seed ISO with `cloud-localds`
- creates a 40G QCOW2 overlay on the base image, so every run starts clean
- on Debian with `DESKTOP=hyprland`, upgrades the trixie image to forky first (Hyprland only exists there)
- runs the same first-boot bootstrap, which applies the dotfiles and reboots into the desktop

```bash path=null start=null
DISTRO=ubuntu DESKTOP=i3 task cloud:run   # fresh VM: build, then boot with an OpenGL display
DISTRO=ubuntu task cloud:boot             # boot that VM again as it was left
task cloud:ssh                            # SSH in (localhost:$SSH_PORT)
DISTRO=ubuntu task cloud:test             # automated headless bootstrap test, no dotfiles
```

### Bootstrap a stock Debian or Ubuntu install (no custom ISO)

Run as your regular user (needs sudo):

```bash path=null start=null
curl -fsSL https://raw.githubusercontent.com/kedwards/debian-sysinit/main/seed/bootstrap.sh | bash
```

It is idempotent and writes `/opt/sysinit/.bootstrapped` when done. Then apply your dotfiles with
`chezmoi init --apply <repo>` to get the mise tools. Log out and back in for the `docker` group.

## Prerequisites

Common tools:

- `bash`
- `curl`
- `ssh`
- `qemu-system-x86_64`
- `qemu-img`
- `sha256sum`, `sha512sum`
- `openssl`

ISO workflow:

- `python3`
- `xorriso`
- `cpio`
- `gzip`
- `dd`

Cloud image workflow:

- `cloud-localds`

Optional:

- `task` if you want to use `Taskfile.yml`
- a local SSH public/private key pair in `~/.ssh/`, or a 1Password SSH agent
- KVM access for faster QEMU runs

## SSH key handling

The build and test scripts try to discover SSH credentials automatically:

- public key: `SSH_PUBKEY`, then `~/.ssh/id_ed25519.pub`, `~/.ssh/id_rsa.pub`, `~/.ssh/id_ecdsa.pub`, then the 1Password SSH agent
- private key for tests: `~/.ssh/id_ed25519`, `~/.ssh/id_rsa`, `~/.ssh/id_ecdsa`, then the 1Password SSH agent

With `SSH_KEY_OP_ITEM` set, builds use that item's public key and tests use its
private key from the throwaway agent, even when `~/.ssh` also has keys.

If no usable SSH key is found, the build or test command exits with an error.

## Usage

### Build the custom installer ISO

```bash path=null start=null
task iso:build
```

The ISO comes with your dotfiles baked in: the first-boot service runs
`chezmoi init --apply --promptDefaults $DOTFILES_REPO` (default `kedwards/dotfiles`) after the base bootstrap,
so the desktop picked in the boot menu is installed and configured without you doing anything. Set
`DOTFILES_REPO` to use another repo:

```bash path=null start=null
USER_NAME=kedwards USER_PASSWORD='...' DOTFILES_REPO=you/dotfiles task iso:build
```

The first boot runs in the background after boot (the login screen says so until it finishes), then reboots
into the desktop. Don't force a reboot while it runs; if one happens anyway, the next boot repairs dpkg and resumes.
`DOTFILES_REPO` also works on a standalone `bootstrap.sh` run.

The script alone only bakes dotfiles when `DOTFILES_REPO` is set:

```bash path=null start=null
DOTFILES_REPO=you/dotfiles bash scripts/build.sh
```

### Test the installer ISO workflow

```bash path=null start=null
task iso:test
```

or:

```bash path=null start=null
TEST_ISO=./debian-13.4.0-sysinit.iso bash scripts/test.sh
```

The ISO test flow now:

1. installs Debian from the custom ISO
2. boots the installed disk
3. waits for SSH
4. waits for `sysinit-bootstrap.service` to finish on first boot
5. asserts cloud-init is not installed, bootstrap completion, Docker, `systemd-resolved`, `mise`, `chezmoi`, sudo, and service health

## Common configuration

These environment variables are supported through `Taskfile.yml` and/or the scripts.
Set them in the shell (`VAR=value task ...`); `task <name> VAR=value` only works for
the variables declared at the top of `Taskfile.yml`.

- `DISTRO` — `debian` (default) or `ubuntu`, for the `iso:*` and `cloud:*` tasks
- `DESKTOP` — chezmoi's desktop answer for the cloud image: `hyprland` (default), `i3` or `none`
- `UBUNTU_RELEASE` — Ubuntu release for the ISO and cloud image, default `26.04`
- `USER_NAME` — install/bootstrap user name, default `devops`
- `USER_PASSWORD` — install user password for the ISO path, default `devops`
- `SSH_PUBKEY` — explicit public key content to inject
- `SSH_PORT` — forwarded host SSH port, default `2222`
- `QEMU_DISPLAY` — `gtk` or `none`
- `KEEP_TEST_DISK` — set to `1` to preserve the ISO test disk as `<distro>-sysinit-test-vda.qcow2`
- `DISK` — target install disk for the whole-disk and free-space entries, default `/dev/nvme0n1`; use `/dev/vda` in VMs
- `WIFI_SSID`, `WIFI_PSK` — bake a WiFi network into the ISO for a private hands-off wireless build
- `OUTPUT_ISO` — output path for `scripts/build.sh` and `scripts/build-ubuntu.sh`
- `OUTPUT_IMAGE`, `OUTPUT_SEED` — cloud overlay and seed ISO paths for `scripts/build-image.sh`
- `IMAGE`, `SEED_ISO` — cloud overlay and seed ISO for `scripts/test-image.sh`
- `TEST_ISO` — ISO path for `scripts/test.sh`
- `TEST_DISK` — ISO test disk path for `scripts/test.sh`

Examples:

```bash path=null start=null
USER_NAME=alice USER_PASSWORD=changeme task iso:build
```

```bash path=null start=null
SSH_PORT=2223 QEMU_DISPLAY=none KEEP_TEST_DISK=1 task iso:test
```

## Output artifacts

Typical generated files in the repository root:

- upstream ISOs, for example `debian-13.4.0-amd64-netinst.iso`, `ubuntu-26.04.1-live-server-amd64.iso`
- custom installer ISOs, for example `debian-13.4.0-dotfiles.iso`, `ubuntu-26.04.1-dotfiles.iso`
  (`-sysinit.iso` without `DOTFILES_REPO`)
- installer test disk, `<distro>-sysinit-test-vda.qcow2` (kept when `KEEP_TEST_DISK=1`)
- manual VM disk, `<distro>-sysinit-vm.qcow2`: `task iso:run` installs to it (replacing the last one) and
  `task iso:boot` boots it again later
- upstream cloud images `debian-13-generic-amd64.qcow2`, `ubuntu-26.04-server-cloudimg-amd64.img`
- cloud VM `sysinit-<distro>-cloud.qcow2` and its seed `sysinit-<distro>-cloud-seed.iso` (`cloud:run`, `cloud:boot`)

`task clean` removes everything except the downloaded upstream ISOs and images.

These artifacts are ignored by git.

## Notable implementation details

- The ISO workflow injects the preseed file into `install.amd/initrd.gz`, so it is available early in the installer boot process.
- Both `isolinux` and `grub` configs are rewritten, so the ISO works for BIOS and UEFI boots.
- The ISO workflow refreshes `md5sum.txt` before packing the final image.
- The Ubuntu ISO is repacked with `xorriso ... -boot_image any replay`, which keeps the original BIOS and
  UEFI boot setup; Ubuntu boots GRUB for both, so only `grub.cfg` is rewritten.
- GRUB menus use a JPEG splash: Debian's signed UEFI GRUB has a JPEG decoder built in but no PNG one.
- All three paths install the same `seed/` files (`bootstrap.sh`, the bootstrap unit, the DNS fallback): the ISOs in
  their late commands, the cloud image through `user-data`. Change them in `seed/` and every path stays aligned.

## Notes

- The defaults are convenient for local testing, not hardened production installs.
- Passwordless sudo and the default `devops` credentials should be overridden for any real use.
