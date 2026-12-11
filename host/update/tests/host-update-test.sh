#!/bin/bash
# Offline tests for host-update, prereboot-gate.sh and kernel-trial-guard on a fake host:
# a fake /boot, /lib/modules, /etc, /sys, /proc and stubs on PATH for every host command
# (dpkg, apt-get, systemctl, update-grub, pct, nvidia-smi, uname, ...). Nothing here touches
# the real host: the real tools in use are only the harmless ones (bash, coreutils, awk,
# grep, flock, python3).
#
#   bash tests/host-update-test.sh [name-filter]      KEEP=1 keeps the scenario trees in /tmp
set -uo pipefail

KIT=$(cd "$(dirname "$(readlink -f "$0")")/.." && pwd)
ORIG_PATH=$PATH
BASE=$(mktemp -d /tmp/host-update-test.XXXXXX)
[ "${KEEP:-0}" = 1 ] || trap 'rm -rf "$BASE"' EXIT
PASS=0
FAIL=0
FILTER=${1:-}
T=""

ok()  { echo "    PASS  $*"; PASS=$((PASS + 1)); }
bad() { echo "    FAIL  $*"; FAIL=$((FAIL + 1)); }
assert_eq() { [ "$2" = "$3" ] && ok "$1 = '$2'" || bad "$1: expected '$2', got '$3'"; }
assert_has() { case "$2" in *"$3"*) ok "$1 contains '$3'" ;; *) bad "$1: expected to contain '$3'" ;; esac; }
assert_file() { [ -e "$2" ] && ok "$1 exists" || bad "$1 ($2) missing"; }
assert_nofile() { [ -e "$2" ] && bad "$1 ($2) must not exist" || ok "$1 does not exist"; }
assert_rc() { [ "$2" = "$3" ] && ok "$1 rc=$3" || bad "$1: rc $3, expected $2"; }

# ---- stubs (written once; each finds its scenario tree through the environment) ------------------
mkstubs() {
    local BIN=$1
    mkdir -p "$BIN"
    cat >"$BIN/_lib.sh" <<'EOF'
R=$HOST_UPDATE_TEST_ROOT
B=$HOST_UPDATE_BOOT
M=$HOST_UPDATE_LIBMOD
ST=$R/dpkg-status
st_has() { awk -F'\t' -v p="$1" '$1==p{f=1} END{exit !f}' "$ST" 2>/dev/null; }
st_del() { awk -F'\t' -v p="$1" '$1!=p' "$ST" >"$ST.new" 2>/dev/null; mv "$ST.new" "$ST"; }
st_set() { [ -f "$ST" ] || : >"$ST"; st_del "$1"; printf '%s\t%s\n' "$1" "$2" >>"$ST"; }
# what the kernel package's postinst leaves behind (dpkg -i ... including its update-grub hook)
install_kernel_pkg() {
    local k=$1 rel=$2
    mkdir -p "$M/$k"
    printf 'kernel/drivers/ata/ahci.ko:\nkernel/drivers/nvme/host/nvme.ko:\n' >"$M/$k/modules.dep"
    printf 'hv_vmbus\nkernel/fs/ext4/ext4.ko\nkernel/drivers/md/dm-mod.ko\n' >"$M/$k/modules.builtin"
    printf 'vmlinuz\n' >"$B/vmlinuz-$k"
    printf 'initrd\n' >"$B/initrd.img-$k"
    printf '# config\n' >"$B/config-$k"
    { echo 'ffffffff81d786a0 t pbus_size_mem'; [ -e "$R/no-quirk-$k" ] || echo 'ffffffff81d78690 t quirk_nvidia_cmp170hx_bar1'; } >"$B/System.map-$k"
    st_set "proxmox-kernel-$k" "$rel"
    "${0%/*}/update-grub"
}
install_headers_pkg() { mkdir -p "$M/$1"; : >"$M/$1/build"; st_set "proxmox-headers-$1" "$2"; }
deb_parts() {   # FILE -> DEB_KVER, DEB_REL (from proxmox-[kernel|headers]-KVER_REL_amd64.deb)
    local b; b=$(basename "$1")
    DEB_KVER=$(printf '%s' "$b" | sed -E 's/^proxmox-(kernel|headers)-(.*-z2p-pve)_.*$/\2/')
    DEB_REL=$(printf '%s' "$b" | sed -E 's/^proxmox-(kernel|headers)-.*-z2p-pve_([^_]+)_amd64\.deb$/\2/')
}
EOF
    cat >"$BIN/dpkg" <<'EOF'
#!/bin/bash
. "${0%/*}/_lib.sh"
case "$1" in
    --audit|--configure|-l|--get-selections|--verify|-V) exit 0 ;;
    --purge) st_del "$2"; exit 0 ;;
    -i|--force-conflicts) f=${@: -1}; echo "dpkg $*" >>"$R/dpkg.log" ;;
    *) echo "dpkg stub: unhandled: $*" >>"$R/unhandled.log"; exit 0 ;;
esac
deb_parts "$f"
case "$(basename "$f")" in
    proxmox-kernel-*.deb) install_kernel_pkg "$DEB_KVER" "$DEB_REL" ;;
    proxmox-headers-*.deb) install_headers_pkg "$DEB_KVER" "$DEB_REL" ;;
esac
exit 0
EOF
    cat >"$BIN/dpkg-query" <<'EOF'
#!/bin/bash
. "${0%/*}/_lib.sh"
case "$2" in
    '-f=${Status}'|'-f=${Status}\n') st_has "$3" && { echo "install ok installed"; exit 0; }; exit 1 ;;
    '-f=${Package} ${Version}\n') awk -F'\t' '{print $1" "$2}' "$ST" 2>/dev/null; exit 0 ;;
esac
echo "dpkg-query stub: unhandled: $*" >>"$R/unhandled.log"; exit 0
EOF
    cat >"$BIN/dpkg-deb" <<'EOF'
#!/bin/bash
. "${0%/*}/_lib.sh"
deb_parts "$2"
case "$(basename "$2")" in proxmox-kernel-*.deb) echo "proxmox-kernel-$DEB_KVER" ;; proxmox-headers-*.deb) echo "proxmox-headers-$DEB_KVER" ;; esac
EOF
    cat >"$BIN/apt-get" <<'EOF'
#!/bin/bash
. "${0%/*}/_lib.sh"
case " $* " in
    *" update "*) echo "apt-get update" >>"$R/apt.log"; exit 0 ;;
    *" -s "*) [ -f "$R/apt-sim" ] && cat "$R/apt-sim"; exit 0 ;;
    *" check "*) [ -e "$R/apt-broken" ] && exit 1; exit 0 ;;
    *" dist-upgrade "*)
        echo "apt-get dist-upgrade" >>"$R/apt.log"
        if [ -f "$R/apt-install-stock" ]; then      # what apt does when the kernel meta package moves on
            while read -r rel; do
                k="$rel-pve"
                if ! st_has "proxmox-kernel-$k-signed"; then
                    mkdir -p "$M/$k"
                    printf 'kernel/drivers/ata/ahci.ko:\n' >"$M/$k/modules.dep"
                    printf 'hv_vmbus\nkernel/fs/ext4/ext4.ko\n' >"$M/$k/modules.builtin"
                    printf 'vmlinuz\n' >"$B/vmlinuz-$k"; printf 'initrd\n' >"$B/initrd.img-$k"; printf '# config\n' >"$B/config-$k"
                    echo 'ffffffff812941dd t pbus_size_mem' >"$B/System.map-$k"
                    st_set "proxmox-kernel-$k-signed" "$rel"
                fi
            done <"$R/apt-install-stock"
        fi
        if [ -f "$R/apt-bump" ]; then while IFS=$'\t' read -r p v; do st_set "$p" "$v"; done <"$R/apt-bump"; fi
        "${0%/*}/update-grub"
        exit 0 ;;
    *" remove "*) st_del "${@: -1}"; exit 0 ;;
    *" satisfy "*)
        echo "apt-get satisfy $3" >>"$R/apt-satisfy.log"
        [ -e "$R/apt-satisfy-fails" ] && { echo "E: cannot satisfy" >&2; exit 100; }
        exit 0 ;;
    *" list --upgradable "*) exit 0 ;;
esac
echo "apt-get stub: unhandled: $*" >>"$R/unhandled.log"; exit 0
EOF
    cat >"$BIN/update-grub" <<'EOF'
#!/bin/bash
# writes a grub.cfg the way 10_linux orders kernels: newest release first, -z2p before the stock twin
. "${0%/*}/_lib.sh"
cd "$B" || exit 1
order() { ls -1 vmlinuz-* 2>/dev/null | sed 's/^vmlinuz-//' | sed -E 's/-z2p-pve$/-z9/; s/-pve$/-z1/' | sort -V -r | sed -E 's/-z9$/-z2p-pve/; s/-z1$/-pve/'; }
{
    echo "#"
    echo "menuentry 'Proxmox VE GNU/Linux' --class proxmox --class gnu-linux --class gnu --class os \$menuentry_id_option 'gnulinux-simple-4807e92f' {"
    first=1
    for k in $(order); do
        if [ $first = 1 ]; then
            printf '\tlinux\t/boot/vmlinuz-%s root=/dev/mapper/pve-root ro quiet pci=realloc intel_iommu=on iommu=pt\n\tinitrd\t/boot/initrd.img-%s\n}\n' "$k" "$k"
            first=0
        fi
    done
    echo "submenu 'Advanced options for Proxmox VE GNU/Linux' {"
    for k in $(order); do
        printf "\tmenuentry 'Proxmox VE GNU/Linux, with Linux %s' --class proxmox {\n\t\tlinux\t/boot/vmlinuz-%s root=/dev/mapper/pve-root ro quiet pci=realloc intel_iommu=on iommu=pt\n\t}\n" "$k" "$k"
    done
    echo "}"
} >grub/grub.cfg.new && mv grub/grub.cfg.new grub/grub.cfg
echo "update-grub" >>"$R/grub.log"
EOF
    cat >"$BIN/grub-editenv" <<'EOF'
