# X00TD Developer Handoff & Important Findings

This document captures the exact state of the **`x00td` branch** (ASUS Zenfone Max Pro M1, `SDM636`, `WCN3990`, `1080x2160` 18:9 panel) when iOS development was paused, along with every critical hardware finding, pitfall, and workflow needed for another developer to resume without repeating dead ends.

For chronological bring-up history, see [NOTES.md](NOTES.md).

---

## 1. Current Stopping Point (Paused)

- **Branch / HEAD**: `x00td` (`fork` = `https://github.com/sagargandale/ios-x00td.git`)
- **Latest kernel commit**: `aabd322` (`0228` — QRTR `DIAG 0x1001` responder, `x00td_diag=0..5`, always-on join/power logs)
- **Latest CI run**: `52521895411` (`completed` / `success`; `build` `21m37s`, `boot image` `1m57s`, zero skipped patches)
- **Last image flashed to phone**: `shim-boot-0228-diag1.img` (`x00td_diag=1`, `x00td_smmu=1`, `sweetlog=1`)
- **Active CI runs / background tasks**: None.

### Hardware Status Matrix (`X00TD`)

| Area | Status | Notes / Patch |
| --- | --- | --- |
| Boot | Working | `fastboot flash boot` (ABL does **not** support `fastboot boot`). `0200`–`0228` |
| CPU | Working | 4× Cortex-A73 Gold cores, `x00tdcpul=91` (`1747 MHz`) or `73` (`1401 MHz`). `0204`–`0206` |
| Storage (eMMC) | Working | `SDHC v5`, `ADMA2`, `100 MHz HS200` (`x00tdhs200=100`, ~71 MiB/s), `23000M` HFSX rootfs on `userdata` (~11 GB free). `0200`–`0206` |
| Display & UI | Working | `1125x2250` canvas synced to `/arm-io/disp0/canvas-{width,height}` (`0211`–`0212`), `1080x2160` 18:9 panel, software rendering (`sweetfb_hz=30`). `0213` reverted in `0214`. |
| Touch | Working | Synaptics DSX F12 (`0x20`), heartbeat & swipe tuning (`0201`–`0202`, `0207`–`0208`) |
| Physical Buttons | Working (partial sleep) | Vol Up `GPIO 44`, Vol Down `GPIO 43` (SOUTH tile), Power `KPDPWR_N` over `SPMI v3` (`0215`–`0217`). Power-button lock reliability and real panel sleep (`sweetfb_stayon=0`) are **deferred**. |
| Battery & RTC | Working | Live battery %, mV, mA, charging state, and RTC over `SPMI v3` (`0217`) |
| MPSS / WCN3990 | Working | `MBA`/`MPSS` boot, `GLINK`, `QRTR`, `pd-mapper`, `tftp`, `rmtfs`, `WLFW 0x45`, `WLAN ON (mission)`, `anoc2_smmu` minimal `CB6`, `CE` 12 rings, `HTC`/`WMI`/`HTT 3.71` (`0219`–`0226`) |
| Wi-Fi Scan & Settings UI | Working | `en0`, `HakiosWLAN` (`IONetworkController -> IOEthernetController -> IO80211Controller` under DT `wlan`), `IFM_IEEE80211`, live Settings toggle & 19–20 AP scan list (`0225`–`0227`) |
| Wi-Fi `diag` Stability | **Fixed (`boot53`)** | QRTR `0x1001` (`CNTL=0`, `DATA=2`, `DCI=4`, lookup `CMD=1`) keeps `MPSS` alive past `195 s` with zero `dog_hb` crashes and `GFSR=0` (`0228`) |
| Wi-Fi Join / DHCP / Safari | **Next step** | Live join on `0228-diag1` has **not yet been verified** (fresh reflash paused before test). Prior `boot52` failed with `ETIMEDOUT` only because `MPSS` died at `13.2 s`. |
| USB Networking / Audio / Sensors / Cellular | Not started / paused | USB-ECM (`DWC3` `0x0a800000`), audio, sensors deferred |

---

## 2. Exact Next Step When Resuming

