# Xiaomi POCO F4 (`munch`)

Device package for the Xiaomi POCO F4 (`munch`, Qualcomm Snapdragon 870 / `sm8250-ac`, 8 GB RAM), targeting RAM-only (`fastboot boot`) Darwin 27.2 bring-up.

## Hardware & Memory Map Notes

| Block | Value | Notes |
| --- | --- | --- |
| SoC | `sm8250` (`kona`) | 8 cores (`<4 3 1>`), `core-shift = <8>`, `psci = "smc"`, GICv3 `0x17a00000` / `0x17a60000` |
| Peripheral I/O window | `0x00400000`, size `0x1fc00000` | Covers QUP, SPMI, display, TLMM, SMMU, GIC, CPUFreq |
| Mu-Silicium UEFI | `fd-base = 0x9fc00000`, `fd-size = 0x00300000` | Firmware files staged locally in `firmware/munch/uefi/` (gitignored) |
| UEFI Framebuffer | `fb-base = 0x9c000000` | `1080 x 2400`, stride `4320`, `backlight { type = "soft"; }` for Stage 1 |
| Display clocks (`kona`) | `gcc = 0x00100000`, `dispcc = 0x0af00000` | `gcc-disp-ahb-cbcr = 0xb00c`, `dispcc-mdss-gdscr = 0x3000`, `dispcc-mdss-ahb-cbcr = 0x2080` |
| CPUFreq HW (EPSS) | `epss = 0x18591000`, size `0x1000` | 3 domains, `domain-cores = <4 3 1>` |
| Buttons (PM8150) | `pon = 0x008`, `volume-up = 0x0c5` | Deferred until `buttons-pmic` is enabled after first boot |
| Touch (deferred) | FocalTech FT3658U at `0x00990000` | QUP0 SE4 SPI, `interrupt = <39>`, `reset = <33>` |
| Panel (deferred) | L11R `38_08_0a` AMOLED | Command mode, MIPI DCS `0x51`, 2 bytes MSB-first, `1..2047` |
| Audio / Camera | Dual TFA9874, OV64B40 / IMX596 | Disabled for initial bring-up |

## Bring-Up Status

| Phase | Status | Verification |
| --- | --- | --- |
| Phase 1: Board package (`soc.dtsi`, `board.dts`) | Done | `tools/boards.py check`, `tools/boards.py doctor munch` (Steps 1, 3, 4 ok) |
| Phase 2: UEFI staging & loader boot image | Done | `loader.efi` (103,936 B) built, `boot-munch-loader.img` (1,914,880 B) packed, `boards.py doctor munch` clean, `loader_boot_test.sh` ok |
| Phase 3: Kernel build & QEMU self-test | Done | `mach.development.bcm2837` (19,569,624 B); `qemu_post_test.sh`: 34 tests / 1,477 checks, 0 failed; `qemu_boot_test.sh`: 109/109 functional checks (1 stale SMP grep string) |
| Phase 4: Userland IPSW extraction & `pacstrip` | Done | `iPhone12,1` 27.2 (`24B119`): `DeviceTree.bin` (234,920 B), `var.skel` (130), `loader.efi` rebuilt (110,592 B), 80 CodeDirs stripped, `fips26.py` HMAC patched |
| Phase 5: Userland injections & pruned APFS images | Done | `root26-darwin.apfs` (4 MiB), `system27-prune.apfs` (3.94 GiB, `RAM_APPS=0`, `< 4 GiB - 1`, 60,685 files / 3,061 Mach-Os stripped), `verify.py` & `7z l` ok |
| Phase 6: RAM-only boot (`phone_first`, `gpu=0`) | Pending | `fastboot boot` only; never flashes partitions |