#!/bin/bash
echo "saved_entry=0"
EOF
    cat >"$BIN/systemctl" <<'EOF'
#!/bin/bash
. "${0%/*}/_lib.sh"
echo "systemctl $*" >>"$R/systemctl.log"
trap 'exit 141' PIPE
E=$R/sc-enabled
A=$R/sc-active
case "$1" in
    is-enabled) [ -e "$E/$2" ] && echo enabled || echo disabled ;;
    is-active) [ -e "$A/$2" ] && echo active || echo inactive ;;
    list-timers) exit 0 ;;
    enable) shift; for u in "$@"; do mkdir -p "$E"; : >"$E/$u"; done ;;
    disable) shift; [ "$1" = --now ] && { now=1; shift; }; for u in "$@"; do rm -f "$E/$u"; [ -z "${now:-}" ] || rm -f "$A/$u"; done ;;
    start) shift; for u in "$@"; do mkdir -p "$A"; : >"$A/$u"; done ;;
    reboot) : >"$R/rebooted" ;;
esac
exit 0
EOF
    cat >"$BIN/systemd-run" <<'EOF'
#!/bin/bash
. "${0%/*}/_lib.sh"
echo "systemd-run $*" >>"$R/systemd-run.log"
EOF
    cat >"$BIN/pct" <<'EOF'
#!/bin/bash
. "${0%/*}/_lib.sh"
case "$1 $2" in
    # like the real tools: a writer that goes on writing after "grep -q" stopped reading dies of SIGPIPE
    "status 101") trap 'exit 141' PIPE
        for i in $(seq 1 60); do echo "line $i"; done
        if [ -e "$R/ct-stopped" ]; then echo "status: stopped"; else echo "status: running"; fi
        for i in $(seq 1 60); do echo "more $i"; done
        exit 0 ;;
    "config 101"|"config 102") trap 'exit 141' PIPE
        for i in $(seq 1 40); do echo "opt$*: line $i"; done
        echo "arch: amd64"; [ -e "$R/ct-no-onboot" ] || echo "onboot: 1"
        for i in $(seq 1 40); do echo "opt$*: more $i"; done
        exit 0 ;;
    "exec 101") ;;
    *) echo "pct stub: unhandled: $*" >>"$R/unhandled.log"; exit 0 ;;
esac
case " $* " in
    *" requests "*) cat "$R/requests" 2>/dev/null || echo 0; exit 0 ;;
    *" busy "*) [ -e "$R/ct-busy" ]; exit $? ;;
    *) if [ -e "$R/vllm-down" ]; then echo "vLLM /v1/models http=000"; exit 1; fi; echo "vLLM /v1/models http=200"; exit 0 ;;
esac
EOF
    cat >"$BIN/nvidia-smi" <<'EOF'
#!/bin/bash
. "${0%/*}/_lib.sh"
trap 'exit 141' PIPE
if [ "$1" = -L ]; then
    n=3; [ -e "$R/gpus-down" ] && n=2
    for i in $(seq 0 $((n - 1))); do echo "GPU $i: NVIDIA CMP 170HX (UUID: GPU-x)"; done
    exit 0
fi
[ -e "$R/gpus-down" ] && exit 1
exit 0
EOF
    cat >"$BIN/uname" <<'EOF'
#!/bin/bash
. "${0%/*}/_lib.sh"
cat "$R/running"
EOF
    cat >"$BIN/who" <<'EOF'
#!/bin/bash
. "${0%/*}/_lib.sh"
n=$(cat "$R/sessions" 2>/dev/null || echo 0)
for i in $(seq 1 "$n"); do echo "root     sshd         2026-11-30 04:00 (192.168.1.25$i)"; done
EOF
    cat >"$BIN/date" <<'EOF'
#!/bin/bash
# only the time-of-day queries are faked (the reboot window); everything else is the real date
R=$HOST_UPDATE_TEST_ROOT
now=$(cat "$R/now" 2>/dev/null || echo 1200)
case "$1" in
    +%H) echo "${now:0:2}" ;;
    +%M) echo "${now:2:2}" ;;
    +%H%M) echo "$now" ;;
    *) exec /usr/bin/date "$@" ;;
esac
EOF
    cat >"$BIN/sleep" <<'EOF'
#!/bin/bash
R=$HOST_UPDATE_TEST_ROOT
[ -e "$R/real-sleep" ] || { :; }
if [ -e "$R/real-sleep" ]; then exec /usr/bin/sleep "$@"; fi
up=$(cut -d. -f1 "$R/proc/uptime")
echo "$((up + $1)).00 5000.00" >"$R/proc/uptime.new" && mv "$R/proc/uptime.new" "$R/proc/uptime"
echo "sleep $1" >>"$R/sleep.log"
EOF
    cat >"$BIN/lsmod" <<'EOF'
#!/bin/bash
printf 'Module                  Size  Used by\nnvidia              17240064  281 nvidia_uvm,nvidia_modeset\nnvidia_uvm            983040  1\nahci                  45056  2\n'
EOF
    cat >"$BIN/lsinitramfs" <<'EOF'
#!/bin/bash
. "${0%/*}/_lib.sh"
k=$(basename "$1" | sed 's/initrd.img-//')
echo "early.img"
echo "early/cpio/usr/share/iucode_tool/enable_microcode/microcode.bundle.bin"
echo "usr/lib/modules/$k/kernel/drivers/ata/ahci.ko"
echo "usr/lib/modules/$k/kernel/drivers/nvme/host/nvme.ko"
[ -e "$R/initrd-lacks-vmbus" ] || echo "usr/lib/modules/$k/kernel/drivers/hv/hv_vmbus.ko"
EOF
    cat >"$BIN/depmod" <<'EOF'
#!/bin/bash
R=$HOST_UPDATE_TEST_ROOT
echo "depmod $*" >>"$R/depmod.log"
EOF
    cat >"$BIN/pveversion" <<'EOF'
#!/bin/bash
echo "pve-manager/9.3.1/test (running kernel: 7.0.14-31-z2p-pve)"
EOF
    cat >"$BIN/uptime" <<'EOF'
#!/bin/bash
echo "2026-11-30 04:00:00"
EOF
    cat >"$BIN/fake-builder" <<'EOF'
#!/bin/bash
# stands in for cmpunlocker-kernel-modules
. "${0%/*}/_lib.sh"
k=""
prev=""
for a in "$@"; do [ "$prev" = --kernel ] && k=$a; prev=$a; done
echo "builder $*" >>"$R/builder.log"
if [ -e "$R/fail-modules-$k" ]; then echo "  BUILD FAILED for $k" >>"$R/builder.log"; exit 1; fi
n=$(cat "$R/builder-locked-$k" 2>/dev/null || echo 0)
if [ "$n" -gt 0 ]; then echo $((n - 1)) >"$R/builder-locked-$k"; echo "  another run holds the lock - nothing to do" >>"$R/builder.log"; exit 0; fi
md="$M/$k/updates/cmpunlocker"
if [ -f "$md/nvidia.ko" ] && [[ " $* " != *" --force "* ]]; then echo "  $k: modules already in place" >>"$R/builder.log"; exit 0; fi
mkdir -p "$md"
for m in nvidia nvidia-uvm nvidia-modeset nvidia-drm nvidia-peermem cmp_no_bus_reset; do : >"$md/$m.ko"; done
for f in driver_version card_profile unlock_geometry gpu_inventory; do echo x >"$md/$f"; done
printf 'updates/cmpunlocker/nvidia.ko: updates/cmpunlocker/nvidia-modeset.ko\nupdates/cmpunlocker/nvidia-uvm.ko:\nupdates/cmpunlocker/nvidia-modeset.ko:\nupdates/cmpunlocker/nvidia-drm.ko:\nupdates/cmpunlocker/nvidia-peermem.ko:\nupdates/cmpunlocker/cmp_no_bus_reset.ko:\n' >>"$M/$k/modules.dep"
echo "  $k: DONE" >>"$R/builder.log"
exit 0
EOF
    cat >"$BIN/git" <<'EOF'
