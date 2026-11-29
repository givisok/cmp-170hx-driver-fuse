#!/bin/bash
# First actions once the trial kernel is back and SSH answers: write the confirm marker
# (stops kernel-trial-guard), save this boot's logs, print the state report.
#
#   postboot-confirm.sh <new-kver>       names/paths: /etc/kernel-trial-guard.env, $WORK
NEW=${1:?new kernel version, e.g. 7.0.14-31-z2p-pve}
[ -r /etc/kernel-trial-guard.env ] && . /etc/kernel-trial-guard.env
D=${WORK:-/root/upgrade-current}
MARK=${MARK:-$D/kernel-confirmed}
r=$(uname -r)
if [ "$r" != "$NEW" ]; then
    echo "running '$r', not the trial kernel '$NEW' - marker NOT written"
    exit 1
fi
echo "$r ok $(date -u +%FT%TZ) (SSH answered, operator on the host)" >"$MARK"
journalctl -b -k --no-pager >"$D/after-kernel-boot.log"
journalctl -b --no-pager >"$D/after-journal-full.log"
cp /var/log/gen3.log "$D/after-gen3.log"
echo "confirm marker written: $(cat "$MARK")"
echo "guard timer: $(systemctl is-active kernel-trial-guard.timer) / fires at: $(systemctl show kernel-trial-guard.timer -p NextElapseUSecMonotonic --value) (monotonic)"
echo
bash "$D/postboot-check.sh"