1. Boot the already-flashed `shim-boot-0228-diag1.img` (`x00td_diag=1`).
   - If the screen appears stuck on the Apple logo, press **Power** once — `boot53` hit `SWEET FB: display off ignored (sweetfb_stayon)` right after `SWEET FB: swap 3` while SpringBoard, backboardd, touch heartbeat, and `TopazModem` were all alive past `195 s`.
2. Open **Settings → Wi-Fi** and try joining a network (WPA2-PSK or open).
3. Pull the boot ring log via TWRP (see Section 5) and check:
   - `x00td-wifi: join req cipher=... keylen=... ssidlen=... any_bssid=...`
   - `x00td-wifi: join done -> ...`
   - `TopazModem: t=15000/20000/30000/60000 ms: watch heartbeat` and `diag:` counters
4. **Already-identified `0229` follow-up (if join or modem stability still needs it)**:
   - In `boot53`, the modem sent `DIAG_CNTL_CMD_FEATURE_MASK` (`cmd=8`) with **`plen=7`** (3-byte mask instead of 4). Because `0228` checked `plen >= 8u`, it did not send the `FEATURE_MASK` / `DIAG_MODE` / `BUFFERING_TX_MODE` reply (`tx=0`, `feat=0`).
   - Change `if (cmd == DIAG_CNTL_CMD_FEATURE_MASK && plen >= 8u)` in `TopazModem.cpp` to `plen >= 4u` (copying `MIN(mlen, plen - 4u)` capped at `4` bytes) and test whether answering `FEATURE_MASK` helps.

---

## 3. Critical Technical Findings & Dead Ends to Avoid

### A. `anoc2_smmu@0x016C0000` Bypass Quirk (`0224`–`0226`)
- `CLIENTPD=0`, `USFCFG=1` (faults unmatched streams), `6` SMRs, `21` CBs, `GFRE=1`, `GFIE=1`, `SMS=1`, `EXIDS=0`.
- `qcom,sdm630-smmu-v2` caps usable CBs to `7` (`bypass_cbndx=6`, **not** `CB4` — programming `CB4` in `0225`/`boot48` hung the bus!).
- Writing `S2CR_TYPE_BYPASS` (`0x000100FF`) reads back as `0x000200FF` (fault quirk on X00TD firmware).
- **Working config (`x00td_smmu=1`)**: detect `bypass_quirk` and fall back to minimal `CB6`: `SCTLR=0x00000000`, `CBAR=0x00010000`, `S2CR=0x00000006`, `SMR=0x80011a00` (matching WCN3990 streams `0x1a00`/`0x1a01`). Verified `GFSR=00000000` at `init`, `ce_pre`, `ce_post`, `t3s`, and `t20s` across `boot49`, `boot50`, `boot52`, and `boot53`.

### B. What iOS 16.5 `wifid` Needs to Enable Settings Wi-Fi (`0225`–`0227`)
- With `0226` alone (`boot49`/`boot50`), `en0` existed and scanned 13–20 APs, yet `wifid` never called `SIOC{G,S}A80211` or `newUserClient`, and the Settings toggle stayed off.
- Comparing against upstream `oosexgang/hakios-xnu-kernel` (`drivers/net/hakios.net.c` + `drivers/wifi/hakios.wlan.cpp`) fixed both gaps in `0227`:
  1. `bsd/dev/x00td_wifi_net.c` must handle `SIOCGIFMEDIA32`/`SIOCGIFMEDIA64` returning `IFM_IEEE80211 | IFM_AUTO` (plus `IFNET_INIT_NX_NOAUTO`, `ifnet_attach(ifp, NULL)` + `ifnet_set_lladdr()`, `bpfattach`/`bpf_tap_*`, `ifnet_event()`, `SIOCSIFADDR`/`SIOCSIFFLAGS`/`SIOCGIFDEVMTU`/`SIOCSIFMTU`).
     - Note: under `#pragma pack(4)` in XNU's LP64 headers, `struct ifmediareq` and `struct ifmediareq64` are **identical** (`sizeof == 44`, `offsetof(ifm_ulist) == 36`, `SIOCGIFMEDIA == SIOCGIFMEDIA64 == 0xc02c6938`). Adding a separate `case SIOCGIFMEDIA:` causes a duplicate-case compile error.
  2. `iokit/Kernel/arm/HakiosWLAN.cpp` must inherit `IONetworkController -> IOEthernetController -> IO80211Controller` under the DT `"wlan"` node and publish `local-mac-address`.