#!/bin/bash
# stands in for git in a pve-kernel checkout; objects live in $R/git
. "${0%/*}/_lib.sh"
G=$R/git
if [ "$1" = -C ]; then shift 2; fi
echo "$(pwd | sed "s#$R#T#") :: $*" >>"$R/git-calls.log"
case " $* " in
    " checkout -- Makefile ") cat "$G/Makefile.orig" >Makefile ;;
    " fetch --no-recurse-submodules origin ") echo "fetch ok" ;;
    " log origin/master --format=%H -n 400 -- Makefile ") cat "$G/log" ;;
    " log origin/master --format=%H "*) awk -v b="${4%%~*}" '$1==b{exit} {print}' "$G/log" ;;
    " show HEAD:Makefile ") cat Makefile ;;
    " show "*":Makefile ") c=${2%:*}; [ -f "$G/$c.Makefile" ] && cat "$G/$c.Makefile" ;;
    " checkout -q --detach "*) sha=${@: -1}; [ -e "$G/commit-$sha" ] || { echo "fatal: reference is not a tree: $sha" >&2; exit 128; } ;;
    " checkout -q "*) c=${@: -1}; [ -f "$G/$c.Makefile" ] && cp "$G/$c.Makefile" Makefile && echo "$c" >"$G/checked-out" ;;
    " log -1 --format=%h %s ") echo "$( (cat "$G/checked-out" 2>/dev/null || head -n 1 "$G/log") | cut -c1-7) fake commit" ;;
    # the kernel source a commit points to: $G/<commit>.submodule, else the one of $G/submodule.sha
    " ls-tree "* ) c=$2; [ "$c" = origin/master ] && c=$(head -n 1 "$G/log")
        f="$G/$c.submodule"; [ -f "$f" ] || f="$G/submodule.sha"
        [ -f "$f" ] && printf '160000 commit %s\tsubmodules/ubuntu-kernel\n' "$(cat "$f")" ;;
    " cat-file -e "*) sha=$(printf '%s' "$*" | grep -o -E '[0-9a-f]{40}' | head -1); [ -e "$G/commit-$sha" ] ;;
    " ls-remote --tags origin ") cat "$G/ls-remote" ;;
    " fetch --depth 1 origin refs/tags/"*":refs/tags/"*) sha=$(cut -f1 "$G/ls-remote"); : >"$G/commit-$sha"; echo "fetched tag" ;;
    " fetch --depth 1 origin "*) sha=$(printf '%s' "$*" | grep -o -E '[0-9a-f]{40}' | head -1)
        if [ -e "$G/fetch-sha-fails" ]; then echo "fatal: not our ref $sha" >&2; exit 128; fi
        [ -z "$sha" ] || : >"$G/commit-$sha"; echo "fetched $sha" ;;
    " submodule update --init --depth 1 submodules/zfsonlinux ") [ -e "$G/zfs-fails" ] && exit 1; exit 0 ;;
    *) echo "git stub: unhandled: $*" >>"$R/unhandled.log"; exit 1 ;;
esac
EOF
    cat >"$BIN/make" <<'EOF'
#!/bin/bash
# stands in for the pve-kernel Makefile: build-dir-fresh prepares proxmox-kernel-<ver>/ubuntu-kernel
# with the patches from patches/kernel/ applied (real patch(1)), deb writes the packages
. "${0%/*}/_lib.sh"
[ -f Makefile ] || { echo "make: *** No Makefile.  Stop." >&2; exit 2; }
getv() { awk -F= -v k="$1" '$1==k{print $2; exit}' Makefile; }
ver="$(getv KERNEL_MAJ).$(getv KERNEL_MIN).$(getv KERNEL_PATCHLEVEL)"
tree="proxmox-kernel-$ver/ubuntu-kernel"
case "$1" in
    build-dir-fresh)
        rm -rf "proxmox-kernel-$ver" ./*.prepared   # as the real "make clean" does
        rm -f ./*.deb ./*.dsc ./*.changes ./*.buildinfo ./*.build ./*.prepared
        mkdir -p "$tree" "proxmox-kernel-$ver/debian"
        ( cd submodules/ubuntu-kernel && find . -type f ) | while read -r f; do
            mkdir -p "$tree/$(dirname "$f")"; cp "submodules/ubuntu-kernel/$f" "$tree/$f"; done
        printf 'Source: proxmox-kernel-7.0\nSection: kernel\nBuild-Depends: fake-build-essential,\n fake-cc (>= 8),\n fake-rust | fake-rust2\n\nPackage: proxmox-kernel-fake\n' >"proxmox-kernel-$ver/debian/control"
        for p in patches/kernel/990*.patch; do
            echo "applying patch '$p'"
            ( cd "$tree" && patch --batch -p1 ) <"$p" || { echo "patch failed: $p"; exit 2; }
        done
        [ -e "$R/make-drops-patches" ] && : >"$tree/drivers/pci/quirks.c"
        [ -e "$R/make-drops-tree" ] && rm -rf "$tree"
        echo "created build-directory: proxmox-kernel-$ver.prepared/" ;;
    deb)
        echo "make deb"
        [ -e "$R/make-deb-fails" ] && { echo "make: *** [deb] Error 2"; exit 2; }
        sleep 1
        kver="$ver-$(getv KREL)$(getv KREL_EXTRA)-pve"
        echo deb >"proxmox-kernel-${kver}_$ver-$(getv KREL)_amd64.deb"
        echo deb >"proxmox-headers-${kver}_$ver-$(getv KREL)_amd64.deb"
        echo changes >"proxmox-kernel-$(getv KERNEL_MAJ).$(getv KERNEL_MIN)_$ver-$(getv KREL)_amd64.changes" ;;
    *) echo "make stub: unhandled: $*" >>"$R/unhandled.log"; exit 1 ;;
esac
EOF
    cat >"$BIN/fake-sendmail" <<'EOF'
#!/bin/bash
R=$HOST_UPDATE_TEST_ROOT
{ echo "=== MAIL ==="; cat; } >>"$R/mailbox"
exit 0
EOF
    cat >"$BIN/modinfo" <<'EOF'
#!/bin/bash
. "${0%/*}/_lib.sh"
if [ "$1" = -F ]; then md=${3%/*}; else k=$2; md="$M/$k/updates/cmpunlocker"; fi
[ -f "$md/nvidia.ko" ] || exit 1
k=${md#$M/}; k=${k%%/*}
case "$*" in
    *vermagic*) echo "$k SMP preempt mod_unload modversions" ;;
    *"-n nvidia") echo "$md/nvidia.ko" ;;
    *"-p nvidia") printf 'cmp_a100_ss:cmpunlocker: A100-strapped CMP 170HX SM-speed unlock (int)\ncmp_lmr:cmpunlocker: CMP 170HX LOCAL_MEMORY_RANGE override (int)\n' ;;
    *"-F version nvidia") echo "615.71.09" ;;
    *) exit 1 ;;
esac
EOF
    chmod +x "$BIN"/*
}

# ---- scenario tree ------------------------------------------------------------------------------
mkbase() {
    T=$(mktemp -d "$BASE/sc.XXXXXX")
    mkdir -p "$T/boot/grub" "$T/libmod" "$T/etc/modprobe.d" "$T/sys/module/nvidia/parameters" "$T/proc/driver/nvidia" \
             "$T/ksrc" "$T/debs" "$T/sc-enabled" "$T/sc-active"
    export HOST_UPDATE_TEST_ROOT=$T
    export HOST_UPDATE_CONF=/dev/null HOST_UPDATE_BOOT=$T/boot HOST_UPDATE_LIBMOD=$T/libmod HOST_UPDATE_ETC=$T/etc
    export HOST_UPDATE_SYSFS=$T/sys HOST_UPDATE_PROC=$T/proc HOST_UPDATE_STATE=$T/state HOST_UPDATE_KSRC=$T/ksrc
    export HOST_UPDATE_GATE=$KIT/prereboot-gate.sh HOST_UPDATE_BUILDER=$BASE/bin/fake-builder HOST_UPDATE_LOCK=$T/lock
    export HOST_UPDATE_MAILER=$BASE/bin/fake-sendmail HOST_UPDATE_NO_ROOT_CHECK=1 HOST_UPDATE_GUARD_BIN=$KIT/kernel-trial-guard
    export HOST_UPDATE_GUARD_LOG=$T/guard.log
    : >"$T/dpkg-lock"
    export HOST_UPDATE_DPKG_LOCK=$T/dpkg-lock
    export PATH=$BASE/bin:$ORIG_PATH MIN_FREE_MB=0
    echo 1 >"$T/sys/module/nvidia/parameters/cmp_a100_ss"
    echo 651 >"$T/sys/module/nvidia/parameters/cmp_lmr"
    echo "NVRM version: NVIDIA UNIX Open Kernel Module for x86_64  615.71.09  Release Build  (root@pve)" >"$T/proc/driver/nvidia/version"
    echo "1500.00 5000.00" >"$T/proc/uptime"
    echo "7.0.14-31-z2p-pve" >"$T/running"
    echo 1200 >"$T/now"
    printf '# options\noptions nvidia cmp_a100_ss=1 cmp_lmr=0x28b\n' >"$T/etc/modprobe.d/cmpunlocker-a100-ss.conf"
    : >"$T/dpkg-status"
    local u k
    for u in nvidia-persistenced.service gen3.service cmpunlocker-modules.timer host-update.timer host-update-reboot.timer; do : >"$T/sc-enabled/$u"; done
    : >"$T/sc-active/gen3.service"
    for k in 7.0.14-29-z2p-pve 7.0.14-31-z2p-pve; do
        mkdir -p "$T/libmod/$k"; printf 'kernel/drivers/ata/ahci.ko:\n' >"$T/libmod/$k/modules.dep"
        printf 'hv_vmbus\nkernel/fs/ext4/ext4.ko\n' >"$T/libmod/$k/modules.builtin"
        printf 'vmlinuz\n' >"$T/boot/vmlinuz-$k"; printf 'initrd\n' >"$T/boot/initrd.img-$k"; printf '# config\n' >"$T/boot/config-$k"
        echo 'ffffffff81d78690 t quirk_nvidia_cmp170hx_bar1' >"$T/boot/System.map-$k"
        printf 'proxmox-kernel-%s\t%s\nproxmox-headers-%s\t%s\n' "$k" "${k/-z2p-pve/}" "$k" "${k/-z2p-pve/}" >>"$T/dpkg-status"
        : >"$T/libmod/$k/build"
        "$BASE/bin/fake-builder" --kernel "$k"
    done
    for k in 7.0.14-29-pve 7.0.14-31-pve; do
        mkdir -p "$T/libmod/$k"; printf 'kernel/drivers/ata/ahci.ko:\n' >"$T/libmod/$k/modules.dep"
        printf 'hv_vmbus\nkernel/fs/ext4/ext4.ko\n' >"$T/libmod/$k/modules.builtin"
        printf 'vmlinuz\n' >"$T/boot/vmlinuz-$k"; printf 'initrd\n' >"$T/boot/initrd.img-$k"; printf '# config\n' >"$T/boot/config-$k"
        echo 'ffffffff812941dd t pbus_size_mem' >"$T/boot/System.map-$k"
        printf 'proxmox-kernel-%s-signed\t%s\n' "$k" "${k/-pve/}" >>"$T/dpkg-status"
        "$BASE/bin/fake-builder" --kernel "$k"
    done
    "$BASE/bin/update-grub"
}

add_stock() {       # an installed stock kernel KVER REL, as apt leaves it, with its fallback modules
    local k=$1 rel=$2
    mkdir -p "$T/libmod/$k"; printf 'kernel/drivers/ata/ahci.ko:\n' >"$T/libmod/$k/modules.dep"
    printf 'hv_vmbus\nkernel/fs/ext4/ext4.ko\n' >"$T/libmod/$k/modules.builtin"
    printf 'vmlinuz\n' >"$T/boot/vmlinuz-$k"; printf 'initrd\n' >"$T/boot/initrd.img-$k"; printf '# config\n' >"$T/boot/config-$k"
    echo 'ffffffff812941dd t pbus_size_mem' >"$T/boot/System.map-$k"
    printf 'proxmox-kernel-%s-signed\t%s\n' "$k" "$rel" >>"$T/dpkg-status"
    "$BASE/bin/fake-builder" --kernel "$k"
    "$BASE/bin/update-grub"
}

new_stock() {       # apt would install stock kernel REL: the simulation shows it, the upgrade does it
    echo "$1" >"$T/apt-install-stock"
    printf 'Inst proxmox-kernel-%s-pve-signed [%s] (%s Proxmox Repository:stable, automatic)\n' "$1" "$1" "$1" >"$T/apt-sim"
}
built_debs() {      # ready-made packages of REL
    echo deb >"$T/debs/proxmox-kernel-$1-z2p-pve_$1_amd64.deb"
    echo deb >"$T/debs/proxmox-headers-$1-z2p-pve_$1_amd64.deb"
}
mk_fake_ksrc() {     # a pve-kernel checkout as host-update expects it; REL = the release origin/master builds
    local rel=$1
    mkdir -p "$T/ksrc/patches/kernel" "$T/ksrc/submodules/ubuntu-kernel/drivers/pci" "$T/git"
    local pl=${rel##*.}; pl=${pl%%-*}
    printf 'KERNEL_MAJ=7\nKERNEL_MIN=0\nKERNEL_PATCHLEVEL=%s\nKREL=%s\nKREL_EXTRA=\n' "$pl" "${rel##*-}" >"$T/git/Makefile.orig"
    cp "$T/git/Makefile.orig" "$T/ksrc/Makefile"; sed -i 's/^KREL_EXTRA=$/KREL_EXTRA=-z2p/' "$T/ksrc/Makefile"
    local c
    c=$(echo "$rel" | tr -d '.-')
    printf '%sa\n%sb\naaa27\n' "$c" "$c" >"$T/git/log"
    for c in ${c}a ${c}b aaa27; do
        if [ "$c" = aaa27 ]; then printf 'KERNEL_MAJ=7\nKERNEL_MIN=0\nKERNEL_PATCHLEVEL=14\nKREL=27\nKREL_EXTRA=\n' >"$T/git/$c.Makefile"
        else cp "$T/git/Makefile.orig" "$T/git/$c.Makefile"; fi
    done
    printf '/* base */\nDECLARE_PCI_FIXUP_FINAL(PCI_VENDOR_ID_GLI, 0x9755, pci_mask_replay_timer_timeout);\n#endif\n' >"$T/ksrc/submodules/ubuntu-kernel/drivers/pci/quirks.c"
    printf '\t\t\tr_size = resource_size(r);\n\t\t\tsize += max(r_size, align);\n' >"$T/ksrc/submodules/ubuntu-kernel/drivers/pci/setup-bus.c"
    { printf -- '--- a/drivers/pci/setup-bus.c\n+++ b/drivers/pci/setup-bus.c\n@@ -1,2 +1,2 @@\n'
      printf ' \t\t\tr_size = resource_size(r);\n-\t\t\tsize += max(r_size, align);\n+\t\t\tsize += ALIGN(r_size, align);\n'
    } >"$T/ksrc/patches/kernel/9901-pci-size-bridge-window-for-child-alignment.patch"
    { printf -- '--- a/drivers/pci/quirks.c\n+++ b/drivers/pci/quirks.c\n@@ -1,3 +1,8 @@\n'
      printf ' /* base */\n DECLARE_PCI_FIXUP_FINAL(PCI_VENDOR_ID_GLI, 0x9755, pci_mask_replay_timer_timeout);\n #endif\n'
      printf '+/* CMP 170HX: one */\n+/* CMP 170HX: two */\n+/* CMP 170HX: three */\n+/* CMP 170HX: four */\n+/* CMP 170HX: five */\n'
    } >"$T/ksrc/patches/kernel/9902-pci-quirk-cmp170hx-rebar-early-32g.patch"
    echo "d28b7c099eda89b057b35f9d60cfa230ace3adb4" >"$T/git/submodule.sha"
    : >"$T/git/commit-d28b7c099eda89b057b35f9d60cfa230ace3adb4"
    printf 'd28b7c099eda89b057b35f9d60cfa230ace3adb4\trefs/tags/Proxmox-7.0-20261116\n' >"$T/git/ls-remote"
}

