#!/bin/bash
# P2P probe at BAR1=128G (trial kernel 32-z2p128g): cmp_p2p=1 WITH static-BAR1 keys.
# At 32G static BAR1 the GSP boot failed 0x65 (firmware at top of 80G beyond 32G).
# At 128G the static 1:1 BAR1 reaches the firmware -> GSP should boot and peer copy
# should MATCH. insmod + alias-proof peer copy + revert to production in one script.
# Nothing permanent: trial .ko only in /root/p2p-trial/modules, loaded via insmod;
# a reboot always comes back on the production module (modprobe.d, cmp_p2p=0).
set -u
TRIAL=/root/p2p-trial; MOD=$TRIAL/modules; LOG=$TRIAL/trial-128g.log
say(){ echo "$(date '+%F %T') $*" | tee -a "$LOG"; }
docker(){ pct exec 101 -- docker "$@"; }

say "=== P2P probe 128G: cmp_p2p=1 + RMForceStaticBar1/RMPcieP2PType, BAR1=128G ==="
echo "attempted-128g $(date -Is)" > "$TRIAL/ATTEMPTED"; sync

if pct status 101 2>/dev/null | grep -q running; then
    docker stop -t 5 qwen-intel >/dev/null 2>&1
    pct stop 101 2>/dev/null
    for i in $(seq 1 30); do pct status 101 2>/dev/null | grep -q stopped && break; sleep 1; done
fi
timeout 120 systemctl stop nvidia-persistenced 2>/dev/null
for m in nvidia_drm nvidia_uvm nvidia_modeset nvidia; do
    modprobe -r "$m" 2>&1 | sed "s/^/  -r $m: /" | tee -a "$LOG"
done
if grep -q '^nvidia ' /proc/modules; then say "FAILED to unload nvidia — not loading trial"; exit 1; fi

REG="RmForceEnableGen2=1;RMPcieLinkSpeed=0x5;RMForceStaticBar1=1;RMPcieP2PType=1"
say "insmod trial nvidia.ko cmp_p2p=1 + static-BAR1 (128G) ..."
timeout 480 insmod "$MOD/nvidia.ko" cmp_a100_ss=1 cmp_lmr=0x28b cmp_p2p=1 \
    NVreg_RegistryDwords="$REG" 2>&1 | tee -a "$LOG"
rc=${PIPESTATUS[0]}; say "insmod nvidia rc=$rc"
if [ "$rc" != 0 ]; then say "insmod FAILED -> reverting to production"; bash "$TRIAL/p2p-revert.sh"; exit 1; fi
insmod "$MOD/nvidia-modeset.ko" 2>&1 | tee -a "$LOG"
insmod "$MOD/nvidia-uvm.ko"     2>&1 | tee -a "$LOG"
insmod "$MOD/nvidia-drm.ko"     2>&1 | tee -a "$LOG"
nvidia-modprobe 2>/dev/null
sleep 2

say "--- params ---"
for p in cmp_p2p cmp_a100_ss cmp_lmr; do echo "$p=$(cat /sys/module/nvidia/parameters/$p 2>/dev/null)"; done | tee -a "$LOG"
say "--- nvidia-smi ---"
timeout 60 nvidia-smi --query-gpu=index,memory.total,pcie.link.gen.current,pcie.link.width.current \
    --format=csv,noheader 2>&1 | tee -a "$LOG"
say "--- P2P matrix (topo -p2p r) ---"
nvidia-smi topo -p2p r 2>&1 | tee -a "$LOG"
say "--- kernel log: caps force / static BAR1 / P2P / GSP ---"
journalctl -k --since "-4 min" --no-pager 2>/dev/null \
    | grep -iE "CMPUNLOCK|forcing PCIe P2P|static.{0,20}bar1|bar1.{0,20}p2p|p2p.{0,30}(cap|peer)|RMForceStaticBar1|Booter|0x65|POST-WRITE SS0" \
    | tail -30 | tee -a "$LOG"

# CUDA canAccessPeer + alias-proof peer copy in a side container (qwen-intel stays stopped).
pct start 101 >/dev/null 2>&1
for i in $(seq 1 40); do docker info >/dev/null 2>&1 && break; sleep 2; done
say "--- CUDA P2P test (canAccessPeer + peer copy) ---"
timeout 240 pct exec 101 -- docker run --rm --runtime=nvidia --entrypoint python3 \
    -v /root/p2p-test.py:/p2p-test.py:ro vllm-jump-test:f8d35134 /p2p-test.py 2>&1 | tee -a "$LOG"

say "=== 128G probe done; reverting to production ==="
bash "$TRIAL/p2p-revert.sh"