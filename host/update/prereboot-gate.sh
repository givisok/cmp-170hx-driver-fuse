#!/bin/bash
# Pre-reboot gate for a new kernel of the family (-z2p128g since 2026-12-20: 128 GB BAR1 quirk and
# P2P; the older -z2p twins carry the 32 GB quirk). Prints PASS/FAIL per check, exit 1 on any FAIL.
#
#   prereboot-gate.sh <new-kver> [old-kver]        e.g. prereboot-gate.sh 7.0.14-36-z2p128g-pve 7.0.14-32-z2p128g-pve
#
# Read-only apart from reports under $WORK (default /root/upgrade-current). Checks that
# compare against reference files skip when the file is absent; to get them, put into $WORK
# before the update:  before-grub-default (copy of /etc/default/grub), before-ct101.cfg
# (pct config 101), repo-cmpunlocker-a100-ss.conf and repo-gen3-boot (the repo's copies of
# host/modprobe.d/cmpunlocker-a100-ss.conf and host/gen3-boot).
# The guard's names come from /etc/kernel-trial-guard.env (see kernel-trial-guard).
# GATE_SKIP_GUARD=1 skips section 7 - for checking the kernel that is already running.
# INITRD_MAY_GO (space-separated module names, default "sata_inic162x"): drivers the kernel source
# may lose - see section 4. An empty value lets nothing go.
# HOST_UPDATE_BOOT / HOST_UPDATE_LIBMOD / HOST_UPDATE_ETC / HOST_UPDATE_SYSFS / HOST_UPDATE_PROC_DRIVER_NVIDIA
# relocate the host paths; they exist for the offline test harness only.
set -u
NEW=${1:?new kernel version, e.g. 7.0.14-36-z2p128g-pve}
OLD=${2:-$(uname -r)}
STOCK=${NEW/-z2p128g-pve/-pve}
STOCK=${STOCK/-z2p-pve/-pve}
P2P=0; case "$NEW" in *-z2p128g-pve) P2P=1 ;; esac      # on such a kernel P2P must be complete: module, hook, parameters
MAJMIN=$(echo "$NEW" | cut -d. -f1,2)
BOOT=${HOST_UPDATE_BOOT:-/boot}
LIBMOD=${HOST_UPDATE_LIBMOD:-/lib/modules}
ETC=${HOST_UPDATE_ETC:-/etc}
NVIDIA_VERSION_FILE=${HOST_UPDATE_PROC_DRIVER_NVIDIA:-${HOST_UPDATE_PROC:-/proc}/driver/nvidia/version}
GUARD_TIMER=${GUARD_TIMER:-kernel-trial-guard.timer}
GUARD_BIN=${HOST_UPDATE_GUARD_BIN:-/usr/local/sbin/kernel-trial-guard}
HOOK_BIN=${HOST_UPDATE_HOOK_BIN:-/usr/local/sbin/nvidia-load-hook}
HOOK_CONF=cmp-nvidia-load.conf          # in $ETC/modprobe.d: hands the load of nvidia to the hook
D=${WORK:-/root/upgrade-current}
fail=0
ok()  { printf 'PASS  %s\n' "$*"; }
bad() { printf 'FAIL  %s\n' "$*"; fail=1; }
skip() { printf 'SKIP  %s\n' "$*"; }
have_ref() { [ -s "$D/$1" ] && return 0; skip "$2 (no $D/$1)"; return 1; }

echo "### 1. package and boot files"
[ "$(dpkg-query -W -f='${Status}' "proxmox-kernel-$NEW" 2>/dev/null)" = "install ok installed" ] \
    && ok "package proxmox-kernel-$NEW installed" || bad "package proxmox-kernel-$NEW not installed cleanly"
for f in "vmlinuz-$NEW" "initrd.img-$NEW" "config-$NEW" "System.map-$NEW"; do
    [ -s "$BOOT/$f" ] && ok "$BOOT/$f ($(stat -c %s "$BOOT/$f") bytes)" || bad "$BOOT/$f missing"