trial_env() {       # the guard env as host-update writes it for a staged kernel $1 with fallback $2
    mkdir -p "$T/state" "$T/sc-enabled"
    printf 'NEW_KERNEL=%s\nOLD_KERNEL=%s\nSTOCK_KERNEL=%s\nMARK=%s/kernel-confirmed-%s\nSTATE=%s\n' \
        "$1" "$2" "${1/-z2p-pve/-pve}" "$T/state" "$1" "$T/state" >"$T/etc/kernel-trial-guard.env"
}
grub_default() { awk '/^menuentry .Proxmox VE GNU\/Linux. --class/,/^\}/' "$T/boot/grub/grub.cfg" 2>/dev/null | grep -m1 -o 'vmlinuz-[^ ]*' | sed 's/^vmlinuz-//'; }
engine() { bash "$KIT/host-update" "$@" >"$T/out.log" 2>&1; echo $? >"$T/rc"; }
rc() { cat "$T/rc"; }
out() { cat "$T/out.log"; }
elogs() { cat "$T"/state/runs/*/engine.log 2>/dev/null; }
mails() { grep -c '^=== MAIL ===' "$T/mailbox" 2>/dev/null || echo 0; }
subjects() { python3 - "$T/mailbox" <<'PY' 2>/dev/null
import sys, email.header
lines = []
for l in open(sys.argv[1], encoding='utf-8', errors='replace'):
    if l.startswith('Subject:'):
        subj = l[8:].rstrip('\n')
        lines.append(subj)
    elif lines and l[:1] in (' ', '\t'):
        lines[-1] += l.strip()
for s in lines: print(str(email.header.make_header(email.header.decode_header(s))))
PY
}
sc_enabled() { [ -e "$T/sc-enabled/$1" ] && echo yes || echo no; }
rebooted() { [ -e "$T/rebooted" ] && echo yes || echo no; }

SCENARIOS=()
run_scenario() {   # run_scenario "<name>" <function>
    SCENARIOS+=("$1")
    [ -z "$FILTER" ] || [[ "$1" == *"$FILTER"* ]] || return 0
    echo "== $1"
    local f0=$FAIL
    mkbase
    "$2"
    if [ "$FAIL" != "$f0" ] && [ "${VERBOSE:-1}" = 1 ]; then
        echo "    ---- engine log of the failed scenario:"
        elogs | tail -n 25 | cut -c1-230 | sed 's/^/    | /'
        [ -s "$T/out.log" ] && { echo "    ---- stdout/stderr of the last command:"; tail -n 8 "$T/out.log" | cut -c1-230 | sed 's/^/    | /'; }
    fi
}

# ---- scenarios ----------------------------------------------------------------------------------
sc_0() {
    engine status
    assert_rc "status" 0 "$(rc)"
    assert_has "status lists the running kernel" "$(out)" "RUNNING"
    engine motd
    assert_has "banner before the first run" "$(out)" "ещё не запускался"
    engine run
    assert_rc "run" 0 "$(rc)"
    assert_has "log" "$(elogs)" "no stock kernel is waiting for its -z2p twin"
    assert_eq "no mail" 0 "$(mails)"
    assert_eq "GRUB default untouched" "7.0.14-31-z2p-pve" "$(grub_default)"
    engine motd
    assert_has "banner after a quiet run" "$(out)" "последний запуск"
    assert_has "banner: ok" "$(out)" " — ок"
    assert_has "banner: nothing staged" "$(out)" "к ребуту: ничего"
    assert_eq "one line when all is well" 1 "$(wc -l <"$T/out.log")"
}

sc_0b() {      # old stock kernels below the running z2p: neither hidden nor rebuilt, however stale their twins are
    rm -rf "$T/libmod/7.0.14-29-z2p-pve/updates"      # 29-z2p has no driver modules any more -> not ready
    add_stock 7.0.2-6-pve 7.0.2-6                     # and a very old stock kernel without any twin
    echo "x" >"$T/sc-active/nothing"
    engine run --use-built-debs "$T/debs"
    assert_rc "run" 0 "$(rc)"
    assert_eq "no mail" 0 "$(mails)"
    assert_file "old stock kernel stays in the menu" "$T/boot/vmlinuz-7.0.2-6-pve"
    assert_file "stock 29 stays in the menu" "$T/boot/vmlinuz-7.0.14-29-pve"
    assert_nofile "nothing was built for the old releases" "$T/libmod/7.0.14-29-z2p-pve/updates/cmpunlocker/nvidia.ko"
    assert_nofile "nothing hidden" "$T/boot/.trial-hidden/vmlinuz-7.0.2-6-pve"
    assert_eq "GRUB default untouched" "7.0.14-31-z2p-pve" "$(grub_default)"
    new_stock 7.0.14-32
    engine run --use-built-debs "$T/debs"
    assert_file "the new stock kernel is hidden" "$T/boot/.trial-hidden/vmlinuz-7.0.14-32-pve"
    assert_file "the old ones still are not" "$T/boot/vmlinuz-7.0.14-29-pve"
    echo "x" >"$T/sc-active/x"; rm -f "$T/sc-active/x"
}

sc_1() {
    new_stock 7.0.14-32
    built_debs 7.0.14-32
    engine run --use-built-debs "$T/debs"
    assert_rc "run" 0 "$(rc)"
    assert_has "stock kernel hidden right after apt" "$(elogs)" "GRUB default is now: 7.0.14-31-z2p-pve"
    assert_eq "final GRUB default" "7.0.14-32-z2p-pve" "$(grub_default)"
    assert_file "twin installed" "$T/libmod/7.0.14-32-z2p-pve/updates/cmpunlocker/nvidia.ko"
    assert_file "stock kernel has modules too" "$T/libmod/7.0.14-32-pve/updates/cmpunlocker/nvidia.ko"
    assert_file "stock kernel back in the menu" "$T/boot/vmlinuz-7.0.14-32-pve"
    assert_has "gate passed" "$(elogs)" "gate ALL PASS"
    assert_has "guard armed for the new kernel" "$(cat "$T/etc/kernel-trial-guard.env")" "NEW_KERNEL=7.0.14-32-z2p-pve"
    assert_has "fallback is the running kernel" "$(cat "$T/etc/kernel-trial-guard.env")" "OLD_KERNEL=7.0.14-31-z2p-pve"
    assert_eq "guard timer enabled" yes "$(sc_enabled kernel-trial-guard.timer)"
    assert_has "reboot staged" "$(cat "$T/state/reboot-pending")" "kernel 7.0.14-32-z2p-pve staged"
    assert_eq "one mail" 1 "$(mails)"
    assert_has "mail subject" "$(subjects)" "обновлено"
    assert_eq "no reboot at noon" no "$(rebooted)"
    engine run --use-built-debs "$T/debs"
    assert_rc "second run: nothing left to do" 0 "$(rc)"
    assert_eq "still one mail" 1 "$(mails)"
}

sc_2() {
    new_stock 7.0.14-32
    built_debs 7.0.14-32
    : >"$T/fail-modules-7.0.14-32-z2p-pve"
    engine run --use-built-debs "$T/debs"
    assert_rc "run fails" 1 "$(rc)"
    assert_eq "GRUB default is the proven kernel" "7.0.14-31-z2p-pve" "$(grub_default)"
    assert_file "incomplete twin hidden" "$T/boot/.trial-hidden/vmlinuz-7.0.14-32-z2p-pve"
    assert_file "stock hidden" "$T/boot/.trial-hidden/vmlinuz-7.0.14-32-pve"
    assert_eq "guard timer disabled" no "$(sc_enabled kernel-trial-guard.timer)"
    assert_nofile "nothing staged for a reboot" "$T/state/reboot-pending"
    assert_has "mail asks for help" "$(subjects)" "нужна помощь"
    assert_has "mail names the failure" "$(cat "$T/mailbox")" "cmpunlocker modules for 7.0.14-32-z2p-pve were not built"
    assert_eq "no reboot" no "$(rebooted)"
    engine motd
    assert_has "banner warns about the failure" "$(out)" "ВНИМАНИЕ"
    assert_has "banner names it" "$(out)" "cmpunlocker modules for 7.0.14-32-z2p-pve were not built"
    assert_has "banner: nothing staged" "$(out)" "к ребуту: ничего"
    assert_has "banner: where to look" "$(out)" "host-update status"
}

sc_3() {
    new_stock 7.0.14-32
    : >"$T/fail-modules-7.0.14-32-z2p-pve"
    engine run
    assert_rc "first run fails" 1 "$(rc)"
    assert_eq "one mail" 1 "$(mails)"
    engine run
    assert_rc "second run fails the same way" 1 "$(rc)"
    assert_eq "second identical failure: no second mail" 1 "$(mails)"
    assert_eq "GRUB default still safe" "7.0.14-31-z2p-pve" "$(grub_default)"
    printf 'Inst some-package [1.0] (2.0 stable)\nRemv other-package [1.0]\n' >"$T/apt-sim"
    engine run
    assert_rc "apt wants to remove: fails" 1 "$(rc)"
    assert_eq "a different failure mails" 2 "$(mails)"
    assert_has "log says why" "$(elogs | tail -8)" "apt wants to REMOVE packages"
}

sc_4() {
    new_stock 7.0.14-32
    built_debs 7.0.14-32
    : >"$T/no-quirk-7.0.14-32-z2p-pve"
    engine run --use-built-debs "$T/debs"
    assert_rc "run fails" 1 "$(rc)"
    assert_eq "GRUB default is the proven kernel" "7.0.14-31-z2p-pve" "$(grub_default)"
    assert_file "twin hidden" "$T/boot/.trial-hidden/vmlinuz-7.0.14-32-z2p-pve"
    assert_has "log names the quirk" "$(elogs)" "BAR1 quirk"
    assert_eq "guard timer disabled" no "$(sc_enabled kernel-trial-guard.timer)"
}

sc_5() {
    new_stock 7.0.14-32
    mkdir -p "$T/boot/.trial-hidden" "$T/state"
    echo "x" >"$T/state/trial-failed-7.0.14-32-z2p-pve"
    engine run
    assert_rc "run" 0 "$(rc)"
    assert_has "log tells about the failed trial" "$(elogs)" "an earlier trial of 7.0.14-32-z2p-pve failed"
    assert_nofile "twin not built" "$T/libmod/7.0.14-32-z2p-pve/updates/cmpunlocker/nvidia.ko"
    assert_file "stock kernel hidden" "$T/boot/.trial-hidden/vmlinuz-7.0.14-32-pve"
    assert_eq "one mail" 1 "$(mails)"
    assert_has "it explains the skipped twin" "$(cat "$T/mailbox")" "пробный запуск 7.0.14-32-z2p-pve раньше не удался"
    built_debs 7.0.14-32
    engine run --after-apt --use-built-debs "$T/debs" --force-kernel 7.0.14-32
    assert_rc "forced run" 0 "$(rc)"
    assert_file "twin built" "$T/libmod/7.0.14-32-z2p-pve/updates/cmpunlocker/nvidia.ko"
    assert_nofile "failed-trial flag cleared" "$T/state/trial-failed-7.0.14-32-z2p-pve"
    assert_eq "staged again" "7.0.14-32-z2p-pve" "$(grub_default)"
}

sc_6() {
    new_stock 7.0.14-32
    built_debs 7.0.14-32
    echo 2 >"$T/builder-locked-7.0.14-32-z2p-pve"
    engine run --use-built-debs "$T/debs"
    assert_rc "run" 0 "$(rc)"
    assert_file "modules built on the third try" "$T/libmod/7.0.14-32-z2p-pve/updates/cmpunlocker/nvidia.ko"
    assert_eq "slept twice" 2 "$(wc -l <"$T/sleep.log")"
}

sc_7() {
    printf 'Inst libc6 [2.41-12+deb13u5] (2.41-12+deb13u6 stable)\nInst pve-manager [9.3.1] (9.3.2 stable)\n' >"$T/apt-sim"
    printf 'libc6\t2.41-12+deb13u6\npve-manager\t9.3.2\n' >"$T/apt-bump"
    engine run
    assert_rc "run" 0 "$(rc)"
    assert_has "reboot staged for libc6" "$(cat "$T/state/reboot-pending")" "packages: libc6"
    assert_eq "one mail" 1 "$(mails)"
    assert_has "mail lists the packages" "$(cat "$T/mailbox")" "обновлено 2: libc6 pve-manager"
    assert_eq "no reboot at noon" no "$(rebooted)"
}

sc_8() {
    new_stock 7.0.14-32
    printf 'Inst libc6 [2.41-12+deb13u5] (2.41-12+deb13u6 stable)\n' >"$T/apt-sim"
    engine run --dry-run --use-built-debs "$T/debs"
    assert_rc "run" 0 "$(rc)"
    assert_has "log: would upgrade" "$(elogs)" "DRY: would upgrade 1 packages"
    assert_has "log: nothing installed, nothing to build" "$(elogs)" "no stock kernel is waiting for its -z2p twin"
    assert_eq "no mail" 0 "$(mails)"
    assert_nofile "no guard env written" "$T/etc/kernel-trial-guard.env"
    assert_nofile "nothing staged" "$T/state/reboot-pending"
    assert_nofile "stock kernel untouched by the dry-run" "$T/boot/.trial-hidden/vmlinuz-7.0.14-32-pve"
}

sc_9() {
    engine reboot
    assert_rc "nothing staged: ok" 0 "$(rc)"
    assert_has "log" "$(elogs | tail -4)" "nothing is staged for a reboot"
    mkdir -p "$T/state"; echo "2026-11-30 04:20:00 packages: libc6" >"$T/state/reboot-pending"
    engine reboot
    assert_rc "outside the window: ok, no reboot" 0 "$(rc)"
    assert_eq "no reboot" no "$(rebooted)"
    echo 0500 >"$T/now"
    echo 2 >"$T/sessions"
    engine reboot
    assert_rc "busy (ssh sessions): postponed" 0 "$(rc)"
    assert_eq "no reboot while busy" no "$(rebooted)"
    assert_has "retry scheduled" "$(cat "$T/systemd-run.log")" "--on-active=30min"
    assert_has "retry runs host-update reboot" "$(cat "$T/systemd-run.log")" "host-update reboot"
    echo 0 >"$T/sessions"; echo 4 >"$T/requests"
    engine reboot
    assert_rc "busy (model requests): postponed" 0 "$(rc)"
    assert_has "log says why" "$(elogs | tail -4)" "4 запросов к модели"
    echo 0 >"$T/requests"; : >"$T/ct-busy"
    engine reboot
    assert_has "busy (benchmarks in the CT)" "$(elogs | tail -4)" "идут тесты или бенчмарки"
    rm -f "$T/ct-busy"
    engine reboot --dry-run
    assert_rc "quiet, in the window: would reboot" 0 "$(rc)"
    assert_has "log" "$(elogs | tail -3)" "DRY: systemctl reboot"
    assert_eq "no real reboot in dry-run" no "$(rebooted)"
    engine reboot
    assert_file "quiet, in the window: rebooted" "$T/rebooted"
    assert_has "mail before the reboot" "$(subjects | tail -1)" "ребут"
    assert_has "reboot report lists the reason" "$(tail -12 "$T/mailbox")" "packages: libc6"
    echo 0750 >"$T/now"; echo "x" >"$T/state/reboot-pending"; echo 1 >"$T/sessions"
    engine reboot
    assert_rc "busy late in the window: ok, no reboot" 0 "$(rc)"
    assert_has "too late for a retry today" "$(elogs | tail -4)" "no retry today"
}

sc_10() {
    new_stock 7.0.14-32
    built_debs 7.0.14-32
    engine run --use-built-debs "$T/debs"
    echo 0500 >"$T/now"
    rm -f "$T/libmod/7.0.14-32-z2p-pve/updates/cmpunlocker/nvidia-uvm.ko"
    assert_eq "staged" "7.0.14-32-z2p-pve" "$(grub_default)"
    echo 0500 >"$T/now"
    rm -f "$T/libmod/7.0.14-32-z2p-pve/updates/cmpunlocker/nvidia-uvm.ko"
    engine reboot
    assert_rc "not ready: cancelled, rc 1" 1 "$(rc)"
    assert_nofile "pending cleared" "$T/state/reboot-pending"
    assert_file "broken twin hidden" "$T/boot/.trial-hidden/vmlinuz-7.0.14-32-z2p-pve"
    assert_file "its stock twin hidden too" "$T/boot/.trial-hidden/vmlinuz-7.0.14-32-pve"
    assert_eq "GRUB default back to the proven kernel" "7.0.14-31-z2p-pve" "$(grub_default)"
    assert_eq "guard timer disabled" no "$(sc_enabled kernel-trial-guard.timer)"
    assert_eq "no reboot" no "$(rebooted)"
    assert_has "mail tells about the cancelled reboot" "$(cat "$T/mailbox")" "ребут отменён"
}

sc_21() {      # --build-only: nothing installed, a rehearsal is reported
    new_stock 7.0.14-32
    built_debs 7.0.14-32
    engine run --use-built-debs "$T/debs" --force-kernel 7.0.14-32 --build-only
    assert_rc "options exclude each other" 2 "$(rc)"
    engine run --force-kernel 7.0.14-31 --build-only --no-reboot
    assert_rc "build-only fails on the fake tree (no sources there)" 1 "$(rc)"
    assert_eq "GRUB default untouched" "7.0.14-31-z2p-pve" "$(grub_default)"
    assert_file "the unprepared stock kernel is hidden" "$T/boot/.trial-hidden/vmlinuz-7.0.14-32-pve"
}

sc_20() {      # the other gate check at reboot time: the gate itself fails (a side file vanished)
    new_stock 7.0.14-32
    built_debs 7.0.14-32
    engine run --use-built-debs "$T/debs"
    echo 0500 >"$T/now"
    rm -f "$T/libmod/7.0.14-32-z2p-pve/updates/cmpunlocker/gpu_inventory"
    engine reboot
    assert_rc "cancelled, rc 1" 1 "$(rc)"
    assert_eq "GRUB default back to the proven kernel" "7.0.14-31-z2p-pve" "$(grub_default)"
    assert_file "twin hidden" "$T/boot/.trial-hidden/vmlinuz-7.0.14-32-z2p-pve"
    assert_eq "no reboot" no "$(rebooted)"
}

sc_11() {
    trial_env 7.0.14-32-z2p-pve 7.0.14-31-z2p-pve
    : >"$T/sc-enabled/kernel-trial-guard.timer"
    mkdir -p "$T/state"; echo "2026-11-30 04:16:00 kernel 7.0.14-32-z2p-pve staged (fallback 7.0.14-31-z2p-pve)" >"$T/state/reboot-pending"
    echo "7.0.14-32-z2p-pve" >"$T/running"
    engine postboot
    assert_rc "postboot" 0 "$(rc)"
    assert_file "confirm marker written" "$T/state/kernel-confirmed-7.0.14-32-z2p-pve"
    assert_eq "guard timer disabled" no "$(sc_enabled kernel-trial-guard.timer)"
    assert_nofile "pending cleared" "$T/state/reboot-pending"
    assert_has "A100 power limit applied" "$(out)" "power limit set to 250 W"
    assert_has "mail" "$(subjects)" "подтверждено"
    engine postboot
    assert_rc "second boot on the same kernel: nothing to confirm" 0 "$(rc)"
    assert_eq "no second mail" 1 "$(mails)"
}

sc_12() {
    trial_env 7.0.14-32-z2p-pve 7.0.14-31-z2p-pve
    : >"$T/sc-enabled/kernel-trial-guard.timer"
    echo "7.0.14-32-z2p-pve" >"$T/running"; : >"$T/vllm-down"; echo "300.00 5000.00" >"$T/proc/uptime"
    engine postboot
    assert_rc "postboot fails" 1 "$(rc)"
    assert_nofile "no marker" "$T/state/kernel-confirmed-7.0.14-32-z2p-pve"
    assert_eq "guard timer still enabled" yes "$(sc_enabled kernel-trial-guard.timer)"
    assert_has "mail asks for help" "$(subjects)" "нужна помощь"
    assert_has "mail names the check" "$(cat "$T/mailbox")" "vllm"
    assert_eq "waited until the deadline (16 min after boot)" 33 "$(wc -l <"$T/sleep.log")"
    echo "300.00 5000.00" >"$T/proc/uptime"; rm -f "$T/vllm-down"
    engine postboot
    assert_file "vLLM back before the deadline: confirmed" "$T/state/kernel-confirmed-7.0.14-32-z2p-pve"
}

sc_13() {
    mkdir -p "$T/state"; echo "2026-11-30 04:16:00 kernel 7.0.14-32-z2p-pve staged (fallback 7.0.14-31-z2p-pve)" >"$T/state/reboot-pending"
    engine postboot
    assert_rc "postboot" 0 "$(rc)"
    assert_has "mail reports the rollback" "$(subjects)" "откат"
    assert_nofile "pending cleared" "$T/state/reboot-pending"
}

sc_14() {
    mkdir -p "$T/state"; echo "2026-11-30 04:16:00 packages: libc6" >"$T/state/reboot-pending"
    engine postboot
    assert_rc "postboot" 0 "$(rc)"
    assert_eq "no mail" 0 "$(mails)"
    assert_nofile "pending cleared" "$T/state/reboot-pending"
    assert_has "A100 power limit applied" "$(out)" "power limit set to 250 W"
    echo "x" >"$T/state/reboot-pending"; : >"$T/gpus-down"
    engine postboot
    assert_has "after a packages reboot with a problem: mail" "$(subjects)" "нужна помощь"
}

sc_15() {
    engine apt-hook
    assert_eq "one transient unit" 1 "$(wc -l <"$T/systemd-run.log")"
    assert_has "with --after-apt" "$(cat "$T/systemd-run.log")" "run --after-apt"
    assert_has "and --no-block (apt waits for the hook: no waiting back)" "$(cat "$T/systemd-run.log")" "--no-block"
    ( exec 9>"$T/lock"; flock 9; engine apt-hook )
    assert_eq "nothing started under the lock" 1 "$(wc -l <"$T/systemd-run.log")"
}

sc_16() {
    ( exec 9>"$T/lock"; flock 9; engine run )
    assert_has "log" "$(out)" "another host-update run is active"
    assert_rc "rc 0" 0 "$(rc)"
    assert_nofile "no report for the skipped run" "$T/state/last-run"
}

sc_17() {
    echo "7.0.14-32-z2p-pve" >"$T/running"
    built_debs 7.0.14-32
    bash "$BASE/bin/dpkg" -i "$T/debs/proxmox-kernel-7.0.14-32-z2p-pve_7.0.14-32_amd64.deb"
    "$BASE/bin/fake-builder" --kernel 7.0.14-32-z2p-pve
    bash "$BASE/bin/dpkg" -i "$T/debs/proxmox-headers-7.0.14-32-z2p-pve_7.0.14-32_amd64.deb"
    echo "7.0.14-32" >"$T/apt-install-stock"
    bash "$BASE/bin/apt-get" -y dist-upgrade
    trial_env 7.0.14-32-z2p-pve 7.0.14-31-z2p-pve
    bash "$KIT/kernel-trial-guard" >"$T/guard.log" 2>&1
    assert_file "rebooted" "$T/rebooted"
    assert_file "trial kernel out of the menu" "$T/boot/.trial-hidden/vmlinuz-7.0.14-32-z2p-pve"
    assert_file "stock twin out of the menu" "$T/boot/.trial-hidden/vmlinuz-7.0.14-32-pve"
    assert_eq "GRUB default is the fallback" "7.0.14-31-z2p-pve" "$(grub_default)"
    assert_file "failure flagged" "$T/state/trial-failed-7.0.14-32-z2p-pve"
    rm -f "$T/rebooted"; : >"$T/state/kernel-confirmed-7.0.14-32-z2p-pve"
    bash "$KIT/kernel-trial-guard" >>"$T/guard.log" 2>&1
    assert_nofile "confirmed kernel: no reboot" "$T/rebooted"
    rm -f "$T/state/kernel-confirmed-7.0.14-32-z2p-pve"; echo "7.0.14-31-z2p-pve" >"$T/running"
    bash "$KIT/kernel-trial-guard" >>"$T/guard.log" 2>&1
    assert_nofile "not the trial kernel: no reboot" "$T/rebooted"
    assert_eq "still hidden after the rollback" "7.0.14-31-z2p-pve" "$(grub_default)"
    engine run
    assert_rc "the next run leaves the failed kernel alone" 0 "$(rc)"
    assert_eq "and the default alone" "7.0.14-31-z2p-pve" "$(grub_default)"
}

sc_18() {
    mkdir -p "$T/gate" "$T/gate2"
    GATE_SKIP_GUARD=1 WORK=$T/gate bash "$KIT/prereboot-gate.sh" 7.0.14-31-z2p-pve 7.0.14-29-z2p-pve >"$T/gate.out" 2>&1
    assert_rc "gate on the running kernel" 0 "$?"
    assert_eq "no FAIL lines" 0 "$(grep -c '^FAIL' "$T/gate.out")"
    assert_has "verdict" "$(cat "$T/gate.out")" "GATE: ALL PASS"
    WORK=$T/gate2 bash "$KIT/prereboot-gate.sh" 7.0.14-31-z2p-pve 7.0.14-29-z2p-pve >"$T/gate.out" 2>&1
    assert_rc "without the guard armed the gate fails" 1 "$?"
    assert_has "and says so" "$(cat "$T/gate.out")" "FAIL  kernel-trial-guard.timer not enabled"
    rm -f "$T/libmod/7.0.14-31-z2p-pve/updates/cmpunlocker/cmp_no_bus_reset.ko"
    GATE_SKIP_GUARD=1 WORK=$T/gate bash "$KIT/prereboot-gate.sh" 7.0.14-31-z2p-pve 7.0.14-29-z2p-pve >"$T/gate.out" 2>&1
    assert_rc "a missing module fails the gate" 1 "$?"
    assert_has "names it" "$(cat "$T/gate.out")" "FAIL  cmp_no_bus_reset.ko missing"
}

sc_19() {
    rm -rf "$T/libmod/7.0.14-31-z2p-pve/updates"      # the running kernel's modules are gone: "not ready"
    new_stock 7.0.14-32
    : >"$T/fail-modules-7.0.14-32-z2p-pve"
    built_debs 7.0.14-32
    engine run --use-built-debs "$T/debs"
    assert_rc "run fails" 1 "$(rc)"
    assert_file "the running kernel stays in the menu" "$T/boot/vmlinuz-7.0.14-31-z2p-pve"
    assert_eq "GRUB default is the running kernel" "7.0.14-31-z2p-pve" "$(grub_default)"
    assert_has "safety net reports the menu" "$(elogs)" "kernel(s) in the menu"
}

sc_22() {      # the apt hook starts the engine while apt still holds the dpkg lock: it waits
    : >"$T/real-sleep"
    ( exec 9>"$T/dpkg-lock"; flock 9; /usr/bin/sleep 2 ) &
    engine run --after-apt --use-built-debs "$T/debs"
    assert_rc "run" 0 "$(rc)"
    assert_has "log: waited for apt" "$(elogs)" "apt/dpkg is free again"
    assert_nofile "no failure recorded" "$T/state/last-failure"
    wait
    ( exec 9>"$T/dpkg-lock"; flock 9; /usr/bin/sleep 8 ) &
    APT_WAIT_TRIES=1 engine run --after-apt --use-built-debs "$T/debs"
    assert_rc "busy for too long: the run fails" 1 "$(rc)"
    assert_has "log: says so" "$(elogs | tail -6)" "apt/dpkg is still busy after"
    assert_eq "GRUB default untouched" "7.0.14-31-z2p-pve" "$(grub_default)"
    assert_nofile "old kernels are not touched by that failure" "$T/boot/.trial-hidden/vmlinuz-7.0.14-29-pve"
    kill %1 2>/dev/null; wait 2>/dev/null
}

sc_23() {      # stale old -z2p kernels below the running one: left in the menu even when a run fails
    rm -rf "$T/libmod/7.0.14-29-z2p-pve/updates"      # 29-z2p lost its driver modules: not ready
    add_stock 7.0.2-6-pve 7.0.2-6
    engine run --use-built-debs "$T/debs"
    assert_file "29-z2p stays in the menu" "$T/boot/vmlinuz-7.0.14-29-z2p-pve"
    assert_file "the old stock kernel too" "$T/boot/vmlinuz-7.0.2-6-pve"
    new_stock 7.0.14-32
    built_debs 7.0.14-32
    : >"$T/fail-modules-7.0.14-32-z2p-pve"
    engine run --use-built-debs "$T/debs"
    assert_rc "run fails on the twin's modules, as intended" 1 "$(rc)"
    assert_has "log" "$(elogs | tail -8)" "cmpunlocker modules for 7.0.14-32-z2p-pve were not built"
    assert_eq "GRUB default is the proven kernel" "7.0.14-31-z2p-pve" "$(grub_default)"
    assert_file "after the failure 29-z2p is still in the menu" "$T/boot/vmlinuz-7.0.14-29-z2p-pve"
    assert_file "the old stock kernel too" "$T/boot/vmlinuz-7.0.2-6-pve"
    assert_file "the failed new twin is hidden" "$T/boot/.trial-hidden/vmlinuz-7.0.14-32-z2p-pve"
}

sc_24() {      # the stock kernel gets no driver: it stays out of the menu, the twin is still staged
    new_stock 7.0.14-32
    built_debs 7.0.14-32
    : >"$T/fail-modules-7.0.14-32-pve"
    engine run --use-built-debs "$T/debs"
    assert_rc "run" 0 "$(rc)"
    assert_file "stock kernel stays hidden" "$T/boot/.trial-hidden/vmlinuz-7.0.14-32-pve"
    assert_file "twin staged" "$T/boot/vmlinuz-7.0.14-32-z2p-pve"
    assert_eq "GRUB default" "7.0.14-32-z2p-pve" "$(grub_default)"
    assert_has "gate notes the hidden stock kernel" "$(cat "$T"/state/runs/*/gate.out)" "stock 7.0.14-32-pve is out of the menu"
    assert_has "mail says the stock has no modules" "$(cat "$T/mailbox")" "без модулей"
}