- **Result (`boot52`)**: `HakiosWLAN` published cleanly, `wifid` opened user client type `0` and issued `GET 254/27/207`, `SET 10`, `GET 11` (19 APs), Settings displayed live networks, and tapping a network triggered `SET 20` and `TopazModem: wpa: crypto self-test: key unwrap ok, pbkdf2 ok`.

### C. `MPSS` `dog_hb.c:266:Task starvation: diag` Root Cause & Fix (`0228`, `boot53`)
- On every `boot43`, `boot45`, `boot49`, `boot50`, and `boot52`, `MPSS` crashed `~13.1 s` after `MODEM READY` (`t=13.17..13.24 s`) with:
  ```text
  dog_hb.c:266:Task starvation: diag, ping: 4, triage with owner(d.dump 0x...)
  ```
- **Why**: Just like the sibling **ASUS Zenfone 5 (`x00qd`, SDM636 + WCN3990)** documented in `omamobile/omamobile` PR #1441 and `linux-msm/diag/router/peripheral-qrtr.c`, the modem's `diag` task expects a host Qualcomm DIAG router on **QRTR service `0x1001` (`4097`)**:
  - Publish (`QRTR_TYPE_NEW_SERVER`): `CNTL` (`version=0, inst=0`), `DATA` (`version=2, inst=0`), `DCI` (`version=4, inst=0`). Note `libqrtr`'s `qrtr_publish()` packs `(instance << 8) | version` into `qrtr_ctrl.b`, and `peripheral-qrtr.c` intentionally passes `DIAG_INSTANCE_*` in the `version` (low byte) slot.
  - Lookup (`QRTR_TYPE_NEW_LOOKUP = 10`): `CMD` (`service=0x1001, version=1, inst=0`).
- **Verified in `boot53` (`x00td_diag=1`)**:
  - `t=99 ms: announced diag 0x1001 (CNTL=0 DATA=2 DCI=4) + lookup CMD=1`
  - `t=220 ms: *** DIAG service 0x1001 up: inst 1 node 0 port 1c ***`
  - `t=221 ms: *** DIAG service 0x1001 up: inst 3 node 0 port 1f ***`
  - `t=221 ms`: modem sent `41` `DIAG_CNTL` packets (`cmd=8 plen=7`, `cmd=12 plen=1`, 39× `cmd=1`).
  - `MPSS` stayed alive at `t=3s`, `15s`, `20s`, `30s`, `60s`, and past `195 s` with **zero crashes**.
- **Open detail**: `cmd=8` (`DIAG_CNTL_CMD_FEATURE_MASK`) arrived with `plen=7` (3-byte mask instead of 4), so `0228`'s `plen >= 8u` guard skipped replying (`tx=0`, `feat=0`). Simply publishing `0x1001` and draining `DIAG_CNTL` already prevented the `dog_hb` crash, though fixing `plen >= 4u` is recommended if further `DIAG_CNTL` handshaking is ever needed.

### D. `boot51` GLINK `DIAG*` Regression (`0227`, `x00td_diag=1`)
- In `0227`, opening `DIAG_CNTL`/`DIAG`/`DIAG_CMD` over GLINK and sending `CMD_INTENT` + `CMD_SIGNALS` (`0xC0000000u` = `NATIVE_DSR_SIG | NATIVE_CTS_SIG`) immediately on `OPEN_ACK` — **before** the modem sent its own `CMD_OPEN` — caused `MPSS` to assert `FATAL` in `14 ms` (`t=133 ms`, `reason: (none)`, `tx_t=320 tx_h=728`).
- In `boot52` (`x00td_diag=0`), the modem never sent `CMD_OPEN` for any `DIAG*` GLINK channel (`glink_ssr`, `IPCRTR`, `apr_voice_svc`, `apr_apps2`, `LOOPBACK_CTL_MPSS`, `DS`, `DATA1`–`DATA4`, `DATA11` only).
- **Takeaway**: keep `x00td_diag=1` (QRTR `0x1001` only, no proactive GLINK `DIAG*` opens). Modes `3`, `4`, and `5` exist in `0228` only for isolation if ever needed.

