#!/bin/bash
# install.sh - put the update kit on this host. Run it ON THE HOST as root from the directory
# that holds the files of cmp-170hx-driver-fuse host/update/ (a clone or a copied directory).
# Idempotent: re-run it after every change; a changed file is installed, a backup of the old
# one goes to /var/lib/host-update/backup/<stamp>/.
#   install.sh --dry-run     print what would be done
#   install.sh --no-timers   install everything and leave the two timers as they are. The default
#                            enables and starts host-update.timer and host-update-reboot.timer;
#                            --no-timers is for a host where kernel updates are paused by hand
#
# Besides the kit itself the installer ships three things from the directories next to this one.
# A lone copy of host/update/ skips what is not there and says so.
#   kernel/9901-*.patch and kernel/9902-*-128g.patch
#       -> /usr/local/lib/host-update/kernel-patches/: the two patches the built kernel is made
#          of, the BAR1 quirk at 128 GB. The engine copies them over whatever lies in the
#          pve-kernel tree and checks the 128 GB constant in the tree it is about to compile.
#   host/nvidia-load-hook and host/modprobe.d/cmp-nvidia-load.conf
#       -> /usr/local/sbin and /etc/modprobe.d: the conditional module load, the P2P keys on a
#          *z2p128g* kernel only. The running driver is not touched by it.
#   cmpunlocker/driver/build.sh, cmpunlocker/driver/patches/0016-p2p-caps-force.patch and
#   cmpunlocker/common/constants.yaml
#       -> the module tree cmpunlocker-kernel-modules builds from ($CMPUNLOCKER_REPO, default
#          /root/cmpunlocker-0.5): with them a built nvidia.ko carries cmp_p2p. Modules that
#          are built already stay as they are.
#
# Undo (everything the kit adds):
#   systemctl disable --now host-update.timer host-update-reboot.timer host-update-postboot.service kernel-trial-guard.timer
#   rm -f /etc/systemd/system/host-update*.service /etc/systemd/system/host-update*.timer \
#         /etc/systemd/system/kernel-trial-guard.service /etc/systemd/system/kernel-trial-guard.timer \
#         /etc/apt/apt.conf.d/99-host-update /etc/kernel-trial-guard.env \
#         /usr/local/sbin/host-update /usr/local/sbin/prereboot-gate.sh /usr/local/sbin/kernel-trial-guard \
#         /etc/update-motd.d/90-host-update
#   rm -rf /usr/local/lib/host-update
#   systemctl daemon-reload
#   (nvidia-load-hook, its modprobe.d file and the module tree were there before this installer
#    shipped them; what it replaced is in /var/lib/host-update/backup/<stamp>/)
set -euo pipefail

SRC=$(cd "$(dirname "$(readlink -f "$0")")" && pwd)
REPO=$(cd "$SRC/../.." 2>/dev/null && pwd || true)
DRY=0
NO_TIMERS=0
for a in "$@"; do
    case "$a" in
        --dry-run) DRY=1 ;;
        --no-timers) NO_TIMERS=1 ;;
        -h|--help) sed -n '2,/^set -euo/p' "$0" | sed '$d; s/^# \{0,1\}//'; exit 0 ;;
        *) echo "unknown argument: $a (--dry-run, --no-timers)" >&2; exit 2 ;;
    esac