done
if [ -s "$BOOT/System.map-$NEW" ]; then
    n=$(grep -c "quirk_nvidia_cmp170hx_bar1" "$BOOT/System.map-$NEW")
    [ "${n:-0}" -ge 1 ] && ok "the BAR1 REBAR quirk (patch 9902) is compiled into $NEW" \
        || bad "quirk_nvidia_cmp170hx_bar1 not in System.map-$NEW: patch 9902 is not in this kernel"
fi

echo "### 2. patched NVIDIA modules for the new kernel"
md="$LIBMOD/$NEW/updates/cmpunlocker"
for m in nvidia nvidia-uvm nvidia-modeset nvidia-drm nvidia-peermem cmp_no_bus_reset; do
    if [ ! -f "$md/$m.ko" ]; then bad "$m.ko missing in $md"; continue; fi
    vm=$(modinfo -F vermagic "$md/$m.ko" | awk '{print $1}')
    [ "$vm" = "$NEW" ] && ok "$m.ko vermagic $vm" || bad "$m.ko vermagic '$vm' (want $NEW)"
done
# every check that looks at a command's output captures it first: under pipefail a writer that
# dies of SIGPIPE behind "grep -q" turns a passing check into a failure (seen on the host)
nparams=$(modinfo -k "$NEW" -p nvidia 2>/dev/null) || nparams=""
[[ $nparams == *"cmp_a100_ss:"* ]] && ok "nvidia.ko carries cmp_a100_ss (SS0/SS1 switch)" || bad "nvidia.ko has no cmp_a100_ss parameter"
[[ $nparams == *"cmp_lmr:"* ]] && ok "nvidia.ko carries cmp_lmr" || bad "nvidia.ko has no cmp_lmr parameter"
if [ "$P2P" = 1 ]; then
    [[ $nparams == *"cmp_p2p:"* ]] && ok "nvidia.ko carries cmp_p2p (patch 0016 of the module tree)" \
        || bad "nvidia.ko has no cmp_p2p parameter: $NEW is a 128 GB kernel and would come up without P2P - put patch 0016 into the module tree and build its modules again"
