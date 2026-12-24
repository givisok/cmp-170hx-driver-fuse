#!/bin/bash
# Build the 128G BAR1 TRIAL kernel on the SAME base as production (release 32).
#   pve-kernel 96e00c2 (bump 7.0.14-32) + submodule d28b7c099 (Proxmox-7.0-20261116)
#   KREL_EXTRA=-z2p128g  ->  proxmox-kernel-7.0.14-32-z2p128g-pve (separate GRUB entry)
# Only the BAR1 quirk changes (9902 32G -> 128G); 9901 kept. Production 32-z2p stays
# installed as the rollback. This script does NOT install/reboot — build only.
set -euo pipefail
cd /root/kernel-p2p/pve-kernel

PVE32=96e00c2c33d0d5f20381742dd88096c1038fdb55
SUB32=d28b7c099eda89b057b35f9d60cfa230ace3adb4
PATCH128=/root/kernel-128g-9902.patch          # scp'd from the repo
WORK=/root/kernel-128g-trial
mkdir -p "$WORK"

echo "== save restore state (to leave the tree clean for host-update afterwards)"
{
  echo "HEAD_BEFORE=$(git rev-parse HEAD)"
  echo "KREL_BEFORE=$(grep -E '^KREL_EXTRA' Makefile || true)"
} > "$WORK/restore-state.txt"
cp -p patches/kernel/9902-pci-quirk-cmp170hx-rebar-early-32g.patch "$WORK/9902-32g.bak" 2>/dev/null || true
cat "$WORK/restore-state.txt"

echo "== checkout release 32 (Makefile is dirty from last build -> reset it first)"
git checkout -- Makefile
git checkout -q "$PVE32"
git log --oneline -1
git -C submodules/ubuntu-kernel checkout -q --detach "$SUB32"
git -C submodules/ubuntu-kernel log --oneline -1
git submodule update --init --depth 1 submodules/zfsonlinux 2>&1 | tail -2 || true

echo "== swap 9902: 32G out, 128G in (only ONE 9902 may be present)"
rm -f patches/kernel/9902-pci-quirk-cmp170hx-rebar-early-32g.patch
cp "$PATCH128" patches/kernel/9902-pci-quirk-cmp170hx-rebar-early-128g.patch
ls patches/kernel/ | grep -E '9901|9902'

echo "== KREL_EXTRA=-z2p128g"
sed -i 's/^KREL_EXTRA=.*/KREL_EXTRA=-z2p128g/' Makefile
grep -E '^KREL_EXTRA|^KREL=' Makefile

echo "== GATE: dry-run both patches on the release-32 submodule (no fuzz/reject allowed)"
(
  cd submodules/ubuntu-kernel
  for p in ../../patches/kernel/9901-*.patch ../../patches/kernel/9902-*.patch; do
    echo "--- dry-run $p"
    patch --dry-run --batch -p1 < "$p"
  done
)
echo "== dry-run gate PASS"

echo "== make build-dir-fresh"
make build-dir-fresh 2>&1 | tee "$WORK/build-dir-fresh.log"
if grep -E "FAILED|fuzz|\.rej" "$WORK/build-dir-fresh.log"; then
  echo "ABORT: patch application reported FAILED/fuzz/rej"; exit 1
fi
echo "== CMP 170HX count in built quirks.c (expect 5):"
grep -c "CMP 170HX" proxmox-kernel-7.0.14/ubuntu-kernel/drivers/pci/quirks.c
echo "== 128G markers in built quirks.c:"
grep -E "programmed to 128GB|REBAR_SIZE_128G" proxmox-kernel-7.0.14/ubuntu-kernel/drivers/pci/quirks.c | head

echo "== build deps (same release 32 already installed -> apt-get satisfy, trap 13)"
CTRL=$(ls proxmox-kernel-7.0.*/debian/control | head -1)
# full multi-line Build-Depends value: from the field line until the next non-continuation line
BD=$(awk '/^Build-Depends:/{sub(/^Build-Depends:[ \t]*/,"");buf=$0;getline;while($0~/^[ \t]/){sub(/^[ \t]+/," ");buf=buf $0;getline}print buf;exit}' "$CTRL")
echo "Build-Depends: ${BD:0:160}..."
apt-get -y -o Debug::NoLocking=1 satisfy "$BD" 2>&1 | tail -8

echo "== starting make deb at $(date) (nice 15)"
nohup nice -n 15 make deb > "$WORK/build.log" 2>&1 &
echo "make deb PID=$! log=$WORK/build.log"
echo "== BUILD LAUNCHED. Packages ready when proxmox-kernel-7.0_*_amd64.changes appears."