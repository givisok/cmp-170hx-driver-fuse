#!/bin/bash
# Install the 128G trial kernel + production modules, arm the trial guard, run the
# pre-reboot gate, and restore the pve-kernel tree for host-update. DOES NOT REBOOT.
# Run only after build-128g-trial.sh produced the debs.
set -euo pipefail
NEW=7.0.14-32-z2p128g-pve
OLD=7.0.14-32-z2p-pve
STOCK=7.0.14-32-pve
WORK=/root/kernel-128g-trial
cd /root/kernel-p2p/pve-kernel

echo "== 0. pause host-update during the trial (re-enable after)"
systemctl disable --now host-update.timer host-update-reboot.timer 2>&1 | sed 's/^/  /' || true

echo "== 1. install trial kernel"
ls proxmox-kernel-${NEW}_*.deb
dpkg -i proxmox-kernel-${NEW}_*.deb 2>&1 | tail -6

echo "== 2. headers (purge then force-conflicts, trap 6)"
dpkg --purge proxmox-headers-${NEW} 2>/dev/null || true
dpkg --force-conflicts -i proxmox-headers-${NEW}_*.deb 2>&1 | tail -4

echo "== 3. production cmpunlocker modules for the trial kernel (trap 4)"
cmpunlocker-kernel-modules --kernel "${NEW}" 2>&1 | tail -8
cmpunlocker-kernel-modules --check 2>&1 | tail -4
echo "--- nvidia.ko present: $(find /lib/modules/${NEW}/updates -name nvidia.ko 2>/dev/null)"

echo "== 4. build-deps meta out, apt clean (trap 5 / gate 8)"
apt-get remove -y proxmox-kernel-7.0-build-deps 2>&1 | tail -3 || true
apt-get check 2>&1 | tail -3

echo "== 5. GRUB"
update-grub 2>&1 | tail -4
echo "--- first menu entry kernel:"
awk '/^menuentry .Proxmox VE GNU\/Linux. --class/,/^\}/ { if (match($0, /vmlinuz-[^ ]*/)) { print substr($0, RSTART, RLENGTH); exit } }' /boot/grub/grub.cfg

echo "== 6. trial guard env (NEW=trial, OLD=production rollback, STOCK=stock release)"
cat > /etc/kernel-trial-guard.env <<EOF
# written for the 128G BAR1 trial $(date -Is)
NEW_KERNEL=${NEW}
OLD_KERNEL=${OLD}
STOCK_KERNEL=${STOCK}
MARK=${WORK}/kernel-confirmed
STATE=/var/lib/host-update
EOF
cat /etc/kernel-trial-guard.env
rm -f "${WORK}/kernel-confirmed"   # no stale marker
systemctl daemon-reload
systemctl enable kernel-trial-guard.timer 2>&1 | sed 's/^/  /'

echo "== 7. pre-reboot gate"
WORK="${WORK}" bash /root/prereboot-gate.sh "${NEW}" "${OLD}"
gate_rc=$?
echo "gate rc=${gate_rc}"
[ "${gate_rc}" = 0 ] || { echo "GATE FAILED — not restoring tree, not rebooting. Investigate."; exit 1; }

echo "== 8. restore pve-kernel tree for host-update (origin/master + 32G + -z2p)"
git checkout -- Makefile
git checkout -q origin/master
sed -i 's/^KREL_EXTRA=.*/KREL_EXTRA=-z2p/' Makefile
git -C submodules/ubuntu-kernel checkout -q --detach 5b3f7e3463053e4949970b7e3f52add76637f190
rm -f patches/kernel/9902-pci-quirk-cmp170hx-rebar-early-128g.patch
cp "${WORK}/9902-32g.bak" patches/kernel/9902-pci-quirk-cmp170hx-rebar-early-32g.patch
echo "--- restored: HEAD=$(git rev-parse --short HEAD) KREL=$(grep ^KREL_EXTRA Makefile) patches:"
ls patches/kernel/ | grep -E '9901|9902'

echo "== INSTALL+GATE DONE. Trial kernel installed, guard armed, tree restored."
echo "== NEXT (separate, with user go): reboot into ${NEW}; confirm within 20 min."