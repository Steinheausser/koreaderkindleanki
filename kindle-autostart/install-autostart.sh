#!/bin/sh
# Makes KOReader start automatically on every boot of a jailbroken Kindle (run as root on the Kindle).
# Safe to re-run. Installs an upstart job into the read-only root filesystem, so it is lost on a firmware update.

set -e
HERE="$(cd "$(dirname "$0")" && pwd)"
JOB=/etc/upstart/koreader-autostart.conf

if [ "$(id -u)" != 0 ]; then
    echo "Run this as root" >&2
    exit 1
fi
if [ ! -f /etc/upstart/lab126_gui.conf ]; then
    echo "/etc/upstart/lab126_gui.conf not found; this firmware isn't supported, not installing" >&2
    exit 1
fi
if [ ! -f /mnt/us/documents/KOReader.sh ]; then
    echo "/mnt/us/documents/KOReader.sh not found; install KOReader through KMC/kpm first" >&2
    exit 1
fi

mntroot rw
trap 'mntroot ro' EXIT
cp "$HERE/koreader-autostart.conf" "$JOB"
chmod 644 "$JOB"
echo "Installed $JOB; KOReader will start on the next boot."
echo "To skip it once without uninstalling, create /mnt/us/koreader-no-autostart."