sc_25() {      # the real build path on a fake source tree: --build-only end to end
    command -v patch >/dev/null || { echo "    SKIP  patch(1) not installed here"; return 0; }
    mk_fake_ksrc 7.0.14-31
    engine run --force-kernel 7.0.14-31 --build-only --no-reboot
    assert_rc "build-only" 0 "$(rc)"
    assert_has "log: checkout" "$(elogs)" "pve-kernel 701431a fake commit"
    assert_has "log: patches in the tree" "$(elogs)" "both PCI patches are in the prepared tree"
    assert_eq "build directory of pve-kernel 7.0.14 (not 7.0.14-31)" "proxmox-kernel-7.0.14" "$(cd "$T/ksrc" && find . -maxdepth 1 -type d -name 'proxmox-kernel-*' | sed 's#^./##' | sort -u)"
    assert_has "build dependencies taken from the control of proxmox-kernel-7.0.14" "$(cat "$T/apt-satisfy.log")" "fake-build-essential, fake-cc (>= 8), fake-rust | fake-rust2"
    assert_eq "KREL_EXTRA=-z2p in the checked-out Makefile" "KREL_EXTRA=-z2p" "$(grep -E '^KREL_EXTRA=' "$T/ksrc/Makefile")"
    assert_eq "5 markers in the prepared quirks.c" 5 "$(grep -c 'CMP 170HX' "$T/ksrc/proxmox-kernel-7.0.14/ubuntu-kernel/drivers/pci/quirks.c")"
    assert_has "ALIGN in the prepared setup-bus.c" "$(cat "$T/ksrc/proxmox-kernel-7.0.14/ubuntu-kernel/drivers/pci/setup-bus.c")" "size += ALIGN(r_size, align)"
    assert_file "packages were built" "$T/ksrc/proxmox-kernel-7.0_7.0.14-31_amd64.changes"
    assert_has "rehearsal reported" "$(cat "$T/mailbox")" "репетиция сборки"
    assert_eq "nothing was installed" 0 "$(grep -c "dpkg -i" "$T/dpkg.log" 2>/dev/null || echo 0)"
    assert_eq "no build-deps metapackage is installed (it would conflict with the same-release z2p packages)" 0 "$(grep -c 'build-deps' "$T/dpkg-status")"
    assert_file "the kernel package was built" "$T/ksrc/proxmox-kernel-7.0.14-31-z2p-pve_7.0.14-31_amd64.deb"
    assert_file "the headers package was built" "$T/ksrc/proxmox-headers-7.0.14-31-z2p-pve_7.0.14-31_amd64.deb"
    assert_nofile "no dpkg -i" "$T/dpkg.log"
}