fi
res=$(modinfo -k "$NEW" -n nvidia 2>/dev/null)
[ "$res" = "$md/nvidia.ko" ] && ok "modprobe would load $res" || bad "modprobe would load '${res:-nothing}'"
ver=$(modinfo -k "$NEW" -F version nvidia 2>/dev/null)
us=$(grep -m1 '^NVRM version:' "$NVIDIA_VERSION_FILE" 2>/dev/null | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+' | head -1)
[ "$ver" = "$us" ] && ok "module version $ver == userspace $us" || bad "module version '$ver' != userspace '$us'"
grep -q "updates/cmpunlocker/nvidia.ko:" "$LIBMOD/$NEW/modules.dep" && ok "modules.dep lists the cmpunlocker nvidia.ko" || bad "modules.dep does not list the cmpunlocker nvidia.ko"
for f in driver_version card_profile unlock_geometry gpu_inventory; do
    [ -s "$md/$f" ] && ok "side file $f" || bad "side file $f missing"
done

echo "### 3. every module loaded right now exists in the new kernel"
# Module names the way lsmod prints them ('_' for '-'): modules.dep + modules.builtin of $1,
# basename without .ko[.zst], dashes to underscores. Comparing lsmod names against file
# names directly is wrong twice: nvidia_uvm is nvidia-uvm.ko, nf_tables is nf_tables.ko.
modnames() {
    { sed -E 's/:.*$//' "$LIBMOD/$1/modules.dep"; cut -f1 "$LIBMOD/$1/modules.builtin" 2>/dev/null; } \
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
SYS=${HOST_UPDATE_SYSFS:-/sys}
# Drivers the kernel source may lose without this box noticing. Since pve-kernel 7.0.14-34 the source
# stands on an Ubuntu tree without the Initio SATA driver (Ubuntu-7.0.0-51.51 and later): a twin of
# every later release has no sata_inic162x.ko, exactly like the stock kernel of that release, and
# from 2026-12-11 to 12-20 the gate stopped every twin on that one line. A module is let go only
# when no device on the PCI bus matches an alias of the module as the OLD kernel's tree carries it.
INITRD_MAY_GO=${INITRD_MAY_GO-sata_inic162x}
may_go() {          # may driver $1 (a module name) be absent from $NEW? Prints the reason; 0 = yes
    local m=$1 al a d ma
    case " $INITRD_MAY_GO " in *" $m "*) ;; *) echo "not in INITRD_MAY_GO (${INITRD_MAY_GO:-empty})"; return 1 ;; esac
    al=$(modinfo -k "$OLD" -F alias "$m" 2>/dev/null) || al=""
    [ -n "$al" ] || { echo "INITRD_MAY_GO names it, but the tree of $OLD does not tell its aliases"; return 1; }
    for a in $al; do
        case $a in pci:*) ;; *) echo "INITRD_MAY_GO names it, but it binds devices of other buses too ($a)"; return 1 ;; esac
    done
    for d in "$SYS"/bus/pci/devices/*; do
        [ -r "$d/modalias" ] || continue
        read -r ma <"$d/modalias"
        for a in $al; do
            # shellcheck disable=SC2254   # the alias is the pattern
            case "$ma" in $a) echo "INITRD_MAY_GO names it, but device $(basename "$d") needs it ($ma)"; return 1 ;; esac
        done
    done
    echo "the kernel source of $NEW no longer carries it, and no device on the PCI bus needs it (its aliases in the tree of $OLD against every PCI device)"
}
lsinitramfs "$BOOT/initrd.img-$NEW" > "$D/initrd-$NEW.list" 2>/dev/null
[ -s "$D/initrd-$NEW.list" ] && ok "initrd of $NEW lists $(grep -c '\.ko$' "$D/initrd-$NEW.list") modules" || bad "cannot list $BOOT/initrd.img-$NEW"
[ -e "$BOOT/initrd.img-$OLD" ] && lsinitramfs "$BOOT/initrd.img-$OLD" > "$D/initrd-$OLD.list" 2>/dev/null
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
        # fine too when the kernel source no longer carries the driver and no device on the bus needs it
        why=$(may_go "${f%.ko}") && { echo "info  $f: $why"; continue; }
        echo "info  $f: $why"
        gone="$gone $f"
    done
    [ -z "$gone" ] && ok "initrd module set: nothing from $OLD is missing in $NEW" || bad "in the $OLD initrd but not in $NEW: $gone"
else skip "initrd comparison with $OLD (no list)"; fi

echo "### 5. kernel config, $OLD -> $NEW"
if [ ! -e "$BOOT/config-$OLD" ]; then skip "no $BOOT/config-$OLD"
elif diff "$BOOT/config-$OLD" "$BOOT/config-$NEW" > "$D/config-$OLD-vs-$NEW.diff"; then ok "config identical"
else
    ok "config differs in $(grep -c '^<' "$D/config-$OLD-vs-$NEW.diff") options - read the diff:"
    grep -E '^[<>]' "$D/config-$OLD-vs-$NEW.diff" | head -40
fi

echo "### 6. boot loader"
grub_cfg="$BOOT/grub/grub.cfg"
first=$(awk '/^menuentry .Proxmox VE GNU\/Linux. --class/,/^\}/ { if (match($0, /vmlinuz-[^ ]*/)) { print substr($0, RSTART, RLENGTH); exit } }' "$grub_cfg" 2>/dev/null)
[ "$first" = "vmlinuz-$NEW" ] && ok "GRUB default entry boots $first" || bad "GRUB default entry boots '${first:-nothing}'"
if [ -r "$ETC/default/grub" ] && grep -q '^GRUB_TOP_LEVEL=' "$ETC/default/grub"; then
    bad "/etc/default/grub pins GRUB_TOP_LEVEL=$(sed -n 's/^GRUB_TOP_LEVEL=//p' "$ETC/default/grub" | sed -e 's/^"//' -e 's/"$//' | head -1): the first menu entry is that kernel whatever is installed - take the pin out (the engine keeps a 32 GB -z2p kernel out of the menu itself)"
