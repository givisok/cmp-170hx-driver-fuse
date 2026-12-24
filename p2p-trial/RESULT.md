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

## Second probe — caps force WITHOUT static BAR1 (14:13 MSK)
To test whether P2P could work without the kernel change, loaded the trial module
with `cmp_p2p=1` but **without** `RMForceStaticBar1`/`RMPcieP2PType` (32G BAR1,
kernel unchanged). Boot was fine (no 0x65). Result:
- `canAccessPeer` = **True on all 6 directions**; `cudaDeviceEnablePeerAccess` rc=0.
- **peer copy 0->1 = MISMATCH at only 1.61 GB/s** → the P2P data path CORRUPTS data.

This is bayley's warned failure mode: caps forced, but the path does not carry
traffic correctly. Without static BAR1 the BAR1 peer-PTEs point at the wrong place
→ **silent corruption**. DANGEROUS for serving (wrong outputs). So `cmp_p2p=1`
without static BAR1 must NOT be used for production.

## Conclusion
- Static BAR1 at 32G on 80G cards breaks GSP boot (0x65): firmware at top of 80G is
  beyond the 32G BAR1.
- Caps force without static BAR1 advertises P2P but corrupts peer copies.
- **Working P2P therefore requires bayley static-BAR1, which on these 80G cards needs
  BAR1 ≥ top-of-VRAM → 128G** (current `REBAR_cap=0xffc00` advertises only to 32G;
  GA100/A100 silicon supports 128G, to be confirmed). That means editing kernel quirk
  `9902-...-rebar-early-32g.patch` (32G→128G: CYA 0x2F→0x31, CFG 0x80000009→0x8000000B,
  REBAR size 15→17, cap check BIT(19)→BIT(21)) plus address-space headroom
  (3×128G ≈ 768G; `pci=hpmmioprefsize` + BIOS MMIO window). A **kernel / boot change**
  with a residual pre-systemd-hang risk (kernel-trial-guard does not cover it; no
  console/IPMI).
- The no-kernel-change path does NOT give working P2P.

Target model: **NemoChonk-Nano-95B-A7B-Preview** (ninjas28/Mistral5-vLLM-CMP170HX,
TP2). It boots without P2P (NCCL SHM, slower); P2P is for the LL/CE all-reduce speed.
Decision pending: accept the 128G kernel change for working P2P, or run NemoChonk
without P2P. `0016` stays on this branch; do NOT enable cmp_p2p without static BAR1.

## Outcome — the 128 GB BAR1 kernel, P2P at Gen3 (2026-12-20 evening)
- BIOS mod X99EU31 flashed (the MMIO-high aperture is 1 TiB); the trial kernel `7.0.14-32-z2p128g-pve`
  built (`kernel/build-128g-trial.sh`), installed (`kernel/install-128g-trial.sh`) and booted 19:24 MSK:
  BAR1 = 128 GB on all three cards, Gen3 x16 on all three.
- The module for it built with `0016` (`cmp_p2p`):
  `CMPUNLOCKER_REPO=/root/cmpunlocker-128g-trial/driver cmpunlocker-kernel-modules --kernel 7.0.14-32-z2p128g-pve --force`.
- The load made conditional (`host/nvidia-load-hook`, wired by `/etc/modprobe.d/cmp-nvidia-load.conf`):
  the P2P keys only on a `*z2p128g*` kernel, stock parameters on any other — the 32 GB rollback kernel
  stays safe.
- Cold boot 19:46 MSK: Gen3 x16 ×3, `cmp_p2p=1`, `topo -p2p r` OK ×6, `BooterLoad status=0x0` ×3.
  `p2p-trial-128g.sh` and `p2p-bw.py` (256 MiB × 30, all six pairs): every copy MATCH,
  10.2–13.2 GB/s a pair (the average 11.2; 1.6 at Gen2).
- The kernel has been the host's running one since then (`uname -r` checked on 2026-12-24).
