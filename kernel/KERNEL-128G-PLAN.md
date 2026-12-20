# 128G BAR1 kernel trial — plan & rollback (after BIOS mod flashed)

Prereq: BIOS mod X99EU31 flashed, MMIO-High = 1 TiB verified
(`/proc/iomem` root window ends `…38ffffffffff`, not `…383fffffffff`).

## Why a kernel build (not gen3-boot / setpci)
The 9902 quirk runs at `pci_fixup_early` on EVERY PCI enumeration, including the
rescan that gen3-boot does. Setting 128G post-boot via setpci would be reverted to
32G by the quirk on the next rescan, and the bridge windows would already be sized
for 32G. So BAR1=128G must come from the quirk itself at enumeration → kernel rebuild.

## The patch (prepared + verified)
`kernel/9902-pci-quirk-cmp170hx-rebar-early-128g.patch` — identical structure to the
32G quirk (+108 lines, same hunk), only values changed:
- CYA 0x2F→0x31 (SIZE 15→17), CFG 0x80000009→0x8000000B (SIZE 9→11),
  REBAR size 15→17, cap check BIT(19)→BIT(21).
- Safety kept: if cap doesn't advertise 128G after unlock, BAR1 stays stock.
- Verified: dry-run + real apply on a copy of the host pve-kernel quirks.c succeeded
  (hunk at 6417, offset 22). Values confirmed in the applied copy.

## Build / trial procedure (host-update mechanism)
The engine applies `patches/kernel/9901-*.patch` + `9902-*.patch` from the pve-kernel
tree, dry-run-gates them (no fuzz), then `make build-dir-fresh` + `make deb`.
1. In the pve-kernel tree, replace `patches/kernel/9902-…-32g.patch` with the 128G
   variant (keep 9901 — it sizes the PLX/bridge windows, needed for 3×128G).
2. Build a trial kernel. To keep a fallback, build it under a distinguishing
   `KREL_EXTRA` (e.g. `-z2p128g`) so it is a SEPARATE GRUB entry and the current
   `-z2p` kernel stays installed as the rollback. (Engine normally forces `-z2p`;
   override for this trial build.)
3. Build cmpunlocker modules for the trial kernel (`cmpunlocker-kernel-modules
   --kernel <trial>`); the trial module must also carry 0016 (cmp_p2p) for P2P.
4. prereboot-gate.sh must pass (modules, initrd, GRUB, guard). Enable
   kernel-trial-guard.timer, write /etc/kernel-trial-guard.env (NEW=trial, OLD=current).
5. Reboot into the trial kernel. Confirm within TRIAL_CONFIRM_MIN if healthy.

## Rollback
- **Boots but broken / not confirmed:** kernel-trial-guard fires ~20 min after boot,
  moves the trial kernel out of /boot and reboots into the previous `-z2p`. Automatic.
- **Manual:** boot the previous `-z2p` GRUB entry (it stays installed), or
  `postboot-confirm.sh` / guard revert.
- **Residual risk — hang BEFORE systemd:** the guard cannot run then, and if the trial
  is GRUB default the next boot retries it (hang loop) → needs physical power button /
  console. The BAR1 quirk only programs REBAR regs; a pre-systemd hang is unlikely
  (PCI resource shortage degrades gracefully, not a hang) but NOT zero. Mitigation
  option: boot the trial via **kexec** (GRUB default stays the old kernel, so a hang →
  power button → old kernel), at the cost of kexec device-state quirks. Decide at trial.
- This is a kernel change on a headless rig: agree the recovery path (power button /
  temporary display card) BEFORE rebooting.

## After the trial kernel is up
1. Verify BAR1 = 128G on all 3 (`lspci -vvv … Region 1 [size=128G]`), MMIO window 1T,
   no AER, Gen3 x16, SM full, 80G, vLLM HTTP 200.
2. Load the trial module with `cmp_p2p=1` + `RMForceStaticBar1=1` + `RMPcieP2PType=1`
   (p2p-trial.sh path) and run the alias-proof peer copy — expect MATCH now that the
   static BAR1 reaches the firmware at top of 80G.
3. If P2P works: plan NemoChonk TP2 with P2P. If not: revert, reassess.

## Status
- 128G quirk patch: DONE, verified applies.
- BIOS mod: downloaded + verified (see ../x99ews-bios-mod/VERIFICATION.md); user to flash.
- Kernel build/trial: NOT started (waits for BIOS flash + user go).