### E. X00TD-Specific `msm-4.4` / `sdm660` Facts
- Modem GLINK DIAG channel names on `asus_sdm660` (`drivers/char/diag/diagfwd_rpmsg.c`) are `DIAG`, `DIAG_CNTL`, `DIAG_CMD`, `DIAG_2`, `DIAG_2_CMD` (not `DIAG_DCI`).
- `SMEM` `apps<->modem` partition uses `GLINK irq bit 15` (not `12`), `anoc2_smmu` at `0x016C0000`.
- `SMEM` `FIFO_1 (480)` (modem RX FIFO) is allocated from the **cached heap** (`SMEM_ITEM_CACHED_FLAG`, growing downward from `p->size` to `p->free_cached`); `TopazModem.cpp` must walk both uncached and cached heaps (`0221`).
- Confirmed **RPM-SMD votes (`OK err=0`)**: `xo`, `qdss`, `pm660_l5`, `pm660_l6`, `pm660_l9`, `pm660_l19`, and `RF_CLK1_PIN` (`clka` `0x616b6c63` id `4`, key `pccb` `0x62636370` = `1`, `0222`). `anoc2_smmu` also references `smmu_aggr2_noc_clk` (`<&rpmcc 89>`, `"aggr"` id `2`, key `"Enab"=1`, optional `x00td_aggr2=1` in `0226`).
- `X00TD` boot `rmtfs` opens `modemst1`, `modemst2`, `fsg`, `fsc` (and fails harmlessly on `modem_fsg_oem_1`/`2`); `tftp` serves `image/wlanmdsp.mbn` (`3857836 B`) and `image/bdwlan.bin` (`19152 B`).
- `WLFW` runs `WLAN.HL.1.0.1.c2-00681-QCAHLSWMTPLZ-1`, `chip_id=140`, `family=4002`, `board_id=ff`.
- `memshare` DT clients seen in `twrp_dmesg.txt`: `client_1` = GPS, `client_2` = FTM, `client_3` = DIAG (`memshare_DIAG`).

### F. Other Verified Hardware Pitfalls
- **Touch (`0201`–`0208`)**: Synaptics DSX F12 sits at I2C **`0x70`** (not `0x20` like `whyred`), bit-banged on **`GPIO 14` (SDA) / `GPIO 15` (SCL)** in the **`NORTH`** TLMM tile (`GPIO 0..9` = SOUTH; `GPIO 10..15` = NORTH). Because `cdp->cpu_idle_latency` is `0`, `ml_delay_should_spin()` returns `FALSE` — busy-spin helpers (`bb_spin_us`, `pin_wait_high`) are required (`0208`) or every `delay(1)` sleeps for milliseconds. Edge unlock swipes require `y_hid > 2351` (`y_raw >= 2117`).
- **Buttons / SPMI (`0215`–`0217`)**: Vol Up = `GPIO 44`, Vol Down = `GPIO 43` (SOUTH tile); Power = `KPDPWR_N`, battery, and RTC over `SPMI v3`. Raw `SPMI` arbiter/config reads at `0x0800f000`/`0x0800a000` panicked (`boot28`) before the `SPMI v3` fixes.
- **Display canvas / `rdar://45025538`**: `1125x2250` fills the `1080x2160` panel cleanly with no stretch, **but** iOS 16 UIKit has no `UIStatusBarVisualProvider` for `375x750 pt` (`1125x2250 @3x`), causing red `rdar://45025538` text unless overridden (`UIStatusBarVisualProviderClassName = "_UIStatusBarVisualProvider_Split1125"` exists in iOS 16.7.16 `UIKitCore`) or using height `2436`. `AppleCLCD::start()` (`0212`) syncs ADT `canvas-{width,height}` automatically to `sweetfb_w`/`sweetfb_h`.
- **`0213` multithreaded scaler**: 3 scaling threads contended with DSX bit-bang busy-spin on the 4 Gold cores and broke UI/touch. Reverted in `0214`.
- **First boot after reflashing `userdata`**: paused ~3 min at `SpringBoard[27]` (`boot31`/`32`/`35`) until initial setup completed; subsequent boots settle to ~1m 40s–1m 52s.
- **`boot53` Apple logo**: `SWEET FB: display off ignored (sweetfb_stayon)` appeared at `swap 3` during SpringBoard launch, leaving the boot logo on screen while the OS kept running (`+195 s`). Check power-button wake and deferred real sleep work (`sweetfb_stayon=0`).
- **eMMC `HS200`**: `x00tdhs200=100` (~71 MiB/s) is proven stable; `192 MHz` hit `mount[3] exited 1` on `boot17` before the `0206` DLL reset/fallback and has not yet been re-tuned.

