#!/bin/bash
# Read-only state report of the GPU host (kernel, driver, cards, CTs). Safe to run any time.
echo "== host =="; uptime; date -u +%FT%TZ; date +"%F %T %Z"
echo "== kernel =="; uname -r; cat /proc/cmdline
echo "== microcode =="; journalctl -b -k --no-pager | grep -i "microcode" | head -4
echo "== nvidia module =="; head -1 /proc/driver/nvidia/version
for p in cmp_a100_ss cmp_lmr; do printf '%s=%s\n' "$p" "$(cat /sys/module/nvidia/parameters/$p 2>&1)"; done
modinfo nvidia 2>/dev/null | grep -E '^(filename|version|vermagic):'
lsmod | grep -E '^nvidia|^cmp_' | awk '{print $1,$3}'
echo "== builder --check =="; cmpunlocker-kernel-modules --check
echo "== nvidia-smi =="; nvidia-smi --query-gpu=index,name,pci.bus_id,memory.total,pcie.link.gen.current,pcie.link.width.current,power.limit,persistence_mode,clocks.max.sm --format=csv
echo "== gpu_regs =="; timeout 30 python3 /root/a100-work/gpu_regs.py
echo "== kernel/NVRM key lines (this boot, counted) =="
journalctl -b -k --no-pager | grep -E "BAR1 REBAR programmed|CMP BAR1: final size|A100 SS unlock|BooterLoad status|POST-WRITE SS0|A100 WPR2|NVRM: Xid|GPU at 0000|GPU failed" \
    | sed -E 's/^.{16}//; s/[0-9a-f]{4}:[0-9a-f]{2}:[0-9a-f]{2}\.[0-9]/BDF/g' | sort | uniq -c
echo "== kernel errors (prio <= err) =="; journalctl -b -k -p err --no-pager | tail -12
echo "== gen3 =="; printf 'gen3.service: %s\n' "$(systemctl is-active gen3.service)"; tail -14 /var/log/gen3.log
echo "== failed units =="; systemctl --failed --no-legend
echo "== CTs =="; pct list
echo "== gpu panel =="; /usr/local/sbin/pve-gpu-panel status 2>&1 | grep -E "installed|patched|last install"
echo "== pve =="; pveversion