done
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
inst_keep() {   # inst_keep <src> <dst>: a file that is already there keeps its mode
    local m
    m=$(stat -c %a "$2" 2>/dev/null) || m=0644
    inst "$1" "$2" "$m"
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

# the kernel patches of the kit: what the engine builds the twin from
KPATCH=/usr/local/lib/host-update/kernel-patches
KP9901=$(ls -1 "$REPO"/kernel/9901-*.patch 2>/dev/null | head -1) || KP9901=""
KP9902=$(ls -1 "$REPO"/kernel/9902-*-128g.patch 2>/dev/null | head -1) || KP9902=""
if [ -n "$KP9901" ] && [ -n "$KP9902" ]; then
    # the engine stops on the same line after preparing the tree; here it keeps a wrong file out of the kit
    grep -q 'CMP170HX_CFG_VALUE[[:space:]]*0x8000000B' "$KP9902" \
        || { echo "$(basename "$KP9902") is not the 128 GB variant (no CMP170HX_CFG_VALUE 0x8000000B in it) - not installing" >&2; exit 1; }
    [ "$DRY" = 1 ] || mkdir -p "$KPATCH"
    inst "$KP9901" "$KPATCH/$(basename "$KP9901")" 0644
    inst "$KP9902" "$KPATCH/$(basename "$KP9902")" 0644
    for old in "$KPATCH"/9902-*.patch; do     # a 32 GB variant of an earlier kit would be taken as well
        [ -e "$old" ] || continue
        [ "$old" != "$KPATCH/$(basename "$KP9902")" ] || continue
        say "remove     $old (not the 128 GB variant)"
        if [ "$DRY" != 1 ]; then mkdir -p "$BACKUP"; cp -a "$old" "$BACKUP/"; rm -f "$old"; fi
    done
else
    echo "WARN: no kernel/9901-*.patch + kernel/9902-*-128g.patch next to the kit ($REPO/kernel) - the kernel patches not shipped"
    ls -1 "$KPATCH" 2>/dev/null || echo "WARN: $KPATCH does not exist: host-update cannot build a kernel until the patches are there"
fi

# the conditional module load: P2P keys on a *z2p128g* kernel only
if [ -s "$SRC/../nvidia-load-hook" ] && [ -s "$SRC/../modprobe.d/cmp-nvidia-load.conf" ]; then
    bash -n "$SRC/../nvidia-load-hook"
    inst "$SRC/../nvidia-load-hook"                 /usr/local/sbin/nvidia-load-hook         0755
    inst "$SRC/../modprobe.d/cmp-nvidia-load.conf"  /etc/modprobe.d/cmp-nvidia-load.conf    0644
    say "note: a changed load hook is used from the next module load; a changed modprobe.d file reaches the initrds with: update-initramfs -u -k all"
else
    echo "WARN: no host/nvidia-load-hook next to the kit - not installed (a *z2p128g* kernel comes up without P2P without it)"
fi

# patch 0016 into the module tree of cmpunlocker-kernel-modules
MTREE=${CMPUNLOCKER_REPO:-/root/cmpunlocker-0.5}
if [ -d "$MTREE/driver" ] && [ -s "$REPO/cmpunlocker/driver/build.sh" ]; then
    inst_keep "$REPO/cmpunlocker/driver/build.sh"                          "$MTREE/driver/build.sh"
    inst_keep "$REPO/cmpunlocker/driver/patches/0016-p2p-caps-force.patch"  "$MTREE/driver/patches/0016-p2p-caps-force.patch"
    inst_keep "$REPO/cmpunlocker/common/constants.yaml"                     "$MTREE/common/constants.yaml"
elif [ ! -d "$MTREE/driver" ]; then
    echo "WARN: no module tree at $MTREE - cmpunlocker-kernel-modules builds from somewhere else (CMPUNLOCKER_REPO); patch 0016 not shipped there"
else
    echo "WARN: no cmpunlocker/ next to the kit ($REPO/cmpunlocker) - patch 0016 not shipped to $MTREE (a built nvidia.ko has no cmp_p2p)"
fi

# the health probe runs inside CT 101
if pct status 101 2>/dev/null | grep -q '^status: running'; then
    if [ "$DRY" = 1 ]; then echo "push       vllm-health.sh -> CT 101:/root/vllm-health.sh"
    else pct push 101 "$SRC/vllm-health.sh" /root/vllm-health.sh; pct exec 101 -- chmod 755 /root/vllm-health.sh; echo "pushed     CT 101:/root/vllm-health.sh"; fi
else echo "WARN: CT 101 is not running - vllm-health.sh not pushed (the next install run will do it)"; fi

if [ "$DRY" = 1 ]; then
    if [ "$NO_TIMERS" = 1 ]; then echo "DRY: systemctl daemon-reload; enable host-update-postboot.service; the two timers stay as they are (--no-timers)"
    else echo "DRY: systemctl daemon-reload; enable host-update.timer host-update-reboot.timer host-update-postboot.service; start the two timers"; fi
    exit 0
fi
systemctl daemon-reload
systemd-analyze verify /etc/systemd/system/host-update.service /etc/systemd/system/host-update.timer \
    /etc/systemd/system/host-update-reboot.service /etc/systemd/system/host-update-reboot.timer \
    /etc/systemd/system/host-update-postboot.service /etc/systemd/system/kernel-trial-guard.service \
    /etc/systemd/system/kernel-trial-guard.timer 2>&1 | grep -v -E '^$' || true
systemctl enable host-update-postboot.service 2>&1 | sed 's/^/enabled: /'
if [ "$NO_TIMERS" = 1 ]; then
    echo "timers left as they are (--no-timers): host-update.timer $(systemctl is-enabled host-update.timer 2>/dev/null || true), host-update-reboot.timer $(systemctl is-enabled host-update-reboot.timer 2>/dev/null || true)"
else
    systemctl enable host-update.timer host-update-reboot.timer 2>&1 | sed 's/^/enabled: /'
    systemctl start host-update.timer host-update-reboot.timer
fi
echo
/usr/local/sbin/host-update status