---

## 3B. Device Tree, Memory Map & Partition Map (`X00TD`)

### Board & DTB Files
- Tracked minimal board DTB for CI ABL matching: [resources/x00td_dtb.bin](resources/x00td_dtb.bin) (`8012 B`, `qcom,msm-id = <0x159>`, `qcom,board-id = <0x1000b>`).
- Full live device DTB is **untracked** (kept out of git in `dumps/x00td_dtb_full.bin`, `365,368 B`, and `dumps/dt_base.tar`).

### Reserved Memory & Key MMIO Map (from DT + verified boots)

| Block / Region | Address / Size | Notes |
| --- | --- | --- |
| `SMEM` | `0x86000000` (`2 MiB`) | `apps<->modem` GLINK irq bit `15` (cached heap holds `FIFO_1 = 480`) |
| `modem_fw_region` | `0x8ac00000` (`126 MiB` / `0x7e00000`) | `pil-q6v5-mss` (`4080000.qcom,mss`) |
| `adsp_fw_region` | `0x92a00000` | `15700000.qcom,lpass` (audio DSP, future) |
| `pil_mba_region` | `0x94800000` (`2 MiB` / `0x200000`) | `mba.mbn` (`238256 B`) |
| `buffer_region` | `0x94a00000` | Reserved shared buffer region |
| `splash_region` | `0x9d400000` | Continuous splash framebuffer (`1080x2160` 32-bit `a8r8g8b8`) |
| `GCC` | `0x00100000` (`0x94000`) | Not `0x01800000` |
| `PS_HOLD` / `IMEM` restart reason | `0x010ac000` / `0x146bf65c` | Write `0x77665500` + deassert `PS_HOLD` for warm reboot to bootloader |
| `anoc2_smmu` | `0x016C0000` | `6` SMRs, `21` CBs capped to `7`; minimal `CB6` works (`GFSR=0`) |
| `DWC3` (USB, future) | `0x0a800000` | Future `USB-ECM` target |
| `SDCC1` (eMMC 5.1) | `0x0c0c4000` (GIC SPI `110`) | `ADMA2`, `100 MHz HS200` |
| `perfcl_pll` / `apcs_rcgr` | `0x17816000` / `0x17811050` | Gold cluster clock (`L=73` -> `1401 MHz`, `L=91` -> `1747 MHz`) |
| `WCN3990` / `icnss` | `0x18800000` | `ce0=+0x240000`, `rri=+0x24c004/+0x24c008`, shadow `+0x32000+4*ce`, `12` CE rings, SIDs `0x1a00`/`0x1a01` |
| Other DT nodes (future) | `kgsl-3d0` / `a512_zap` / `venus` (`0xcce0000`) | Present in `x00td_dtb_full.bin` & `twrp_dmesg.txt` for GPU/video work |

### eMMC Partition Map (`mmcblk0`)

| Partition | Device | Notes |
| --- | --- | --- |
| `fsg` | `/dev/block/mmcblk0p11` | **Preserve** (modem calibration) |
| `boot` | `/dev/block/mmcblk0p12` | Flashed with XNU shim image or `twrp-x00t.img` |
| `system` | `/dev/block/mmcblk0p13` | Holds `SANTONIL` persistent boot log ring (`4 MiB`) |
| `vendor` | `/dev/block/mmcblk0p14` | Unused by iOS |
| `modem` | `/dev/block/mmcblk0p25` | Source of `mba.mbn` / `modem.mdt` / `wlanmdsp.mbn` / `bdwlan.bin` |
| `logfs` / `logdump` | `p37` / `p53` | Stock Qualcomm log partitions |
| `fsc` / `modemst1` / `modemst2` | `p42` / `p44` / `p45` | **Preserve** (EFS / IMEI / NV) |
| `persist` | `/dev/block/mmcblk0p46` | **Preserve** (factory calibration) |
| `recovery` | `/dev/block/mmcblk0p59` | Recovery partition |
| `userdata` | `/dev/block/mmcblk0p66` | Holds `23000M` HFSX iOS rootfs (`24,222,088,704 B` raw partition) |

