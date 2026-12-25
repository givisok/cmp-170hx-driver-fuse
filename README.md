# cmp-170hx-driver-fuse

**English** | [Русский](README.ru.md)

> **Read this first: the cards must be fuse-burned.** Everything in this repository is built for
> NVIDIA CMP 170HX cards **after the OTP fuse burn** (a commercial unlock; the burn itself is not part
> of this repository, and it cannot be undone — OTP fuses are written once). The burn is what turns a
> stock card (8 GiB, 74 SM, PCIe Gen1/Gen2) into the hardware described below: 80 GiB of HBM2e,
> 106–112 SM, PCIe Gen3 and full SM throughput. On an unburned card none of the results, module
> options or boot fixes documented here apply — that is a different, far more modest configuration
> (64 GiB, 74 SM, Gen2).

Patched NVIDIA driver and boot fixes for a rig of **3× NVIDIA CMP 170HX (GA100)** after a commercial
OTP fuse burn: 80 GiB of HBM2e per card, 106–112 SM, PCIe Gen3 x16, full SM throughput, and **P2P
between the cards over BAR1** (since 2026-12-20).

Everything here runs on the Proxmox host right now (2026-12-25): nvidia-open **615.71.09** + modules
from [amoghmunikote/cmpunlocker v0.5](https://github.com/amoghmunikote/cmpunlocker) with local patches,
and a self-built kernel `7.0.14-36-z2p128g-pve` — the `-z2p` kernel with its BAR1 quirk at 128 GB
instead of 32 GB, which is what P2P needs; `7.0.14-32-z2p128g-pve` stays installed as the rollback.
Kernel updates are automatic again since 2026-12-25 (`host/update/`): the engine builds the 128 GB
twin with P2P for every new stock release, gates it and reboots in the night window. The pause of
2026-12-20 … 12-24 and what the first passes found are in
[docs/host-update-20261225.md](docs/host-update-20261225.md).

## Result

Read from the host on 2026-12-24 (`nvidia-smi`, `lspci`, `nvidia-smi topo -p2p r`, the gen3 log).
The SM counts and the matmul figures are the measurements of 2026-11-29 (the two factory-x16 cards)
and 2026-12-04 (the third card, on its CMP path).

| | GPU0 — `05:00.0` | GPU1 — `06:00.0` | GPU2 — `09:00.0` |
|---|---|---|---|
| Card | CMP 170HX (`10de:20c2`) | CMP 170HX (`10de:20c2`) | CMP 170HX (`10de:20c2`) |
| UUID | `GPU-2f74a495…` | `GPU-295351c7…` | `GPU-ec614963…` |
| Memory (nvidia-smi / CUDA) | 81920 MiB / 79 GiB | 81920 MiB / 79 GiB | 81920 MiB / 79 GiB |
| SM | 112 | 106 | 110 |
| PCIe | Gen3 x16 | Gen3 x16 | Gen3 x16 |
| Max SM clock / power limit | 1695 MHz / 250 W | 1695 MHz / 250 W | 1695 MHz / 250 W |
| matmul 8192² fp16 | ~212 TFLOPS | ~214 TFLOPS | ~212 TFLOPS |
| BAR1 | 128 GB | 128 GB | 128 GB |
| P2P with | GPU1, GPU2: OK | GPU0, GPU2: OK | GPU0, GPU1: OK |

Before all this: the third card computed **23× slower** while it carried an A100 VBIOS (9.2 TFLOPS,
an 8192² matmul in 119 ms instead of 5.1 ms) and ran at x8; on the CMP pair a program could only use
63 GiB out of 80; P2P did not work at all. Now all three cards are alike (~212 TFLOPS, 79 GiB,
Gen3 x16) and see one another: every peer copy is correct, 10.2–13.2 GB/s a pair.

Two things are not what they look like. For about 2.5 minutes after power-on `nvidia-smi` shows
**Gen2** on all three cards — the CMP cards enumerate at Gen1, the driver trains Gen2, and
`gen3.service` retrains them to Gen3; not a fault. And CUDA numbers the three identical cards by
SM count (`cuda[0]` = the 112-SM card, `cuda[1]` = 110, `cuda[2]` = 106), not by slot: set
`CUDA_DEVICE_ORDER=PCI_BUS_ID` for any per-card measurement.

## What is in here

```
README.md                        this file, in English
README.ru.md                     the same in Russian: what was done, how it works, how to reproduce
LICENSE                          GPL-2.0 (the base project, cmpunlocker, is GPL-2.0)
cmpunlocker/                     driver working tree (= /root/cmpunlocker-0.5 on the host)
  driver/patches/                all patches against open-gpu-kernel-modules 615.71.09
  driver/build.sh                module build (80gb profile by default)
  common/constants.yaml          memory profiles; the read-constants.py validator depends on it
  LOCAL-CHANGES.md               how this tree differs from upstream v0.5
kernel/                          patches for the Proxmox kernel (z2p: 9901, 9902 at 32 GB; 9902 at 128 GB — the P2P kernel)
                                 and a Makefile fix, the 128 GB kernel's build and install scripts
host/                            what lives on the host: services, boot scripts, modprobe.d
  HOST-README.md                 host operations documentation: history, traps, upgrades
  nvidia-load-hook              the conditional module load: the P2P keys only on a *z2p128g* kernel
a100/                            tools used to find and fix the SM speed of the A100 card
p2p-trial/                       the P2P probes: the 32 GB attempts, the 128 GB one, the bandwidth test; RESULT.md
bench/gpubench.py                SM throughput measurement per card
bench/pciebench.py               PCIe bandwidth per card (not yet run on the rig)
docs/
  a100-sm-speed-unlock.md        why the card was slow and how it is fixed
  memory-80g-cmp.md              why the CMP pair had 63 GiB and how it became 79
  rig-and-history.md             hardware, topology, timeline from stock to the current state
  boot-logs/                     boot logs: the working path, failed attempts, the card swap test
```

The documents under `docs/`, `host/`, `a100/` and `kernel/` are written in Russian.

## What we did

The short version; details in [docs/rig-and-history.md](docs/rig-and-history.md).

1. **Starting point.** 3× CMP 170HX: 8 GiB, 74 SM, PCIe Gen1/Gen2. A fuse scan (2026-11-14) showed
   that some blocks were disabled by SKU segmentation and some were defective.
2. **Driver for unburned cards.** cmpunlocker v0.5 + local patches: 64 GiB, BAR1 32 GB (kernel quirks
   9901/9902, `-z2p` build), Gen2 retrain, automatic module rebuilds for new kernels.
3. **Fuse burn.** First we finished the memory ourselves (64 → 80 GiB), then gave the cards to a
   service ("the maximum possible"): the result is 112/106/106 SM, 80 GiB everywhere, Gen3 fuses on
   the 0x20c2 pair, and one card (ec61) fully re-strapped as an A100 PCIe 80GB.
4. **Rebuild for the new state.** The scrameta/cmpunlocker_fused fork did not fit (a broken patch +
   Booter 0x29 on the burned cards). Stayed on v0.5: 80gb profile, Gen3 values in `pcie-gen2.patch`,
   a boot-time BAR1 fix for the A100 card (the BIOS does not lay out its BARs), Gen3 retrain of the
   CMP pair.
5. **Symptom.** The model became much slower: the A100 card delivers 9.2 TFLOPS.
6. **Diagnosis.** The card's SM speed is throttled: the `FEATURE_OVERRIDE_SM_SPEED` registers
   (SS0 `0x82381c` / SS1 `0x823820`) are 0 on stock, while on the CMP pair the cmpunlocker patch
   writes `0x88888888` / `0x8` there. The write is protected by PLM, which can only be opened through
   the SEC2 bootloader.
7. **Fix.** Module parameter `cmp_a100_ss=1`: before the GSP is loaded we open the needed PLMs with
   the same mechanism cmpunlocker uses, restore WPR2, write SS0/SS1 — and the card boots normally.
8. **Verification.** Cold boot, 214 TFLOPS measured, vLLM on the three cards comes up by itself.
9. **Memory on the CMP pair (63 → 79 GiB).** The driver takes the memory size from the
   `NV_PFB_PRI_MMU_LOCAL_MEMORY_RANGE` register, and 64 GiB was written there following the profile
   for unburned cards. Parameter `cmp_lmr=0x28b` (80 GiB, like a real A100) + a full-size pattern
   memory test. Details in [docs/memory-80g-cmp.md](docs/memory-80g-cmp.md).
10. **The third card back as a CMP (2026-12-04).** The re-strapped card ran at x8 — a defect of
   the card itself: the AC-coupling capacitors on the lanes of its edge connector (proven by
   swapping cards on 11-27/28: x4 in a slot where a CMP gives x16). The missing ones were
   re-soldered and the card's own CMP 170HX VBIOS put back: all three cards are `10de:20c2`
   again, the card is Gen3 x16 (11.85/13.07 GB/s host↔card, bit-exact), and on the CMP path it
   has 110 SM (106 on the A100 path), 79 GiB, 212 TFLOPS. `cmp_a100_ss=1` stays in the module
   options, dormant.
11. **P2P between the cards (2026-12-20).** It takes three things at once: a BIOS mod that
   widens the MMIO window to 1 TiB, a kernel whose quirk `9902` sizes BAR1 at **128 GB** instead of
   32 (`7.0.14-32-z2p128g-pve`), and the module loaded with `cmp_p2p=1` **together with** static BAR1
   (`RMForceStaticBar1=1`, `RMPcieP2PType=1`). With less it does not merely fail: static BAR1 on a
   32 GB kernel hangs the GSP boot (`0x65`), and `cmp_p2p=1` without static BAR1 advertises P2P but
   corrupts peer copies. So the load is conditional — `host/nvidia-load-hook` gives the P2P keys only
   to a `*z2p128g*` kernel and stock parameters to every other one, which keeps the 32 GB rollback
   kernel safe. Result at Gen3 x16: `nvidia-smi topo -p2p r` OK in all six directions, every peer copy
   correct, 10.2–13.2 GB/s a pair (1.6 GB/s at Gen2). Plan and rollback:
   [kernel/KERNEL-128G-PLAN.md](kernel/KERNEL-128G-PLAN.md); the probes and their story:
   [p2p-trial/RESULT.md](p2p-trial/RESULT.md).

## How it boots

Cards are looked up by device id, so they can sit in any slot.

```
BIOS (X99-E WS, mod X99EU31: MMIO-high aperture 1 TiB — room for 3 × 128 GB of BAR1;
      Above 4G Decoding = Enabled)
 └─ kernel 7.0.14-36-z2p128g-pve      (first in GRUB: host-update keeps a 32 GB -z2p kernel that
     │                                would sort above it out of the menu; no GRUB_TOP_LEVEL pin)
     ├─ quirk 9902: BAR1 of the CMP cards → 128 GB before bus numbering
     ├─ modprobe nvidia → /usr/local/sbin/nvidia-load-hook      (cmp-nvidia-load.conf)
     │    ├─ kernel *z2p128g*: cmp_a100_ss=1 cmp_lmr=0x28b cmp_p2p=1
     │    │                    + RMForceStaticBar1=1 RMPcieP2PType=1 (and the Gen3 registry keys)
     │    └─ any other kernel: the same without cmp_p2p and the static-BAR1 keys
     │                         → the 32 GB rollback kernel stays safe
     │    every card: the full cmpunlocker cycle (PLM, SS0/SS1, CFG1/LMR=80 GiB, SM-RECONFIG,
     │    PCIe → Gen2)
     └─ gen3.service → /usr/local/sbin/gen3-boot
          1. a 10de:20b5 card would get its REBAR fix here (none installed since 2026-12-04:
             the step is skipped)
          2. a card still without a driver → its PLX board is re-enumerated
             (bridge windows off, root port removed, rescan — the kernel then plans the windows
             afresh; otherwise the board's 32-bit window lands inside the MMCONFIG range)
          3. waits until the driver is through with all three cards → Gen3 retrain of all three
             (/root/gen3_retrain.py)
          4. restart CT 101 (the LLM container) so that /dev/nvidia* are mounted again
```

## Reproduction

Scripts and paths assume the upstream layout: the driver in `/root/cmpunlocker-0.5`, tools in
`/root/a100-work`. The order on an identical machine:

1. **BIOS.** The MMIO-high aperture must hold 3 × 128 GB of BAR1 with room to spare: on this board
   (ASUS X99-E WS/USB 3.1) that took the X99EU31 mod (1 TiB; was 256 GB), flashed by USB Flashback.
   Above 4G Decoding = Enabled.
2. **Kernel.** Patches from `kernel/` into `patches/kernel/` of the pve-kernel sources: `9901`, and
   the **128 GB** `9902` in place of the 32 GB one. `kernel/build-128g-trial.sh` builds it with
   `KREL_EXTRA=-z2p128g`, so it is a separate GRUB entry and the current `-z2p` kernel stays
   installed as the rollback; `kernel/install-128g-trial.sh` installs it without rebooting. Then
   `GRUB_TOP_LEVEL="/boot/vmlinuz-<version>-z2p128g-pve"` in `/etc/default/grub` and `update-grub`.
   That is how the first 128 GB kernel was tried on 2026-12-20. Since 2026-12-25 `host-update` builds
   the twin for every new release itself and the pin is gone: the engine keeps a 32 GB `-z2p` kernel
   that would sort above the P2P one out of the menu.
   The plan, the pre-reboot gate and the rollback: [kernel/KERNEL-128G-PLAN.md](kernel/KERNEL-128G-PLAN.md).
3. **Modules.** The `cmpunlocker/` tree → `/root/cmpunlocker-0.5` (user space: the NVIDIA .run of the
   same version), then
   `cp host/cmpunlocker-kernel-modules /usr/local/sbin/ && /usr/local/sbin/cmpunlocker-kernel-modules --kernel "$(uname -r)" --force`
   — builds the modules for the current kernel without touching the running driver. The modules of
   the 128 GB kernel **must carry `0016`** (`cmp_p2p`): check with `modinfo -p nvidia | grep cmp_p2p`.
   The `host/kernel-postinst/` hook and `host/systemd/cmpunlocker-modules.{service,timer}` do the
   same for new kernels.
4. **Module load.** `cp host/nvidia-load-hook /usr/local/sbin/` and
   `cp host/modprobe.d/cmp-nvidia-load.conf /etc/modprobe.d/`. The two older files of
   `host/modprobe.d/` (`cmp-pcie-gen2.conf`, `cmpunlocker-a100-ss.conf`) are in the repo as they
   are on the host — their `options nvidia …` lines commented out: the hook is the single source of
   the module parameters.
5. **Boot fixes.** `cp host/gen3_retrain.py /root/`, `cp host/gen3-boot /usr/local/sbin/`,
   `cp host/systemd/gen3.service /etc/systemd/system/ && systemctl enable gen3.service`.
6. `reboot` — into the 128 GB kernel.

Two traps, both met here. The automatic module builder takes `/root/cmpunlocker-0.5/driver`, which
has no `0016`: on this host the modules with `cmp_p2p` come from a second tree —
`CMPUNLOCKER_REPO=/root/cmpunlocker-128g-trial/driver … --force` — so read `modinfo -p nvidia`
after any module build. And `10_linux` sorts kernel versions with `sort -V`, which puts `-z2p128g`
below `-z2p`: without the `GRUB_TOP_LEVEL` pin the 32 GB kernel would be the default again.
Both are dealt with in the update kit since 2026-12-24 — `install.sh` puts `0016` into
`/root/cmpunlocker-0.5`, the engine keeps a 32 GB kernel above the P2P one out of the menu —
once that kit is installed on the host ([host/update/README.md](host/update/README.md)).

## Checking after boot

```bash
uname -r                                                   # 7.0.14-36-z2p128g-pve
journalctl -b -t nvidia-load-hook                          # "128G kernel …: loading nvidia with P2P"
cat /sys/module/nvidia/parameters/cmp_p2p                 # 1
cat /sys/module/nvidia/parameters/cmp_lmr                 # 651 (0x28b = 80 GiB)
for b in 05:00.0 06:00.0 09:00.0; do lspci -vvv -s $b | grep "Region 1"; done
#  Region 1: Memory at … (64-bit, prefetchable) [size=128G]      on all three
nvidia-smi --query-gpu=index,name,memory.total,pcie.link.gen.current,pcie.link.width.current --format=csv
nvidia-smi topo -p2p r                                     # OK in every cell
journalctl -b -k | grep -E "BooterLoad"                    # normal BooterLoad status=0x0 × 3, no 0x65
journalctl -b -k | grep -E "POST-WRITE|SEC2_DEBUG_HEAP"     # CMP: LMR=0x28b, publicBytes=0x13d30f0000
journalctl -b -u gen3.service                              # finished, CT101 rebooted
grep -a "link " /var/log/gen3.log                          # speed and width of every card's link
```

The P2P probe and the bandwidth test — `p2p-trial/p2p-trial-128g.sh`, `p2p-trial/p2p-bw.py` — are
kept as they ran on 2026-12-20: the probe unloads the driver, so the cards must be idle, and the
scripts stop the LLM container by name (see the note under "Experiments and rollback"). The result
to expect: `P2P_OK`, every copy `MATCH`, 10–13 GB/s a pair. SM throughput: `bench/gpubench.py`;
memory: `a100/memtest.py`; PCIe: `bench/pciebench.py` (torch, inside a CUDA container; stop the
LLM for the test). Pin `CUDA_DEVICE_ORDER=PCI_BUS_ID` and print the bus id in any per-card run.

## Experiments and rollback

The scripts in `a100/` and `p2p-trial/` stop and restart the LLM container under the name
hard-coded in them — `qwen-intel`, this rig's container when they were written; set yours before
reuse.

* `a100/cmp-reload.sh [param=value …]` — reload the modules without a reboot, with any parameters
  (`cmp_lmr=0x28b` and so on), and snapshot the boot log of all cards; it stops vLLM and starts it
  back itself.
* `a100/a100-ss-test.sh <0|1|2> [reset]` — the same for the A100 card only: `0` stock (throttled),
  `1` the working mode, `2` a control run without the SS write.
* `a100/memtest.py <device>` — full-memory pattern test (in a CUDA container).
* Do not edit the patches `sec2-postbl-plm-ss-cfg.patch`, `booter-verify.patch`,
  `a100-ss-param.patch` by hand: `a100/mkpatches.py` regenerates them from the pristine tarball, and
  `a100/deploy.py` lays them out and validates (`--revert` to go back).
* P2P: `p2p-trial/p2p-trial-128g.sh` loads the module for the 128 GB kernel with the P2P keys by
  `insmod`, checks the peer copy and goes back to the installed module by itself;
  `p2p-trial/p2p-bw.py` measures the six pairs (256 MiB copies, every one compared).
  `cmp_p2p=1` **without** static BAR1 corrupts peer copies — never load it that way.
* To roll back the 128 GB kernel: boot the previous `-z2p` entry from GRUB — it stays installed,
  and the hook loads it without the P2P keys by itself. `kernel-trial-guard` does it
  automatically when a trial boot is not confirmed within about 20 minutes
  ([kernel/KERNEL-128G-PLAN.md](kernel/KERNEL-128G-PLAN.md)). While the `GRUB_TOP_LEVEL` pin is in
  `/etc/default/grub` the `-z2p` entry is in the menu; the corrected engine keeps it out of the
  menu instead, and then it is `mv /boot/.trial-hidden/vmlinuz-<version>-z2p-pve /boot/ &&
  update-grub` first.
* `cmp_a100_ss=1` is dormant: no `10de:20b5` card has been installed since 2026-12-04. The
  parameter stays in the hook; the `a100/` tools are kept for the case a re-strapped card
  comes back.

## What remains

* **Kernel updates run unattended again since 2026-12-25**, after four passes of the engine on that
  day ([docs/host-update-20261225.md](docs/host-update-20261225.md)). The kit now lets go of the
  drivers the kernel source dropped (`sata_inic162x` since 7.0.14-34, `phy-google-usb` since
  7.0.14-36) when no device on the bus needs them, and installs the build dependency that
  pve-kernel's control file leaves out (`pkg-config`). `7.0.14-36-z2p128g-pve` was built, gated,
  booted and confirmed by `postboot` on 2026-12-25; `host-update.timer` and `host-update-reboot.timer`
  are on. Still by hand: old kernels (22 packages were purged on 2026-12-25 by the rule "working,
  one rollback, the current stock" — the engine prunes nothing, and a night pass refuses to start
  with less than 15 GB free on `/`) and the build tree (`proxmox-kernel-7.0.14`, ~35 GB; removed by hand
  after the update on 2026-12-25, but every build leaves it again). The kit lives on branch `host-update-p2p`, not merged into `main` yet, and
  mail from the host still reaches nobody.
* P2P between the cards works only on the 128 GB BAR1 kernel (item 11, since 2026-12-20). Until then
  it did not work at all (X99 + PLX, NCCL went through SHM) — that story is in
  [host/HOST-README.md](host/HOST-README.md). Never load `cmp_p2p=1` on a 32 GB kernel: without
  static BAR1 it corrupts peer copies, with it the GSP boot hangs.

## License and credits

GPL-2.0 (see `LICENSE`), the same as the base project.

### What was taken from where

| Source | What was taken | Where it lives |
|---|---|---|
| [amoghmunikote/cmpunlocker](https://github.com/amoghmunikote/cmpunlocker) **v0.5** (tag `v0.5`, commit `17535a0`) | The entire driver tree: the PLM unlock through the SEC2 bootloader, the SS0/SS1 SM-speed write, memory geometry, PCIe Gen2 retrain, ECC, BAR1, JTAG, VFIO passthrough tools, the installer. Everything not listed in [cmpunlocker/LOCAL-CHANGES.md](cmpunlocker/LOCAL-CHANGES.md) is byte-identical to upstream. | `cmpunlocker/` |
| [bayley/cmpunlocker](https://github.com/bayley/cmpunlocker) | The BAR1 P2P patches `0011`, `0013`, `0015`, taken as is (byte-identical). They build; with the 128 GB BAR1 kernel and the conditional load they give working P2P (since 2026-12-20, item 11). | `cmpunlocker/driver/patches/` (copies in `p2p-parked/`) |
| [scrameta/cmpunlocker_fused](https://github.com/scrameta/cmpunlocker_fused) | The idea of the volatile retrain and of native P2P; `host/gen3_retrain.py` repeats the register sequence of its probe-time retrain patch with the Gen3 values. The fork itself never worked on these cards (a broken patch, Booter 0x29). | `host/gen3_retrain.py` |
| [matstatman/gpcprobe](https://github.com/matstatman/gpcprobe) | The reference for fuse scanning: the `OPT_*` registers it reads show which blocks are disabled by SKU segmentation and which are defective. | used for the 2026-11-14 fuse scan |
| [sayhellotojungle/cmp170hx-ffcalc](https://github.com/sayhellotojungle/cmp170hx-ffcalc) | Fuse scanning and burn planning, reading the same `OPT_*` registers. | same; the scan data and burn plans are in [givisok/qwen38-flash-next-170hx-recipe](https://github.com/givisok/qwen38-flash-next-170hx-recipe), `runs/ffcalc-20261114` |
| [NVIDIA/open-gpu-kernel-modules](https://github.com/NVIDIA/open-gpu-kernel-modules) 615.71.09 | The driver every patch is applied to; the user space comes from NVIDIA's `.run` of the same version. | downloaded at build time by `cmpunlocker/driver/build.sh` |
| [Proxmox pve-kernel](http://git.proxmox.com/git/pve-kernel.git) | The kernel base (`7.0.14`). | built with the two patches in `kernel/` |

### Written for this rig

* The kernel patches `9901`/`9902` (BAR1 at 32 GB before bus numbering), the 128 GB variant of `9902`
  with the scripts that build and install that kernel (`kernel/`), the conditional module load
  `host/nvidia-load-hook`, the P2P probes (`p2p-trial/`), the boot script
  `host/gen3-boot`, the module builder `host/cmpunlocker-kernel-modules` with its hooks.
* The local changes to the driver tree, listed in
  [cmpunlocker/LOCAL-CHANGES.md](cmpunlocker/LOCAL-CHANGES.md). Among them the A100 SM-speed
  unlock (`cmp_a100_ss`), which extends upstream's `sec2-postbl-plm-ss-cfg.patch` with the same
  SEC2 mechanism; the Gen3 values; the 80 GiB geometry and `cmp_lmr`.
* The tools in `a100/` and the benchmarks in `bench/`.

### Upstream's own credits

[cmpunlocker/CREDITS.md](cmpunlocker/CREDITS.md): [asm64-hooligan](https://github.com/asm64-hooligan/) — full BAR1 size
(64 GB); [lesj0610](https://github.com/lesj0610/) — GPU profiling. The history of the unlock itself is the video
linked in [cmpunlocker/docs/HISTORY.md](cmpunlocker/docs/HISTORY.md).