sc_26() {      # the patches no longer apply to the new sources: stop before building anything
    command -v patch >/dev/null || { echo "    SKIP  patch(1) not installed here"; return 0; }
    mk_fake_ksrc 7.0.14-31
    printf '\t\t\tr_size = resource_size(r);\n\t\t\tsize += max(r_size, align2);\n' >"$T/ksrc/submodules/ubuntu-kernel/drivers/pci/setup-bus.c"
    engine run --force-kernel 7.0.14-31 --build-only --no-reboot
    assert_rc "fails" 1 "$(rc)"
    assert_has "says a rebase is needed" "$(elogs)" "does not apply to the 7.0.14-31 sources - it needs a rebase"
    assert_nofile "no build dependencies were installed" "$T/apt-satisfy.log"
    assert_nofile "nothing was built" "$T/ksrc/proxmox-kernel-7.0_7.0.14-31_amd64.changes"
    assert_eq "GRUB untouched" "7.0.14-31-z2p-pve" "$(grub_default)"
    assert_has "mail asks for help" "$(subjects)" "нужна помощь"
}

sc_27() {      # the sources on origin/master do not build that release: nothing is built
    command -v patch >/dev/null || { echo "    SKIP  patch(1) not installed here"; return 0; }
    mk_fake_ksrc 7.0.14-29
    engine run --force-kernel 7.0.14-31 --build-only --no-reboot
    assert_rc "fails" 1 "$(rc)"
    assert_has "says the sources are not there" "$(elogs)" "has no commit for release 7.0.14-31 yet"
    assert_nofile "nothing was built" "$T/mk-build-debs.log"
}

