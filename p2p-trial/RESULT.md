# P2P first probe — bayley static-BAR1 road (2026-12-20)

Branch `p2p-bayley-trial`. Goal: test whether BAR1 P2P can be enabled on the 3× CMP
170HX 80G rig **without a kernel change** (the user wants to avoid the boot-path /
disassembly risk). Verdict: **NOT viable at the current 32G BAR1.**

## What was prepared
- `driver/patches/0016-p2p-caps-force.patch` — opt-in module param `cmp_p2p`
  (default 0 = stock). At `cmp_p2p=1` it forces `pcieP2PRead/WriteCaps = OK` for
  CMP device IDs in `gpu.c:_gpuInitPcieP2PCapability`, so the BAR1 P2P path restored
  by the already-present `0011/0013/0015` can be selected. Param defined in
  `nv-pci.c` next to `cmp_lmr`. Written for **615.71.09** (bayley's own `0007` does
  not apply — his base is 610.43.x and 615 adds a `bPcieP2PSkipChipsetCheck` line).
  Wired into `build.sh` PATCH_ORDER + `constants.yaml` (`p2p_caps_force`);
  `read-constants.py` passes.
- `driver/build-trial.sh` — `build.sh` cut before `depmod`, `INSTALL_MOD_DIR`
  redirected to `/root/p2p-trial/modules`. Builds the trial modules **without**
  depmod / initramfs / install-to-`/lib/modules` / module-reload, so production is
  untouched.
- `p2p-trial.sh` / `p2p-revert.sh` / `p2p-test.py` — load the trial via `insmod`
  (all params on the command line, never persisted), revert by `modprobe`-ing the
  installed production modules. Nothing permanent changes, so a reboot always
  recovers.

## The probe (run ~12:53 MSK, user authorised reboots)
Loaded the trial module with
`cmp_p2p=1 cmp_a100_ss=1 cmp_lmr=0x28b` and
`NVreg_RegistryDwords="RmForceEnableGen2=1;RMPcieLinkSpeed=0x5;RMForceStaticBar1=1;RMPcieP2PType=1"`,
BAR1 left at 32G, kernel unchanged.

**Result: GSP boot FAILED on GPU2 (09:00.0, ec61).** Booter status `0x65`,
falcon-halt timeout; `insmod` stuck D-state in `wait_for_device_probe`.

**Cause:** `RMForceStaticBar1=1` maps BAR1 1:1 over only its 32G, but the
firmware / WPR region sits at the **top of the 80G VRAM** (`wprEnd ~ 0x13f7700000`).
That is beyond the 32G static BAR1, so the booter cannot reach it — the same class
as the old "LMR lowered to 64G while firmware at top of 80G" `0x65` hang.

## Recovery
System stayed **alive** (no power button needed). `sync; reboot -f` silently NO-OP'd
(the systemd reboot wrapper while nvidia was D-state); what worked was
`sync; echo b > /proc/sysrq-trigger` (kernel.sysrq=438). Real reboot confirmed by
`uptime -s` changing. Production came back: `cmp_p2p` absent, `cmp_lmr=0x28b`,
P2P matrix GNS again. The trial had explicitly `docker stop`'d qwen-intel, so it was
started by hand after the reboot.

## Conclusion
bayley's static-BAR1 P2P needs **BAR1 ≥ top-of-VRAM** so the firmware is reachable.
On these 80G cards that means **≥80G → 128G BAR1**, i.e. editing kernel quirk
`9902-...-rebar-early-32g.patch` (32G→128G) plus address-space headroom
(3×128G at 256G stride ≈ 768G; `pci=hpmmioprefsize` + BIOS MMIO window). That is a
**kernel / boot change** — precisely the risk this probe was meant to avoid. The
no-kernel-change path cannot work with static BAR1.

Not worth it for the ~0 gain on the current PP=3 / PP3 serving. `0016` stays ready
on this branch if a 4th-card TP plan ever justifies the kernel BAR1 change.