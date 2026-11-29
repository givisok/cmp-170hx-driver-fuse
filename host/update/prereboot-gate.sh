#!/bin/bash
# Pre-reboot gate for a new z2p kernel. Prints PASS/FAIL per check, exit 1 on any FAIL.
#
#   prereboot-gate.sh <new-kver> [old-kver]        e.g. prereboot-gate.sh 7.0.14-31-z2p-pve 7.0.14-29-z2p-pve
#
# Read-only apart from reports under $WORK (default /root/upgrade-current). Checks that
# compare against reference files skip when the file is absent; to get them, put into $WORK
# before the update:  before-grub-default (copy of /etc/default/grub), before-ct101.cfg
# (pct config 101), repo-cmpunlocker-a100-ss.conf and repo-gen3-boot (the repo's copies of
# host/modprobe.d/cmpunlocker-a100-ss.conf and host/gen3-boot).
# The guard's names come from /etc/kernel-trial-guard.env (see kernel-trial-guard).
set -u
NEW=${1:?new kernel version, e.g. 7.0.14-31-z2p-pve}
OLD=${2:-$(uname -r)}
STOCK=${NEW/-z2p-pve/-pve}
MAJMIN=$(echo "$NEW" | cut -d. -f1,2)
D=${WORK:-/root/upgrade-current}
fail=0
ok()  { printf 'PASS  %s\n' "$*"; }
bad() { printf 'FAIL  %s\n' "$*"; fail=1; }
skip() { printf 'SKIP  %s\n' "$*"; }
have_ref() { [ -s "$D/$1" ] && return 0; skip "$2 (no $D/$1)"; return 1; }

echo "### 1. package and /boot files"
[ "$(dpkg-query -W -f='${Status}' "proxmox-kernel-$NEW" 2>/dev/null)" = "install ok installed" ] \
    && ok "package proxmox-kernel-$NEW installed" || bad "package proxmox-kernel-$NEW not installed cleanly"
for f in "vmlinuz-$NEW" "initrd.img-$NEW" "config-$NEW" "System.map-$NEW"; do
    [ -s "/boot/$f" ] && ok "/boot/$f ($(stat -c %s "/boot/$f") bytes)" || bad "/boot/$f missing"
done

echo "### 2. patched NVIDIA modules for the new kernel"
md="/lib/modules/$NEW/updates/cmpunlocker"
for m in nvidia nvidia-uvm nvidia-modeset nvidia-drm nvidia-peermem cmp_no_bus_reset; do
    if [ ! -f "$md/$m.ko" ]; then bad "$m.ko missing in $md"; continue; fi
    vm=$(modinfo -F vermagic "$md/$m.ko" | awk '{print $1}')
    [ "$vm" = "$NEW" ] && ok "$m.ko vermagic $vm" || bad "$m.ko vermagic '$vm' (want $NEW)"
