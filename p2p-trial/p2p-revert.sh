#!/bin/bash
# REVERT to production: unload whatever nvidia is loaded (trial or production) and
# modprobe the INSTALLED production modules with the boot defaults (modprobe.d).
# The trial was never installed to /lib/modules, so modprobe always loads production.
# Restarts CT 101 + qwen-intel. Safe to run at any time; also the recovery path after
# a failed trial. A plain reboot achieves the same end state.
set -u
TRIAL=/root/p2p-trial
LOG=$TRIAL/revert.log
say(){ echo "$(date '+%F %T') $*" | tee -a "$LOG"; }
docker(){ pct exec 101 -- docker "$@"; }

say "=== revert to production ==="
if pct status 101 2>/dev/null | grep -q running; then
    docker stop -t 5 qwen-intel >/dev/null 2>&1
    pct stop 101 2>/dev/null
    for i in $(seq 1 30); do pct status 101 2>/dev/null | grep -q stopped && break; sleep 1; done
fi
timeout 120 systemctl stop nvidia-persistenced 2>/dev/null

for m in nvidia_drm nvidia_uvm nvidia_modeset nvidia; do
    modprobe -r "$m" 2>&1 | sed "s/^/  -r $m: /" | tee -a "$LOG"
done
if grep -q '^nvidia ' /proc/modules; then say "WARN: nvidia still loaded"; lsmod | grep nvidia | tee -a "$LOG"; fi

# modprobe reads modprobe.d -> production params (cmp_p2p NOT set -> 0 -> stock).
timeout 480 modprobe nvidia 2>&1 | tee -a "$LOG"
modprobe nvidia-modeset 2>&1 | tee -a "$LOG"
modprobe nvidia-uvm     2>&1 | tee -a "$LOG"
modprobe nvidia-drm     2>&1 | tee -a "$LOG"
sleep 2

say "--- production params (cmp_p2p must be 0) ---"
for p in cmp_p2p cmp_a100_ss cmp_lmr; do echo "$p=$(cat /sys/module/nvidia/parameters/$p 2>/dev/null)"; done | tee -a "$LOG"
say "--- Gen3 retrain ---"
for b in $(lspci -D -d 10de:20c2 | awk '{print $1}'); do
    python3 /root/gen3_retrain.py "$b" 2>&1 | grep -E '^after:' | sed "s/^/  $b /" | tee -a "$LOG"
done
timeout 60 nvidia-smi --query-gpu=index,memory.total,pcie.link.gen.current,pcie.link.width.current \
    --format=csv,noheader 2>&1 | tee -a "$LOG"

rm -f "$TRIAL/ATTEMPTED"
pct start 101 >/dev/null 2>&1
for i in $(seq 1 40); do docker info >/dev/null 2>&1 && break; sleep 2; done
docker start qwen-intel >/dev/null 2>&1 && say "qwen-intel started again (model load ~5 min)"
say "=== revert done; verify HTTP 200 on /v1/models before leaving ==="