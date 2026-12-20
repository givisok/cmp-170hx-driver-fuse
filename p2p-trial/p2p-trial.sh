#!/bin/bash
# FIRST P2P PROBE (bayley road) — load the trial module with cmp_p2p=1 and the
# static-BAR1 registry keys at the CURRENT 32G BAR1.
#
# Safety model (nothing permanent changes):
#   * kernel / GRUB / modprobe.d / initramfs are NOT touched;
#   * the installed production modules under /lib/modules are NOT touched;
#   * the trial .ko live only in /root/p2p-trial/modules and are loaded via insmod
#     with all params on the command line (insmod does not read modprobe.d);
#   * a plain reboot therefore always comes back on production.
# Revert without reboot:  bash /root/p2p-trial/p2p-revert.sh
# Worst case (hang):      power button -> next boot is production (see ATTEMPTED marker).
set -u
TRIAL=/root/p2p-trial
MOD=$TRIAL/modules
LOG=$TRIAL/trial.log
say(){ echo "$(date '+%F %T') $*" | tee -a "$LOG"; }
docker(){ pct exec 101 -- docker "$@"; }

say "=== P2P trial begin: cmp_p2p=1 + RMForceStaticBar1/RMPcieP2PType, 32G BAR1 ==="
mkdir -p "$TRIAL"
echo "attempted $(date -Is)" > "$TRIAL/ATTEMPTED"; sync   # marker BEFORE the risky load

# Free the GPUs: stop the model, then CT 101, then persistenced.
if pct status 101 2>/dev/null | grep -q running; then
    docker stop -t 5 qwen-intel >/dev/null 2>&1
    pct stop 101 2>/dev/null
    for i in $(seq 1 30); do pct status 101 2>/dev/null | grep -q stopped && break; sleep 1; done
fi
timeout 120 systemctl stop nvidia-persistenced 2>/dev/null

# Unload production nvidia.
for m in nvidia_drm nvidia_uvm nvidia_modeset nvidia; do
    modprobe -r "$m" 2>&1 | sed "s/^/  -r $m: /" | tee -a "$LOG"
done
if grep -q '^nvidia ' /proc/modules; then
    say "FAILED to unload nvidia — NOT loading trial. Run p2p-revert.sh"; exit 1
fi

# Load the TRIAL modules via insmod. Every param is explicit (insmod ignores modprobe.d):
#   cmp_a100_ss / cmp_lmr  = the production SM-speed + 80GiB geometry (must keep them)
#   cmp_p2p=1              = the new caps force (the thing under test)
#   registry keys          = production Gen2/Gen3 + the two static-BAR1 keys
REG="RmForceEnableGen2=1;RMPcieLinkSpeed=0x5;RMForceStaticBar1=1;RMPcieP2PType=1"
say "insmod trial nvidia.ko (cmp_p2p=1) ..."
timeout 480 insmod "$MOD/nvidia.ko" cmp_a100_ss=1 cmp_lmr=0x28b cmp_p2p=1 \
    NVreg_RegistryDwords="$REG" 2>&1 | tee -a "$LOG"
rc=${PIPESTATUS[0]}; say "insmod nvidia rc=$rc"
if [ "$rc" != 0 ]; then say "insmod FAILED -> reverting to production"; bash "$TRIAL/p2p-revert.sh"; exit 1; fi
insmod "$MOD/nvidia-modeset.ko" 2>&1 | tee -a "$LOG"
insmod "$MOD/nvidia-uvm.ko"     2>&1 | tee -a "$LOG"
insmod "$MOD/nvidia-drm.ko"     2>&1 | tee -a "$LOG"
sleep 2

say "--- module params ---"
for p in cmp_p2p cmp_a100_ss cmp_lmr; do echo "$p=$(cat /sys/module/nvidia/parameters/$p 2>/dev/null)"; done | tee -a "$LOG"
say "--- nvidia-smi ---"
timeout 60 nvidia-smi --query-gpu=index,name,memory.total,pcie.link.gen.current,pcie.link.width.current \
    --format=csv,noheader 2>&1 | tee -a "$LOG"
say "--- P2P matrix (topo -p2p r) ---"
nvidia-smi topo -p2p r 2>&1 | tee -a "$LOG"
say "--- kernel log: caps force / static BAR1 / P2P ---"
journalctl -k --since "-4 min" --no-pager 2>/dev/null \
    | grep -iE "CMPUNLOCK|forcing PCIe P2P|static.{0,20}bar1|bar1.{0,20}p2p|p2p.{0,30}(cap|support|peer)|RMForceStaticBar1" \
    | tail -40 | tee -a "$LOG"
say "=== trial loaded; GPUs are free. Next: CUDA test, then p2p-revert.sh ==="