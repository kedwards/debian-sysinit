#!/usr/bin/env python3
"""Join the baked-in WiFi network before Subiquity starts (an early-command).

The autoinstall cannot do this alone: the live system has no wpasupplicant until it is
installed from the ISO's package pool, and netplan's networkd backend only accepts WiFi
devices by interface name, which is unknown when the ISO is built. This installs the
package, renames the placeholder device in /autoinstall.yaml and connects. If that fails,
the network screen is shown instead. Subiquity re-reads /autoinstall.yaml afterwards.
"""
import os
from pathlib import Path
import subprocess
import time

import yaml

AUTOINSTALL = Path("/autoinstall.yaml")
NETPLAN = Path("/etc/netplan/60-sysinit-wifi.yaml")  # Subiquity replaces it with its own
SYS_NET = Path("/sys/class/net")
PLACEHOLDER = "wifi"
# netplan acts differently when it believes it runs inside the installer's snap.
ENV = {k: v for k, v in os.environ.items() if not k.startswith("SNAP")}


def run(*cmd):
    return subprocess.run(cmd, env={**ENV, "DEBIAN_FRONTEND": "noninteractive"})


def wait_for(check, seconds):
    for _ in range(seconds):
        if result := check():
            return result
        time.sleep(1)
    return None


def wireless_interface():
    return next((p.parent.name for p in sorted(SYS_NET.glob("*/phy80211"))), None)


def has_default_route(name):
    return subprocess.run(
        ["ip", "-4", "route", "show", "default", "dev", name],
        env=ENV, text=True, capture_output=True,
    ).stdout.strip()


def write_private(path, data):
    path.touch(mode=0o600)
    path.chmod(0o600)
    path.write_text(yaml.safe_dump(data, sort_keys=False))


def connect(network):
    if run("apt-get", "install", "--yes", "wpasupplicant").returncode:
        return False
    name = wait_for(wireless_interface, 30)
    if not name:
        return False
    network["wifis"] = {name: network["wifis"][PLACEHOLDER]}
    write_private(NETPLAN, {"network": network})
    return run("netplan", "apply").returncode == 0 and bool(
        wait_for(lambda: has_default_route(name), 60)
    )


def main():
    document = yaml.safe_load(AUTOINSTALL.read_text())
    config = document.get("autoinstall", document)
    if not connect(config["network"]):
        print("Could not join the baked-in WiFi network; showing the network screen.", flush=True)
        if NETPLAN.exists():
            NETPLAN.unlink()
            run("netplan", "apply")
        del config["network"]
        config["interactive-sections"] = ["network", *config.get("interactive-sections", [])]
    write_private(AUTOINSTALL, document)


if __name__ == "__main__":
    main()
