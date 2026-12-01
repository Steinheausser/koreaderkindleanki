#!/bin/sh
# Removes the KOReader boot autostart installed by install-autostart.sh (run as root on the Kindle).

set -e
JOB=/etc/upstart/koreader-autostart.conf

if [ "$(id -u)" != 0 ]; then
    echo "Run this as root" >&2
    exit 1
fi
if [ ! -f "$JOB" ]; then
    echo "$JOB not installed"
    exit 0
fi

mntroot rw
trap 'mntroot ro' EXIT
rm -f "$JOB"
echo "Removed $JOB"
