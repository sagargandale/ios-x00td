# Working on `ios-x00td` (branch `x00td`)

> **Read [DEVELOPMENT_X00TD.md](DEVELOPMENT_X00TD.md) and the tail of [NOTES.md](NOTES.md) before touching code or hardware.**

## Current State & Resume Point (Paused 2026-12-31)
- Active branch: `x00td` (`fork` = `https://github.com/sagargandale/ios-x00td.git`).
- Latest kernel commit: `aabd322` (`0228`, CI run `52521895411` `success`).
- Last image flashed: `shim-boot-0228-diag1.img` (`x00td_diag=1`, `x00td_smmu=1`, `sweetlog=1`).
- Proven in `boot53`: QRTR `0x1001` `DIAG` service fixed `dog_hb.c:266:Task starvation: diag` (`MPSS` alive past `195 s`, `GFSR=0`).
- **Next step**: test **Settings -> Wi-Fi** join on `0228-diag1` (tap Power once if it stalls on the Apple logo: `boot53` logged `SWEET FB: display off ignored` at `swap 3`), pull `mmcblk0p13`, and if needed ship `0229` changing `DIAG_CNTL_CMD_FEATURE_MASK` from `plen >= 8u` to `plen >= 4u` (modem sent `plen=7`).

## Non-Negotiable Rules for AI Agents
- **No `Co-Authored-By:` trailer** in git commits (subject + body only).
- **Never commit** device dumps (`dumps/`), serials, IMEIs, MAC addresses, Wi-Fi SSIDs/passphrases, `llvm-bin`, or vendor/Apple firmware binaries. Use explicit `git add <file...>` (never `git add -A`).
- **Never push a second commit while a desired CI run is active** — `.github/workflows/xnu.yml` cancels the earlier run. Note docs/tools pushes do not trigger CI (only `xnu/patches/**`, `resources/**`, `.github/workflows/xnu.yml`).
- **Never edit older patches** (`0200`–`0228`); add a new numbered patch (`0229-*.patch`), keep `drivers/wifi/TopazModem.cpp` (and other `drivers/` mirrors) an exact LF byte mirror of the patched XNU file, and update `tests/run_tests.sh` and `NOTES.md`.
- **Always validate locally before spending a ~20 min CI build**: `tools/check_patch.py`, `git apply --check`, mirror `cmp -s`, and `clang-18`/`clang++-18 -fsyntax-only` with an EOF probe (`-DPRIVATE` for `x00td_wifi_net.c`; host `memory_order` noise inside `OSDefineMetaClassAndStructors` is expected for `HakiosWLAN.cpp` if EOF is reached).
- **Research upstream before guessing** (see upstream list in `DEVELOPMENT_X00TD.md`): `LineageOS/android_kernel_asus_sdm660`, `linux-msm/diag`, `linux-msm/qrtr`, `omamobile/omamobile` (`x00qd` PR #1441), `oosexgang/hakios-xnu-kernel`, `MakrSas/topaz-woa`, mainline `sdm630.dtsi`/`arm-smmu-qcom.c`/`clk-smd-rpm.c`/`qcom_glink_native.c`/`ath10k`.
- **Never overwrite** `fsg` (`p11`), `fsc` (`p42`), `modemst1` (`p44`), `modemst2` (`p45`), or `persist` (`p46`). Confirm destructive steps (`userdata` reflash, deleting backups/images) with the user first.

## X00TD Environment & Tooling Gotchas
- **Flashing**: X00TD ABL rejects `fastboot boot`; always use `fastboot flash boot <img.img> && fastboot reboot`. Pack CI kernels with [tools/x00td_pack_boot.py](tools/x00td_pack_boot.py) (transplants CI `SWEETXNU` header/segments onto a proven `10016 B` ADT + `50 B` ramdisk base, `dtb_diff=0`).
- **TWRP log pull**: flash `dumps\twrp-x00t.img`, dump `/dev/block/mmcblk0p13` (`bs=4096 count=1025`), slice `raw[512:512 + wpos]` where **`wpos` is `u32[5]` at byte offset `20`** (offset `16` is the `0x400000` capacity!).
- **Git / proxy on Windows**: run `git` from Windows PowerShell (WSL `git` shows false CRLF diffs). If `git`/`gh` time out on port `443`, check `HKCU:\Software\Microsoft\Windows\CurrentVersion\Internet Settings` and set `HTTP_PROXY`/`HTTPS_PROXY` per command.
- **Pre-existing WSL test quirk**: `tests/run_tests.sh` currently stops early in WSL on `bsd/dev/santoni_sdhci.c:1505` (CRLF); also run `check_patch.py` directly on your new patch.
- **Avoid repeating fixed dead ends**: `anoc2_smmu` hangs on `CB4` (use `x00td_smmu=1` -> minimal `CB6`); `0227` `boot51` crashed `MPSS` in `14 ms` by sending GLINK `CMD_INTENT`+`CMD_SIGNALS` before remote `CMD_OPEN` (keep `x00td_diag=1` QRTR `0x1001`); `SIOCGIFMEDIA == SIOCGIFMEDIA64 == 0xc02c6938` under `#pragma pack(4)` (do not add a duplicate `case SIOCGIFMEDIA:`); `0213` 3-thread scaler broke UI/touch (reverted in `0214`); raw `SPMI` reads at `0x0800f000`/`0x0800a000` panicked (`boot28`).

---

## Inherited `ios-sweet` / `ios-whyred` Notes

# Working on ios-sweet

- Read `NOTES.md` before starting; it contains the project goal, hardware facts,
  current blocker, local artifact locations and the next concrete action.
- The user switches agents frequently. Update the active handoff in `NOTES.md`
  after each milestone and before stopping. Record commits, CI run IDs, exact
  build/boot results and unfinished work. Distinguish observations from guesses.
- Commit completed changes. Do **not** add any `Co-Authored-By:` trailer (user request, 2026-10-31); the message is just the subject and body. Use the GitHub REST API for Actions builds and logs (`gh` is not installed).
  Local single-file cross-compiles are useful before spending a CI run.
- Leverage OpenCode for task delegation:
  - Use DeepSeek v4.1 Flash (`opencode run -m opencode/deepseek-v4.1-flash-free --auto "<prompt>"`) for reasoning, hardware register analysis, debugging, and authoring code modifications.
- Device bring-up uses temporary `fastboot boot` images. Preserve the Android
  installation and partition backups. The user approved (2026-10-15) using
  internal UFS for iOS and said Android may be deleted: the iOS root goes
  into the existing `userdata` partition (no GPT changes). Keep bootloaders,
  recovery, modem, persist and the backups intact, and confirm each
  destructive step with the user before running it.
- Keep device dumps, serial numbers and downloaded Apple artifacts out of git.

## Reference sources (user instruction, 2026-10-26)

When something on the whyred port cannot be worked out from XNU alone, check
the Android / Linux sources for this exact phone before guessing:

- `../refs/whyred-android/` (durable local copy, outside git):
  - `sdhci-msm.c`, `sdhci.c`, `sdhci.h` - Qualcomm's SDCC v5 driver from the
    MIUI/whyred kernel. Source of the confirmed vendor behaviour:
    `qcom,bus-width=<8>`, 25 MHz in `qcom,clk-rates`,
    `SDHCI_QUIRK2_USE_RESERVED_MAX_TIMEOUT` (TMO `0x0F` legal),
    `SDHCI_QUIRK2_RDWR_TX_ACTIVE_EOT`, and `CORE_PWRSAVE_DLL` (vendor spec 3
    bit 3) cleared outside HS400.
  - `dts_sdm660_whyred.dtsi`, `dts_sdm636_whyred.dtsi`,
    `dts_sdm660-mtp_whyred.dtsi` - the phone's SDCC, GCC, pinctrl and
    regulator nodes.
- `/home/n1709/linux/` - mainline Linux (7.2.10) with
  `drivers/mmc/host/sdhci-msm.c` and `drivers/mmc/host/sdhci.c`; useful for
  the standard SDHCI state machine and quirks.
- The MIUI files came from the Xiaomi whyred kernel source (`whyred-o-oss` /
  `whyred-q-oss` branches on Xiaomi_Kernel_OpenSource). If the local copy is
  lost, re-fetch those files rather than reconstructing register behaviour
  from memory.