done
modinfo -k "$NEW" -p nvidia 2>/dev/null | grep -q '^cmp_a100_ss:' && ok "nvidia.ko carries cmp_a100_ss (SS0/SS1 switch)" || bad "nvidia.ko has no cmp_a100_ss parameter"
modinfo -k "$NEW" -p nvidia 2>/dev/null | grep -q '^cmp_lmr:' && ok "nvidia.ko carries cmp_lmr" || bad "nvidia.ko has no cmp_lmr parameter"
res=$(modinfo -k "$NEW" -n nvidia 2>/dev/null)
[ "$res" = "$md/nvidia.ko" ] && ok "modprobe would load $res" || bad "modprobe would load '${res:-nothing}'"
ver=$(modinfo -k "$NEW" -F version nvidia 2>/dev/null)
us=$(grep -m1 '^NVRM version:' /proc/driver/nvidia/version | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
[ "$ver" = "$us" ] && ok "module version $ver == userspace $us" || bad "module version '$ver' != userspace '$us'"
grep -q "updates/cmpunlocker/nvidia.ko:" "/lib/modules/$NEW/modules.dep" && ok "modules.dep lists the cmpunlocker nvidia.ko" || bad "modules.dep does not list the cmpunlocker nvidia.ko"
for f in driver_version card_profile unlock_geometry gpu_inventory; do
    [ -s "$md/$f" ] && ok "side file $f" || bad "side file $f missing"
done

echo "### 3. every module loaded right now exists in the new kernel"
# Module names the way lsmod prints them ('_' for '-'): modules.dep + modules.builtin of $1,
# basename without .ko[.zst], dashes to underscores. Comparing lsmod names against file
# names directly is wrong twice: nvidia_uvm is nvidia-uvm.ko, nf_tables is nf_tables.ko.
modnames() {
    { sed -E 's/:.*$//' "/lib/modules/$1/modules.dep"; cut -f1 "/lib/modules/$1/modules.builtin" 2>/dev/null; } \
        | sed -E 's#.*/##; s/\.ko(\.zst|\.xz|\.gz)?$//' | tr '-' '_' | sort -u
}
NAMES="$D/modnames-$NEW.list"
modnames "$NEW" >"$NAMES"
[ -s "$NAMES" ] && ok "module list of $NEW: $(wc -l <"$NAMES") names (modules + built-in)" || bad "cannot read the module list of $NEW"
missing=0
while read -r m _; do
    grep -q -x -F -- "$m" "$NAMES" || { bad "loaded now, absent in $NEW: $m"; missing=$((missing + 1)); }
done < <(lsmod | awk 'NR>1{print $1,$2}')
[ "$missing" = 0 ] && ok "all $(lsmod | awk 'NR>1' | wc -l) loaded modules are present in $NEW"

echo "### 4. initrd"
lsinitramfs "/boot/initrd.img-$NEW" > "$D/initrd-$NEW.list" 2>/dev/null
[ -s "$D/initrd-$NEW.list" ] && ok "initrd of $NEW lists $(grep -c '\.ko$' "$D/initrd-$NEW.list") modules" || bad "cannot list /boot/initrd.img-$NEW"
[ -e "/boot/initrd.img-$OLD" ] && lsinitramfs "/boot/initrd.img-$OLD" > "$D/initrd-$OLD.list" 2>/dev/null
for p in microcode; do grep -q -i "$p" "$D/initrd-$NEW.list" && ok "initrd has $p" || bad "initrd lacks $p"; done
for m in ahci sd_mod ext4 dm_mod nvme_core nvme; do
    grep -q -E "/$m\.ko" "$D/initrd-$NEW.list" && ok "initrd has $m.ko" || skip "initrd: no $m.ko (fine when built into the kernel)"
done
if [ -s "$D/initrd-$OLD.list" ]; then
    gone=""
    for f in $(comm -23 <(grep -E '\.ko$' "$D/initrd-$OLD.list" | sed -E 's#.*/##' | sort -u) \
                          <(grep -E '\.ko$' "$D/initrd-$NEW.list" | sed -E 's#.*/##' | sort -u)); do
        # fine when the module moved from the initrd into the kernel itself
        grep -q -x -F -- "$(echo "${f%.ko}" | tr '-' '_')" "$NAMES" && { echo "info  $f is built into $NEW now"; continue; }
        gone="$gone $f"
    done
    [ -z "$gone" ] && ok "initrd module set: nothing from $OLD is missing in $NEW" || bad "in the $OLD initrd but not in $NEW: $gone"
else skip "initrd comparison with $OLD (no list)"; fi

echo "### 5. kernel config, $OLD -> $NEW"
if [ ! -e "/boot/config-$OLD" ]; then skip "no /boot/config-$OLD"
elif diff "/boot/config-$OLD" "/boot/config-$NEW" > "$D/config-$OLD-vs-$NEW.diff"; then ok "config identical"
else
    ok "config differs in $(grep -c '^<' "$D/config-$OLD-vs-$NEW.diff") options - read the diff:"
    grep -E '^[<>]' "$D/config-$OLD-vs-$NEW.diff" | head -40
fi

echo "### 6. boot loader"
first=$(awk '/^menuentry .Proxmox VE GNU\/Linux. --class/,/^\}/' /boot/grub/grub.cfg | grep -m1 -o 'vmlinuz-[^ ]*')
[ "$first" = "vmlinuz-$NEW" ] && ok "GRUB default entry boots $first" || bad "GRUB default entry boots '$first'"
grep -q "vmlinuz-$OLD" /boot/grub/grub.cfg && ok "fallback $OLD is in the menu" || bad "fallback $OLD is NOT in the menu"
[ -e "/boot/.trial-hidden/vmlinuz-$STOCK" ] && bad "stock $STOCK still hidden in /boot/.trial-hidden (bring it back, or leave it hidden on purpose)" || ok "stock $STOCK is not hidden"
grub-editenv list | grep -q '^saved_entry=0$' && ok "grubenv saved_entry=0 (first entry)" || bad "grubenv: $(grub-editenv list | paste -sd' ')"
grep -m1 "linux.*vmlinuz-$NEW" /boot/grub/grub.cfg | grep -q "pci=realloc" && ok "trial entry keeps pci=realloc" || bad "trial entry lost pci=realloc"
if have_ref before-grub-default "/etc/default/grub unchanged"; then
    cmp -s /etc/default/grub "$D/before-grub-default" && ok "/etc/default/grub unchanged" || bad "/etc/default/grub changed"
fi

echo "### 7. trial guard"
[ -x /usr/local/sbin/kernel-trial-guard ] && bash -n /usr/local/sbin/kernel-trial-guard && ok "kernel-trial-guard syntax ok" || bad "kernel-trial-guard missing or broken"
[ -r /etc/kernel-trial-guard.env ] && ok "config: $(tr '\n' ' ' < /etc/kernel-trial-guard.env)" || bad "/etc/kernel-trial-guard.env missing"
[ "$(systemctl is-enabled kernel-trial-guard.timer 2>/dev/null)" = "enabled" ] && ok "kernel-trial-guard.timer enabled (starts at boot, fires OnBootSec=20min after it)" || bad "kernel-trial-guard.timer not enabled"
[ "$(systemctl is-active kernel-trial-guard.timer 2>/dev/null)" = "active" ] && echo "info  kernel-trial-guard.timer is active already (it may elapse at once on this boot: OnBootSec is past - the guard then just logs 'not the trial kernel')"
mark=$( . /etc/kernel-trial-guard.env 2>/dev/null; echo "${MARK:-}" )
[ -n "$mark" ] && [ -e "$mark" ] && bad "confirm marker $mark already present (stale) - remove it before the trial" || ok "no confirm marker yet"

echo "### 8. package database"
apt-get check >/dev/null 2>&1 && ok "apt-get check clean" || bad "apt-get check reports problems"
[ -z "$(dpkg --audit)" ] && ok "dpkg --audit empty" || bad "dpkg --audit: $(dpkg --audit | head -3 | tr '\n' ' ')"
dpkg-query -W -f='${Status}\n' "proxmox-kernel-$MAJMIN-build-deps" 2>/dev/null | grep -q ' installed' \
    && bad "proxmox-kernel-$MAJMIN-build-deps still installed (conflicts with the z2p headers; apt would offer to remove them)" \
    || ok "build-deps metapackage not installed"

echo "### 9. driver options and containers"
grep -q '^options nvidia cmp_a100_ss=1 cmp_lmr=0x28b' /etc/modprobe.d/cmpunlocker-a100-ss.conf && ok "modprobe.d: options nvidia cmp_a100_ss=1 cmp_lmr=0x28b" || bad "modprobe.d: SS0/SS1 + LMR options line missing or changed"
if have_ref repo-cmpunlocker-a100-ss.conf "cmpunlocker-a100-ss.conf == repo"; then
    cmp -s /etc/modprobe.d/cmpunlocker-a100-ss.conf "$D/repo-cmpunlocker-a100-ss.conf" && ok "cmpunlocker-a100-ss.conf == repo" || bad "cmpunlocker-a100-ss.conf differs from the repo copy"
fi
if have_ref repo-gen3-boot "gen3-boot == repo"; then
    cmp -s /usr/local/sbin/gen3-boot "$D/repo-gen3-boot" && ok "gen3-boot == repo" || bad "gen3-boot differs from the repo copy"
fi
for c in 101 102; do pct config "$c" | grep -q '^onboot: 1' && ok "CT$c onboot=1" || bad "CT$c has no onboot=1"; done
if have_ref before-ct101.cfg "CT101 config unchanged"; then
    if diff <(pct config 101 | grep -v -E '^(digest|description):') <(grep -v -E '^(digest|description):' "$D/before-ct101.cfg") > "$D/ct101-config.diff"; then ok "CT101 config unchanged"
    else bad "CT101 config differs:"; head -8 "$D/ct101-config.diff"; fi
fi
systemctl is-enabled nvidia-persistenced.service gen3.service cmpunlocker-modules.timer 2>/dev/null | grep -q -v '^enabled$' \
    && bad "a boot unit is disabled: $(systemctl is-enabled nvidia-persistenced.service gen3.service cmpunlocker-modules.timer 2>/dev/null | paste -sd' ')" \
    || ok "nvidia-persistenced, gen3, cmpunlocker-modules.timer enabled"

echo
[ "$fail" = 0 ] && echo "GATE: ALL PASS" || echo "GATE: FAILURES PRESENT"
exit "$fail"