fi
grep -q "vmlinuz-$OLD" "$grub_cfg" 2>/dev/null && ok "fallback $OLD is in the menu" || bad "fallback $OLD is NOT in the menu"
genv=$(grub-editenv list 2>/dev/null) || genv=""
[[ $genv == *"saved_entry=0"* ]] && ok "grubenv saved_entry=0 (first entry)" || bad "grubenv: $(printf '%s' "$genv" | tr '\n' ' ')"
linuxline=$(grep -m1 "linux.*vmlinuz-$NEW" "$grub_cfg" 2>/dev/null) || linuxline=""
[[ $linuxline == *"pci=realloc"* ]] && ok "trial entry keeps pci=realloc" || bad "trial entry lost pci=realloc"
if [ -e "$BOOT/.trial-hidden/vmlinuz-$STOCK" ]; then
    if [ -f "$LIBMOD/$STOCK/updates/cmpunlocker/nvidia.ko" ]; then bad "stock $STOCK is hidden although it has cmpunlocker modules - bring it back into the menu"
    else echo "info  stock $STOCK is out of the menu: it has no cmpunlocker modules (host-update leaves such a fallback hidden)"; fi
else ok "stock $STOCK is in the menu"
fi
if have_ref before-grub-default "/etc/default/grub unchanged"; then
    cmp -s "$ETC/default/grub" "$D/before-grub-default" && ok "/etc/default/grub unchanged" || bad "/etc/default/grub changed"
fi

echo "### 7. trial guard"
if [ "${GATE_SKIP_GUARD:-0}" = 1 ]; then echo "SKIP  trial guard (GATE_SKIP_GUARD=1)"
else
[ -x "$GUARD_BIN" ] && bash -n "$GUARD_BIN" && ok "kernel-trial-guard syntax ok" || bad "kernel-trial-guard missing or broken"
[ -r "$ETC/kernel-trial-guard.env" ] && ok "config: $(tr '\n' ' ' < "$ETC/kernel-trial-guard.env" | cut -c1-200)" || bad "$ETC/kernel-trial-guard.env missing"
[ "$(systemctl is-enabled "$GUARD_TIMER" 2>/dev/null)" = "enabled" ] && ok "$GUARD_TIMER enabled (starts at boot, fires OnBootSec=20min after it)" || bad "$GUARD_TIMER not enabled"
[ "$(systemctl is-active "$GUARD_TIMER" 2>/dev/null)" = "active" ] && echo "info  $GUARD_TIMER is active already (it may elapse at once on this boot: OnBootSec is past - the guard then just logs 'not the trial kernel')"
mark=$( . "$ETC/kernel-trial-guard.env" 2>/dev/null; echo "${MARK:-}" )
[ -n "$mark" ] && [ -e "$mark" ] && bad "confirm marker $mark already present (stale) - remove it before the trial" || ok "no confirm marker yet"
fi

echo "### 8. package database"
apt-get check >/dev/null 2>&1 && ok "apt-get check clean" || bad "apt-get check reports problems"
audit=$(dpkg --audit 2>/dev/null) || audit=""
[ -z "$audit" ] && ok "dpkg --audit empty" || bad "dpkg --audit: $(printf '%s' "$audit" | head -3 | tr '\n' ' ')"
bd=$(dpkg-query -W -f='${Status}' "proxmox-kernel-$MAJMIN-build-deps" 2>/dev/null) || bd=""
if [[ $bd == *" installed" ]]; then bad "proxmox-kernel-$MAJMIN-build-deps still installed (conflicts with the z2p headers; apt would offer to remove them)"
else ok "build-deps metapackage not installed"; fi