sc_28() {      # the kernel source commit is not local: fetched by hash, else by its tag, else stop
    command -v patch >/dev/null || { echo "    SKIP  patch(1) not installed here"; return 0; }
    mk_fake_ksrc 7.0.14-31
    rm -f "$T/git/commit-d28b7c099eda89b057b35f9d60cfa230ace3adb4"
    engine run --force-kernel 7.0.14-31 --build-only --no-reboot
    assert_rc "fetched by hash" 0 "$(rc)"
    assert_has "log" "$(elogs)" "fetching the kernel source commit d28b7c099eda89b057b35f9d60cfa230ace3adb4"
    rm -f "$T/git/commit-d28b7c099eda89b057b35f9d60cfa230ace3adb4"; : >"$T/git/fetch-sha-fails"
    rm -rf "$T"/state/runs/*
    engine run --force-kernel 7.0.14-31 --build-only --no-reboot
    assert_rc "fetched by its tag" 0 "$(rc)"
    rm -f "$T/git/commit-d28b7c099eda89b057b35f9d60cfa230ace3adb4"; : >"$T/git/ls-remote"; rm -rf "$T"/state/runs/*
    engine run --force-kernel 7.0.14-31 --build-only --no-reboot
    assert_rc "cannot fetch: fails" 1 "$(rc)"
    assert_has "log" "$(elogs | tail -5)" "cannot fetch the kernel source commit"
    assert_nofile "nothing was built" "$T/mk-build-debs.log"
}

sc_29() {      # the build itself fails or its result lacks the patches: reported, nothing installed
    command -v patch >/dev/null || { echo "    SKIP  patch(1) not installed here"; return 0; }
    mk_fake_ksrc 7.0.14-31
    : >"$T/make-deb-fails"
    engine run --force-kernel 7.0.14-31 --build-only --no-reboot
    assert_rc "build failed" 1 "$(rc)"
    assert_has "log names it" "$(elogs)" "the kernel build did not produce proxmox-kernel-7.0_7.0.14-31_amd64.changes"
    assert_has "log shows the tail of make" "$(elogs)" "make: *** [deb] Error 2"
    rm -f "$T/make-deb-fails"; : >"$T/make-drops-patches"; rm -rf "$T"/state/runs/*
    engine run --force-kernel 7.0.14-31 --build-only --no-reboot
    assert_rc "tree without the patches" 1 "$(rc)"
    assert_has "log names it" "$(elogs)" "the local PCI patches are not in the prepared tree proxmox-kernel-7.0.14/ubuntu-kernel"
    rm -f "$T/make-drops-patches"; : >"$T/make-drops-tree"; rm -rf "$T"/state/runs/*
    engine run --force-kernel 7.0.14-31 --build-only --no-reboot
    assert_has "tree missing" "$(elogs)" "the prepared tree proxmox-kernel-7.0.14/ubuntu-kernel is missing"
    rm -f "$T/make-drops-tree"; : >"$T/apt-satisfy-fails"; rm -rf "$T"/state/runs/*
    engine run --force-kernel 7.0.14-31 --build-only --no-reboot
    assert_has "build dependencies failed" "$(elogs)" "cannot install the build dependencies"
    assert_nofile "no packages in any of those" "$T/ksrc/proxmox-kernel-7.0_7.0.14-31_amd64.changes"
}

sc_30() {      # origin/master has moved on to another kernel source without raising KREL: the twin keeps the release's source
    command -v patch >/dev/null || { echo "    SKIP  patch(1) not installed here"; return 0; }
    mk_fake_ksrc 7.0.14-31
    echo "6659ce26cc490d75258e0449f1ffedda58ae438f" >"$T/git/701431a.submodule"       # master's head: the next release's source
    : >"$T/git/commit-6659ce26cc490d75258e0449f1ffedda58ae438f"                     # it could be fetched - it must not be used
    engine run --force-kernel 7.0.14-31 --build-only --no-reboot
    assert_rc "build-only" 0 "$(rc)"
    assert_has "log: the release's commit, not master's head" "$(elogs)" "pve-kernel 701431b fake commit"
    assert_eq "master's head was not checked out" 0 "$(grep -c 'checkout -q 701431a$' "$T/git-calls.log" 2>/dev/null)"
    assert_has "log: says why" "$(elogs)" "origin/master already stands on kernel source 6659ce26c; the twin keeps the release's source d28b7c099"
    assert_eq "the next release's source was not fetched" 0 "$(grep -c 'fetching the kernel source commit 6659ce26c' <<<"$(elogs)")"
    assert_eq "the release's source was asked for" 1 "$(grep -c 'checkout -q --detach d28b7c099eda89b057b35f9d60cfa230ace3adb4' "$T/git-calls.log" 2>/dev/null || echo 0)"
    assert_file "packages were built all the same" "$T/ksrc/proxmox-kernel-7.0.14-31-z2p-pve_7.0.14-31_amd64.deb"
    assert_eq "5 markers in the prepared quirks.c" 5 "$(grep -c 'CMP 170HX' "$T/ksrc/proxmox-kernel-7.0.14/ubuntu-kernel/drivers/pci/quirks.c")"
}

# ---- run ----------------------------------------------------------------------------------------
mkstubs "$BASE/bin"
run_scenario "baseline: status and a run with nothing to do" sc_0
run_scenario "old stock kernels below the running z2p are left alone" sc_0b
run_scenario "apt installed a new stock kernel: hidden, twin built, gated, staged" sc_1
run_scenario "module build fails after the kernel package was installed: safe state, mail" sc_2
run_scenario "the same failure twice: the second mail is suppressed, a new failure mails again" sc_3
run_scenario "gate fails (the quirk is missing from the kernel): hidden, guard disarmed" sc_4
run_scenario "a kernel whose trial failed before is not rebuilt; --force-kernel redoes it" sc_5
run_scenario "builder lock held by dpkg's hook: retried, not a failure" sc_6
run_scenario "packages that need a reboot stage one" sc_7
run_scenario "dry-run changes nothing and sends nothing" sc_8
run_scenario "reboot decisions" sc_9
run_scenario "reboot with a staged trial kernel: gate re-checked, cancelled when the kernel is not ready" sc_10
run_scenario "postboot: trial kernel healthy -> confirmed, guard disarmed" sc_11
run_scenario "postboot: trial kernel up but vLLM down -> not confirmed, guard left armed, mail" sc_12
run_scenario "postboot: booted the old kernel although a new one was staged -> rollback reported" sc_13
run_scenario "postboot: ordinary boots" sc_14
run_scenario "apt hook: starts an engine run when idle, stays silent while a run is active" sc_15
run_scenario "two runs at once: the second one steps aside" sc_16
run_scenario "guard: rolls a trial kernel back, flags it, does not loop" sc_17
run_scenario "gate: running kernel with GATE_SKIP_GUARD, guard section, missing module" sc_18
run_scenario "the running kernel is never hidden, whatever kernel_ready says" sc_19
run_scenario "reboot cancelled by the gate itself" sc_20
run_scenario "--build-only: options and the safe failure on a tree without sources" sc_21
run_scenario "the apt hook fires while apt is busy: the engine waits" sc_22
run_scenario "stale old kernels are left alone, also when a run fails" sc_23
run_scenario "stock kernel without a driver stays out of the menu" sc_24
run_scenario "the real build path on a fake source tree: --build-only end to end" sc_25
run_scenario "patches that no longer apply: stop before building" sc_26
run_scenario "origin/master moved on to another kernel source under the same release: the twin keeps the release's source" sc_30
run_scenario "sources do not build that release: nothing is built" sc_27
run_scenario "kernel source commit not local: by hash, by tag, or stop" sc_28
run_scenario "the build fails or its tree lacks the patches" sc_29

for f in "$BASE"/sc.*/unhandled.log; do
    [ -e "$f" ] || continue
    echo "UNHANDLED STUB CALLS in $f:"; cat "$f"
done
[ -z "$FILTER" ] || echo "(filter: '$FILTER'; ran ${#SCENARIOS[@]} of $(grep -cE '^run_scenario "' "$0") scenarios)"
echo
echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" = 0 ]