### Upstream Reference Sources Used
- `LineageOS/android_kernel_asus_sdm660` (`lineage-24.0`): `drivers/char/diag/{diagfwd_rpmsg.c,diagfwd_socket.c,diagfwd_cntl.c}`, `drivers/soc/qcom/{glink_ssr.c,memshare/}`.
- `linux-msm/diag`: `router/{peripheral-qrtr.c,peripheral-rpmsg.c,diag_cntl.c,diag.h,masks.h}`.
- `linux-msm/qrtr`: `lib/qrtr.c` (`qrtr_publish` / `qrtr_new_lookup` wire packing).
- `omamobile/omamobile` PR #1441 & #1423 (`x00qd` ASUS Zenfone 5, sibling `SDM636` + `WCN3990`).
- `oosexgang/hakios-xnu-kernel`: `drivers/net/hakios.net.c`, `drivers/wifi/hakios.wlan.cpp`, `docs/driver-review/wifi-stack.md`.
- `MakrSas/topaz-woa`: `drivers/TopazModem/` (origin of `TopazModem.cpp`).
- Linux mainline `arch/arm64/boot/dts/qcom/sdm630.dtsi`, `arm-smmu-qcom.c`, `clk-smd-rpm.c`, `qcom_glink_native.c`, `ath10k/{hw.c,ce.c,snoc.c,qmi.c}`.

---

## 4. Key `x00td` Boot-Args Reference

| Boot-arg | Values | Purpose |
| --- | --- | --- |
| `x00tdcpul` | `73` (`1401 MHz`), `91` (`1747 MHz`) | Gold cluster `perfcl_pll` multiplier |
| `x00tdhs200` | `0` (50 MHz ADMA2), `100` (100 MHz HS200), `192` (unverified re-tune) | eMMC `sdcc1` speed mode |
| `sweetfb_h` / `sweetfb_aspect` / `sweetfb_hz` | `2250` / `1` / `30` | Virtual canvas height, aspect scaling, swap rate |
| `sweetfb_stayon` / `sweetfb_noconsole` | `1` / `1` | Ignore display-off (sleep deferred); hide console after first swap |
| `sweettouch` | `1` | Enable Synaptics DSX F12 touch |
| `sweetkeys` / `sweetkeys_spmi` | `1` / `1` | Enable GPIO Vol Up/Down + SPMI v3 Power button |
| `sweetbattery` / `sweetrtc` | `1` / `1` | Enable SPMI v3 live battery & RTC |
| `sweetlog` | `1` (debug), `0` (clean/faster) | Persistent ring log to `mmcblk0p13` (`SANTONIL`) |
| `x00tdwifi` / `wifi` | `5` / `1` | Enable staged MPSS/WCN3990 boot & WLAN radio |
| `x00td_smmu` | `1`..`6` (`1` = proven) | `anoc2_smmu` mode (`1`: probe bypass → fallback minimal `CB6`) |
| `x00td_diag` | `0`..`5` (**`1` = proven**) | `0`=off, **`1`=QRTR `0x1001`**, `2`=QRTR+disabled masks, `3`=GLINK+intent, `4`=GLINK+sig, `5`=QRTR+GLINK open |
| `sweetiolog` | e.g. `wifid,configd,Preferences` | Filter IOKit matching logs by process name |

---

## 5. Development, Build, Flash & Log-Pull Workflow

### Patch & Mirror Rules
- **Never edit older patches** (`0200`–`0228`); always add a new numbered patch (`0229-*.patch`).
- Keep `drivers/wifi/TopazModem.cpp` (and other `drivers/` mirrors) an **exact LF byte mirror** of the patched XNU file.
- Update `tests/run_tests.sh` and `NOTES.md` with every new patch.
- **No `Co-Authored-By:` trailer** in commits (per [AGENTS.md](AGENTS.md)).
- Never commit device dumps (`dumps/`), serials, Wi-Fi credentials, or vendor/Apple firmware binaries.