echo "### 9. driver options and containers"
if [ -s "$ETC/modprobe.d/$HOOK_CONF" ]; then
    # since 2026-12-20 the parameters come from the load hook: P2P keys on a *z2p128g* kernel only
    grep -q '^install nvidia /usr/local/sbin/nvidia-load-hook' "$ETC/modprobe.d/$HOOK_CONF" \
        && ok "modprobe.d: nvidia is loaded through /usr/local/sbin/nvidia-load-hook" || bad "modprobe.d: $HOOK_CONF does not hand nvidia to /usr/local/sbin/nvidia-load-hook"
    if [ -x "$HOOK_BIN" ] && bash -n "$HOOK_BIN"; then ok "nvidia-load-hook syntax ok"; else bad "nvidia-load-hook missing or broken ($HOOK_BIN)"; fi
    if grep -q 'z2p128g' "$HOOK_BIN" 2>/dev/null && grep -q 'cmp_p2p=1' "$HOOK_BIN" 2>/dev/null && grep -q 'RMForceStaticBar1=1' "$HOOK_BIN" 2>/dev/null; then
        ok "nvidia-load-hook: P2P keys for a *z2p128g* kernel, and for that one only"
    else bad "nvidia-load-hook does not carry the P2P branch (z2p128g, cmp_p2p=1, RMForceStaticBar1=1)"; fi
    hook_params=$("$HOOK_BIN" --print "$NEW" 2>/dev/null) || hook_params=""
    if [ -n "$hook_params" ]; then
        [[ $hook_params == *"cmp_a100_ss=1 cmp_lmr=0x28b"* ]] && ok "nvidia-load-hook gives cmp_a100_ss=1 cmp_lmr=0x28b on every kernel" || bad "nvidia-load-hook: cmp_a100_ss=1 cmp_lmr=0x28b not on every kernel"
        if [ "$P2P" = 1 ]; then
            [[ $hook_params == *"cmp_p2p=1"* && $hook_params == *"RMForceStaticBar1=1"* ]] && ok "nvidia-load-hook would load nvidia.ko of $NEW with P2P" \
                || bad "nvidia-load-hook would load $NEW without P2P: its nvidia.ko has no cmp_p2p (patch 0016 missing from the module tree)"
        fi
    else skip "nvidia-load-hook --print (an older hook: the text checks above stand)"; fi
else
    grep -q '^options nvidia cmp_a100_ss=1 cmp_lmr=0x28b' "$ETC/modprobe.d/cmpunlocker-a100-ss.conf" && ok "modprobe.d: options nvidia cmp_a100_ss=1 cmp_lmr=0x28b" || bad "modprobe.d: SS0/SS1 + LMR options line missing or changed"
    [ "$P2P" = 1 ] && bad "$NEW is a 128 GB kernel, but $ETC/modprobe.d/$HOOK_CONF (the load hook) is not installed: P2P would be off after the boot"
fi
if have_ref repo-cmpunlocker-a100-ss.conf "cmpunlocker-a100-ss.conf == repo"; then
    cmp -s "$ETC/modprobe.d/cmpunlocker-a100-ss.conf" "$D/repo-cmpunlocker-a100-ss.conf" && ok "cmpunlocker-a100-ss.conf == repo" || bad "cmpunlocker-a100-ss.conf differs from the repo copy"
fi
if have_ref repo-gen3-boot "gen3-boot == repo"; then
    cmp -s /usr/local/sbin/gen3-boot "$D/repo-gen3-boot" && ok "gen3-boot == repo" || bad "gen3-boot differs from the repo copy"
fi
for c in 101 102; do
    cfg=$(pct config "$c" 2>/dev/null) || cfg=""
    [[ $cfg == *"onboot: 1"* ]] && ok "CT$c onboot=1" || bad "CT$c has no onboot=1"
done
if have_ref before-ct101.cfg "CT101 config unchanged"; then
    if diff <(pct config 101 | grep -v -E '^(digest|description):') <(grep -v -E '^(digest|description):' "$D/before-ct101.cfg") > "$D/ct101-config.diff"; then ok "CT101 config unchanged"
    else bad "CT101 config differs:"; head -8 "$D/ct101-config.diff"; fi
fi
units=$(systemctl is-enabled nvidia-persistenced.service gen3.service cmpunlocker-modules.timer 2>/dev/null) || units=""
disabled=$(printf '%s\n' "$units" | grep -v -x 'enabled' | tr '\n' ' ') || true
[ -z "$disabled" ] && ok "nvidia-persistenced, gen3, cmpunlocker-modules.timer enabled" || bad "a boot unit is disabled: $disabled"

echo
[ "$fail" = 0 ] && echo "GATE: ALL PASS" || echo "GATE: FAILURES PRESENT"
exit "$fail"
