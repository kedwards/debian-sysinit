#!/usr/bin/env bash
# Installs this live system to a disk. The live image is already bootstrapped, so the
# install unpacks it as is (no downloads) and makes it bootable. Run on tty1 by
# sysinit-install.service from the live ISO's "Install sysinit" boot entry.
set -euo pipefail

SQUASHFS=/run/live/medium/live/filesystem.squashfs
TARGET=/mnt/sysinit-target
LOG=/var/log/sysinit-install.log
TITLE="Install sysinit"

ask() { whiptail --title "$TITLE" "$@" 3>&1 1>&2 2>&3; }
say() {
  echo "$*" >>"$LOG"
  plymouth display-message --text="$*" 2>/dev/null || echo "$*"
}
fail() {
  plymouth quit 2>/dev/null || true
  whiptail --title "$TITLE" --msgbox "${1:-The install stopped; see $LOG.}\n\nPress Enter for a root shell (type reboot to restart)." 10 64 || true
  bash -l || true
  exit 1
}
trap fail ERR

# 1. Questions
boot_disk=$(lsblk -no PKNAME "$(findmnt -no SOURCE /run/live/medium)" 2>/dev/null || true)
disks=()
while read -r name type size model; do
  [[ $type == disk && $name != /dev/zram* && ${name#/dev/} != "$boot_disk" ]] || continue
  disks+=("$name" "$size ${model:-}")
# -e: skip ramdisk, floppy, loop and CD-ROM devices (block majors 1, 2, 7, 11).
done < <(lsblk -dnpo NAME,TYPE,SIZE,MODEL -e 1,2,7,11)
(( ${#disks[@]} )) || fail "No disk found to install to."
disk=$(ask --menu "Disk to install to. Everything on it is erased." 16 70 6 "${disks[@]}")

hostname=$(ask --inputbox "Hostname:" 8 60 debian)
until [[ $hostname =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]]; do
  hostname=$(ask --inputbox "Hostname (letters, digits and -):" 8 60 "$hostname")
done
user=$(ask --inputbox "Username:" 8 60 "$(sed -n 's/.*\busername=\([^ ]*\).*/\1/p' /proc/cmdline)")
until [[ $user =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; do
  user=$(ask --inputbox "Username (lowercase letters, digits, _ and -):" 8 60 "$user")
done
while :; do
  password=$(ask --passwordbox "Password for $user:" 8 60)
  [[ -n $password && $password == "$(ask --passwordbox "Repeat the password:" 8 60)" ]] && break
  whiptail --title "$TITLE" --msgbox "The passwords were empty or did not match." 8 60
done
ask --yesno "Erase ALL data on $disk and install sysinit?" 8 60

# 2. From here on the splash covers the screen and shows progress.
plymouthd --mode=boot --kernel-command-line="quiet splash" && plymouth show-splash || true

say "Partitioning $disk"
wipefs -af "$disk" >>"$LOG"
parted -s "$disk" mklabel gpt \
  mkpart bios 1MiB 2MiB set 1 bios_grub on \
  mkpart esp fat32 2MiB 514MiB set 2 esp on \
  mkpart root ext4 514MiB 100%
udevadm settle
mapfile -t parts < <(lsblk -lnpo NAME,TYPE "$disk" | awk '$2 == "part" {print $1}')
esp=${parts[1]} root=${parts[2]}
mkfs.fat -F 32 -n EFI "$esp" >>"$LOG"
mkfs.ext4 -qF -L root "$root"
mkdir -p "$TARGET"
mount -t ext4 "$root" "$TARGET"
mkdir -p "$TARGET/boot/efi"
mount -t vfat "$esp" "$TARGET/boot/efi"

unsquashfs -f -d "$TARGET" -percentage "$SQUASHFS" 2>>"$LOG" | while read -r pct; do
  say "Copying the system ${pct}%"
done

say "Configuring the system"
for d in dev proc sys run; do mount --rbind "/$d" "$TARGET/$d"; mount --make-rslave "$TARGET/$d"; done
cat > "$TARGET/etc/fstab" <<EOF
UUID=$(blkid -s UUID -o value "$root") / ext4 errors=remount-ro 0 1
UUID=$(blkid -s UUID -o value "$esp") /boot/efi vfat umask=0077 0 1
EOF
echo "$hostname" > "$TARGET/etc/hostname"
printf '127.0.0.1\tlocalhost\n127.0.1.1\t%s\n::1\tlocalhost ip6-localhost ip6-loopback\n' "$hostname" > "$TARGET/etc/hosts"
# Live-only: passwordless sudo, live-config settings, this installer.
rm -rf "$TARGET/etc/sudoers.d/90-live-nopasswd" "$TARGET/etc/live" \
  "$TARGET/usr/local/lib/sysinit/sysinit-install.sh" "$TARGET/etc/systemd/system/sysinit-install.service" \
  "$TARGET/etc/systemd/system/multi-user.target.wants/sysinit-install.service"
: > "$TARGET/etc/machine-id"

chroot "$TARGET" /bin/bash -euo pipefail -s "$user" "$disk" >>"$LOG" 2>&1 <<'EOF'
user=$1 disk=$2
export DEBIAN_FRONTEND=noninteractive
# Purging live-boot rebuilds the initramfs without its live hooks.
apt-get purge -y $(dpkg-query -W -f '${db:Status-Abbrev} ${Package}\n' 'live-*' | awk '$1 == "ii" {print $2}')
rm -f /etc/ssh/ssh_host_*
ssh-keygen -A
useradd -m -s /bin/bash -G sudo,docker "$user"
# useradd copies only part of this /etc/skel (no .ssh, .config, .bashrc ...) yet exits 0.
cp -a /etc/skel/. "/home/$user/"
chown -R "$user:$user" "/home/$user"
if [[ -d /opt/mise ]]; then chown -R "$user:$user" /opt/mise; fi
systemctl enable greetd
[[ -f /etc/default/grub ]] || cp /usr/share/grub/default/grub /etc/default/grub
sed -i -E '/^GRUB_CMDLINE_LINUX_DEFAULT=/{/splash/!s/"$/ splash"/}' /etc/default/grub
grub-install --target=i386-pc "$disk"
grub-install --target=x86_64-efi --efi-directory=/boot/efi --removable --no-nvram
update-grub
EOF
printf '%s:%s\n' "$user" "$password" | chroot "$TARGET" chpasswd

say "Finishing"
sync
umount -R "$TARGET"

plymouth quit 2>/dev/null || true
whiptail --title "$TITLE" --msgbox "sysinit is installed on $disk.\n\nRemove the install media, then press Enter to restart." 10 64
systemctl reboot