### Local Verification Before Pushing to CI
Always validate locally before spending a ~20-minute macOS CI run:
1. `python3 tools/check_patch.py xnu/patches/<patch>.patch`
2. Apply patch cleanly to the base files in `/tmp` and confirm mirror equality (`cmp -s`).
3. Cross-syntax-check with `clang-18` / `clang++-18 -fsyntax-only` against `EXPORT_HDRS` and append an EOF probe (`int __eof = ;`) to confirm parsing reached EOF cleanly:
   - For `bsd/dev/x00td_wifi_net.c`, pass `-DPRIVATE` (needed for `kev_post_msg`).
   - For `iokit/Kernel/arm/HakiosWLAN.cpp`, host-header `memory_order` errors inside `OSDefineMetaClassAndStructors` are expected on Linux as long as the EOF probe is reached cleanly.
4. **Never push a second commit while a desired CI run is active** — workflow concurrency cancels the earlier run.

### Packing & Flashing
- CI artifact `x00td-boot-img` builds `shim-boot.img`, **but** ships a minimal `7328 B` ADT (`rsize=0`).
- Transplant the CI `SWEETXNU` header (`0x408 B`, updating only the ADT offset/size at `0x20` and cmdline at `0x48`) and segments onto the proven `10016 B` ADT + `50 B` ramdisk + exact DTB (`dtb_diff=0`) base image (`shim-boot-0211-18_9-fast.img` or equivalent local base).
- Flash with:
  ```powershell
  C:\adb\fastboot.exe flash boot <image.img>
  C:\adb\fastboot.exe reboot
  ```
  (`fastboot boot <image.img>` is rejected by X00TD ABL.)

### Pulling Boot Logs (`SANTONIL` Ring Buffer)
1. Put the phone in fastboot (**Power + Vol Down**).
2. Flash and boot TWRP:
   ```powershell
   C:\adb\fastboot.exe flash boot dumps\twrp-x00t.img
   C:\adb\fastboot.exe reboot
   ```
3. Once `C:\adb\adb.exe devices` shows `recovery`, dump `/dev/block/mmcblk0p13`:
   ```powershell
   C:\adb\adb.exe shell "dd if=/dev/block/mmcblk0p13 of=/tmp/ring.bin bs=4096 count=1025"
   C:\adb\adb.exe pull /tmp/ring.bin dumps\ring.bin
   C:\adb\adb.exe reboot bootloader
   ```
4. Slice the log text correctly — **`wpos` is `uint32_t` at byte offset `20` (`u32[5]`)**, NOT offset `16` (`u32[4]` is the `4 MiB` ring capacity `0x400000`):
   ```python
   import struct
   raw = open("dumps/ring.bin", "rb").read()
   assert raw[:8] == b"SANTONIL"
   wpos = struct.unpack_from("<I", raw, 20)[0]
   open("dumps/boot_full.txt", "wb").write(raw[512:512 + wpos])
   ```

### Known Tooling Quirks
- Running `git` inside WSL shows false CRLF diffs across tracked files — run `git add`/`commit`/`push`/`status` from Windows PowerShell, and stage files explicitly (never `git add -A`; `llvm-bin` is an untracked 0-byte file in the root).
- `tests/run_tests.sh` currently stops early in WSL on a pre-existing `bsd/dev/santoni_sdhci.c:1505` hunk failure (CRLF mismatch); run `check_patch.py` directly on new patches as well.
- If `git`/`gh` time out on port `443`, check `HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings` (`ProxyEnable` / `ProxyServer`) and pass `HTTP_PROXY`/`HTTPS_PROXY` per command rather than changing global settings.

---

## 6. Deferred Milestones (After Wi-Fi Join/DHCP/Safari)
1. Fix `DIAG_CNTL_CMD_FEATURE_MASK` `plen >= 4u` (`0229`, if needed for join/long-term stability).
2. Complete WPA2-PSK join → DHCP → Safari verification on hardware.
3. Power-button lock reliability + real panel sleep (`sweetfb_stayon=0`).
4. Optional boot/UX tuning: `--disable-looping-daemons`, `x00tdhs200=192` re-test, clean up obsolete scratch root images if approved.
5. Future peripherals: USB-ECM (`DWC3` `0x0a800000`), audio, sensors, cellular.
