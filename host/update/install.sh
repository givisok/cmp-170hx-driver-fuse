#!/bin/bash
# install.sh - put the update kit on this host. Run it ON THE HOST as root from the directory
# that holds the files of cmp-170hx-driver-fuse host/update/ (a clone or a copied directory).
# Idempotent: re-run it after every change; a changed file is installed, a backup of the old
# one goes to /var/lib/host-update/backup/<stamp>/.
#   install.sh --dry-run   print what would be done
#
# Undo (everything the kit adds):
#   systemctl disable --now host-update.timer host-update-reboot.timer host-update-postboot.service kernel-trial-guard.timer
#   rm -f /etc/systemd/system/host-update*.service /etc/systemd/system/host-update*.timer \
#         /etc/systemd/system/kernel-trial-guard.service /etc/systemd/system/kernel-trial-guard.timer \
#         /etc/apt/apt.conf.d/99-host-update /etc/kernel-trial-guard.env \
#         /usr/local/sbin/host-update /usr/local/sbin/prereboot-gate.sh /usr/local/sbin/kernel-trial-guard
#   systemctl daemon-reload
#   rm -f /etc/update-motd.d/90-host-update
set -euo pipefail

SRC=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
DRY=0
[ "${1:-}" != "--dry-run" ] || DRY=1
[ "$(id -u)" = 0 ] || { echo "run this as root on the host" >&2; exit 1; }

STATE=/var/lib/host-update
BACKUP=$STATE/backup/$(date +%Y%m%dT%H%M%S)
CHANGED=0

say() { [ "$DRY" = 1 ] && echo "DRY: $*" || echo "$*"; }
inst() {   # inst <src> <dst> <mode>
    local src=$1 dst=$2 mode=$3
    [ -s "$src" ] || { echo "missing source file: $src" >&2; exit 1; }
    if [ -e "$dst" ] && cmp -s "$src" "$dst"; then echo "unchanged  $dst"; return 0; fi
    CHANGED=1
    if [ "$DRY" = 1 ]; then echo "install    $dst <- $src (mode $mode)"; return 0; fi
    if [ -e "$dst" ]; then mkdir -p "$BACKUP"; cp -a "$dst" "$BACKUP/"; fi
    install -m "$mode" "$src" "$dst"
    echo "installed  $dst"
}

for f in host-update prereboot-gate.sh kernel-trial-guard vllm-health.sh; do bash -n "$SRC/$f"; done
sh -n "$SRC/motd-90-host-update"
for f in host-update.service host-update.timer host-update-reboot.service host-update-reboot.timer \
         host-update-postboot.service kernel-trial-guard.service kernel-trial-guard.timer \
         apt.conf.d-99-host-update host-update.conf motd-90-host-update; do
    [ -s "$SRC/$f" ] || { echo "missing source file: $SRC/$f" >&2; exit 1; }
done
# the scripts must at least start from here (usage and status read only)
HOST_UPDATE_NO_ROOT_CHECK=1 HOST_UPDATE_CONF=/dev/null bash "$SRC/host-update" status >/dev/null 2>&1 \
    || { echo "host-update status fails from the source directory - not installing" >&2; exit 1; }

[ "$DRY" = 1 ] || mkdir -p "$STATE"
inst "$SRC/host-update"            /usr/local/sbin/host-update             0755
inst "$SRC/prereboot-gate.sh"      /usr/local/sbin/prereboot-gate.sh       0755
inst "$SRC/kernel-trial-guard"     /usr/local/sbin/kernel-trial-guard      0755
inst "$SRC/host-update.service"          /etc/systemd/system/host-update.service          0644
inst "$SRC/host-update.timer"            /etc/systemd/system/host-update.timer            0644
inst "$SRC/host-update-reboot.service"   /etc/systemd/system/host-update-reboot.service   0644
inst "$SRC/host-update-reboot.timer"     /etc/systemd/system/host-update-reboot.timer     0644
inst "$SRC/host-update-postboot.service" /etc/systemd/system/host-update-postboot.service 0644
inst "$SRC/kernel-trial-guard.service"   /etc/systemd/system/kernel-trial-guard.service   0644
inst "$SRC/kernel-trial-guard.timer"     /etc/systemd/system/kernel-trial-guard.timer     0644
inst "$SRC/apt.conf.d-99-host-update"    /etc/apt/apt.conf.d/99-host-update               0644
if [ -d /etc/update-motd.d ]; then inst "$SRC/motd-90-host-update" /etc/update-motd.d/90-host-update 0755
else echo "WARN: no /etc/update-motd.d on this system - no login banner"; fi
if [ -e /etc/host-update.conf ]; then echo "kept       /etc/host-update.conf (edit by hand if needed)"
else inst "$SRC/host-update.conf" /etc/host-update.conf 0644; fi

# the health probe runs inside CT 101
if pct status 101 2>/dev/null | grep -q '^status: running'; then
    if [ "$DRY" = 1 ]; then echo "push       vllm-health.sh -> CT 101:/root/vllm-health.sh"
    else pct push 101 "$SRC/vllm-health.sh" /root/vllm-health.sh; pct exec 101 -- chmod 755 /root/vllm-health.sh; echo "pushed     CT 101:/root/vllm-health.sh"; fi
else echo "WARN: CT 101 is not running - vllm-health.sh not pushed (the next install run will do it)"; fi

if [ "$DRY" = 1 ]; then echo "DRY: systemctl daemon-reload; enable host-update.timer host-update-reboot.timer host-update-postboot.service"; exit 0; fi
systemctl daemon-reload
systemd-analyze verify /etc/systemd/system/host-update.service /etc/systemd/system/host-update.timer \
    /etc/systemd/system/host-update-reboot.service /etc/systemd/system/host-update-reboot.timer \
    /etc/systemd/system/host-update-postboot.service /etc/systemd/system/kernel-trial-guard.service \
    /etc/systemd/system/kernel-trial-guard.timer 2>&1 | grep -v -E '^$' || true
systemctl enable host-update.timer host-update-reboot.timer host-update-postboot.service 2>&1 | sed 's/^/enabled: /'
systemctl start host-update.timer host-update-reboot.timer
echo
/usr/local/sbin/host-update status
