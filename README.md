# realme GT8 · Linux 6.18

A port of Google's Android Common Kernel **6.18** to the **realme GT8** (RMX6699, Snapdragon 8 Elite, SM8750 / `sun`), with the phone's vendor drivers rebuilt for 6.18 and the ColorOS HMBird II (风驰) scheduler wired up end to end.

The port stands on the **OnePlus 13 · Linux 6.18** port by [palazik](https://github.com/palazik/op13_kernel_6.18), with [walunt236](https://github.com/walunt236/op13_kernel_6.18)'s performance tuning and [JlANBA (Shaosu)](https://github.com/JlANBA/op13_hmbird_II_6.18)'s HMBird II kernel work — see [CREDITS.md](CREDITS.md) and [README-op13-upstream.md](README-op13-upstream.md) for what each of them did. This repository adapts that work to the GT8 and adds the GT8-specific bring-up: device configuration, touch/display driver selection, the charging (UFCS/SVOOC) switch fix, and the flashable HMBird userspace module.

|                  |                                                                                                                           |
| :--------------- | :------------------------------------------------------------------------------------------------------------------------ |
| **Device**       | realme GT8 (RMX6699)                                                                                                      |
| **Kernel**       | ACK `android17-6.18-lts` at 6.18.70 (`6.18.70-puqian`), built with LLVM 22                                                |
| **Root**         | Official [KernelSU](https://github.com/tiann/KernelSU) as an LKM (`kernelsu.ko`, patched into `init_boot` by the AK3 zip) |
| **Scheduler**    | Qualcomm WALT + `sched_assist`, with the HMBird II (`sched_ext`) driver and its userspace module                          |
| **Release zips** | `AnyKernel3-rmx6699-6.18.70-testNN-LKM-SukiSUNova.zip`                                                                    |

## What this port adds on top of the upstream work

- **GT8 bring-up** — `device/rmx6699/` (module lists, stock module set, feature config, netfilter patches), `vendor/rmx6699/`, and `src/touch-drivers/` for the GT8's panel and touch ICs.
- **HMBird II (风驰) end to end** — the kernel side (`oplus_bsp_sched_ext`, the OnePlus 16 version written for 6.18) plus the userspace side as a KernelSU module (`k618_kernel_tuning`, HMBird 补全版): `libhmbirdm.so`, the scene config XMLs, the QTI/HMBird APEX dependency libraries, sepolicy, and the COSA game-scene strategy database injection. The AnyKernel3 zip installs the module automatically with `ksud module install` while flashing the kernel, so one flash = kernel + root + userspace.
- **Fast-charge switch fix** — on the GT8 the USB audio/charging switch is the WCD939x USBSS (`wcd_usbss_i2c`), and the Qualcomm generic `fsa4480_i2c` driver has no consumer for `oplus_chg_v2`'s `chg_glink` notifier chain, so every `set switch to ufcs/vooc` timed out and charging fell back to DCP. `device/rmx6699/fsa4480-chg-glink.c` bridges the notifier chain to `wcd_usbss_switch_update(WCD_USBSS_CHARGER, …)`, restoring UFCS/SVOOC negotiation (`VOOC` and `PPS` can still be disabled through the `oplus_chg_v2` votables).
- **KernelSU as an LKM** — the AK3 zip runs `ksud boot-patch` on the phone's own `boot`/`init_boot` so the stock bootloader chain, AVB footer and security patch level of the ROM are kept.
- **Protections for the stock modules** — `bin/wlan_ko_guard.sh`, `bin/data_record_guard.sh` and the `modprobe` wrapper from the tuning module keep realme's own vendor modules alive on the 6.18 kernel.

Everything else (WALT, GEAS, hybridswap/uxmem, ADIOS, BBRv3, Oryon code generation, AutoFDO, NEON LZ4, NoMount, fgetpriority) comes from the upstream OnePlus 13 port and works here the same way — the details are in [README-op13-upstream.md](README-op13-upstream.md).

## Installing

Flash the AnyKernel3 zip (`AnyKernel3-rmx6699-6.18.70-testNN-LKM-SukiSUNova.zip`) from a kernel flasher app or TWRP. It takes the `boot` on the active slot, puts this kernel into it and writes it back, keeping the ROM's own header, AVB footer and security patch level; it also patches `init_boot` with KernelSU's LKM and installs the HMBird userspace module (`k618_kernel_tuning`) into KernelSU. Going back is a plain flash of the stock `boot`.

KernelSU: install the [manager app](https://github.com/tiann/KernelSU/releases) and boot — nothing else to patch. The WebUI of the HMBird module shows the kernel/scheduler status, runtime logs and the game scheduling policy (auto / power saving / full performance, per-app tiers).

## Building

Requirements: an x86-64 Linux host, ~20 GB free, and Android's clang (LLVM 22, `clang-r584948c`) placed under `toolchain/` (see `scripts/env.sh` for the expected layout).

```sh
bash scripts/fetch.sh          # fetch/update the source trees (see the URLs inside)
bash scripts/build_gki.sh      # ACK 6.18 -> out/gki (Image + in-tree modules)
bash scripts/build_soc.sh      # the SoC/vendor drivers -> src/soc/*.ko etc.
bash scripts/build_vendor.sh   # the oplus vendor drivers from src/mods8850/vendor/oplus
bash scripts/build_tp.sh       # touch drivers
bash scripts/build_walt.sh     # WALT
bash scripts/build_bootimg.sh  # assemble the module layer and boot-full.img / the AK3 zip
```

`tools/prep_common.sh` (run by `build_gki.sh`) applies the port's common edits; `tools/perf_tune.py` applies the performance tuning (`perf/patches`, `perf/backports`); `device/rmx6699/` holds this device's lists and overrides; the kernel's local version comes from `KNAME` in `tools/config_gki.sh`.

## License

GPL-2.0, same as the kernel — see [LICENSE](LICENSE). The upstream ports this work builds on are linked above; their repositories carry their own histories and credits.
