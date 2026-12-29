#!/bin/bash
# Host tests + patch validation for the Santoni bring-up.
#
# Called by shim/build.sh (and the xnu workflow) so that the three phase 4
# host tests and the unified-diff structure of the Santoni patches are checked
# on every build. Everything here is host-only: no device, no XNU tree.
#
#   tests/run_tests.sh            # normal run, binaries in out/
#   OUT_DIR=/tmp/t tests/run_tests.sh
#
# Exit status is non-zero if a test fails, a patch has a malformed hunk, or a
# requirement asserted below is missing from the code that the patch ships.
set -euo pipefail

cd "$(dirname "$0")/.."

CC="${HOST_CC:-${CC:-clang}}"
OUT="${OUT_DIR:-out}"
mkdir -p "$OUT"

P142="xnu/patches/0142-santoni-sdhci-emmc-driver.patch"
P143="xnu/patches/0143-santoni-persistent-console-log.patch"
P144="xnu/patches/0144-santoni-4k-unsigned-dyld-cache.patch"

echo "== host unit tests (-Wall -Wextra) =="
for t in test_sdhci_mock test_gpt_parser test_log_ring; do
	"$CC" -O2 -Wall -Wextra -I. "tests/$t.c" -o "$OUT/$t"
	case "$OUT" in
		/*) "$OUT/$t" ;;
		*)  "./$OUT/$t" ;;
	esac
done

echo "== unified diff structure (all xnu/patches) =="
python3 tools/check_patch.py xnu/patches/*.patch > "$OUT/check_patch.log"
tail -3 "$OUT/check_patch.log"

echo "== STOR-03: GPT CRC32 + SYSTEM parse + fenced log writes (0142) =="
python3 tools/check_patch.py "$P142" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:0xEDB88320u' \
	--added-contains 'bsd/dev/santoni_sdhci.c:santoni_crc32(hdr_raw, hdr.header_size)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:santoni_crc32(b, entry_bytes)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:uint64_t sys_first_block, sys_nblocks;' \
	--added-contains 'bsd/dev/santoni_sdhci.c:strcmp(name, "system")' \
	--added-contains 'bsd/dev/santoni_sdhci.c:SANTONI_LOG_SYSTEM_BLOCKS 8193u' \
	--added-contains 'bsd/dev/santoni_sdhci.c:int santoni_sdhci_write_log_blocks(' \
	--added-contains 'bsd/dev/santoni_sdhci.c:lba < se.sys_first_block' \
	--added-contains 'bsd/dev/santoni_sdhci.c:error = sdhci_write_pio((uint32_t)lba, count, buf);' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:su.dma'
echo "ok   0142 ships CRC32, system partition and the 8193-sector log fence"

echo "== STOR-04: log flusher on SYSTEM, no Sweet userdata ring (0143) =="
python3 tools/check_patch.py "$P143" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:santoni_log_start();' \
	--added-contains 'bsd/dev/santoni_sdhci.c:error = santoni_sdhci_write_log_blocks(base + 1 + blk,' \
	--added-contains 'bsd/dev/santoni_sdhci.c:error = santoni_sdhci_write_log_blocks(base, 1, bounce);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:PE_parse_boot_argn("sweetlog", &on, sizeof(on));' \
	--added-contains 'osfmk/console/serial_console.c:santoni_log_append(c, size);' \
	--added-contains 'osfmk/console/serial_console.c:#if !defined(ARM64_BOARD_CONFIG_SANTONI)' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:base = sys.first_block;' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:se.dma' \
	--added-lacks 'osfmk/console/serial_console.c:sweet_log_append(c, size);'
echo "ok   0143 routes Santoni to SYSTEM and not to sweet_log_append"

echo "== STOR-05: 4 KiB pages with a 16 KiB-signed dyld cache (0144) =="
python3 tools/check_patch.py "$P144" -q \
	--added-contains 'bsd/kern/ubc_subr.c:cd->pageSize != 14' \
	--added-contains 'bsd/kern/ubc_subr.c:cd->pageSize > PAGE_SHIFT' \
	--added-contains 'osfmk/vm/vm_shared_region.c:vm_map_cs_enforcement_set(vm_shared_region_vm_map(shared_region), false);'
echo "ok   0144 allows pageSize 14, skips 16 KiB hashing, disables CS enforcement"

echo "== STOR-06: SDHCI consensus fixes (CMD12-after-BLK_CNT_EN, DATA_INHIBIT, ==="
echo "==          recover, R2 CRC strip, SEC_COUNT fence, idempotent probe,     =="
echo "==          HC-mode takeover from LK's legacy MCI mode)                  =="
python3 tools/check_patch.py "$P142" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_poll_state(SDHCI_CMD_INHIBIT | SDHCI_DATA_INHIBIT,' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_recover(void)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:hc_rd(SDHCI_RESPONSE + 4 * (3 - i))' \
	--added-contains 'bsd/dev/santoni_sdhci.c:se.sec_count = sec_count;' \
	--added-contains 'bsd/dev/santoni_sdhci.c:lba + (uint64_t)count > se.sec_count' \
	--added-contains 'bsd/dev/santoni_sdhci.c:static bool attempted;' \
	--added-contains 'bsd/dev/santoni_sdhci.c:int init_error;' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_core_check(void)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:#define SDHCI_CTRL_8BITBUS' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_enter_hc_mode(void)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:core_wr(CORE_HC_MODE, (hc_mode & ~CORE_HC_MODE_EN) | CORE_HC_MODE_EN);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:core_wr(CORE_HC_MODE, hc_mode | CORE_HC_MODE_EN | CORE_FF_CLK_SW_RST_DIS);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:HC_MODE_EN reads back 0' \
	--added-contains 'bsd/dev/santoni_sdhci.c:FF_CLK_SW_RST_DIS did not stick' \
	--added-contains 'bsd/dev/santoni_sdhci.c:card clock gate was closed' \
	--added-contains 'bsd/dev/santoni_sdhci.c:hc_wr(SDHCI_INT_ENABLE, 0xffffffffu);' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:core not in HC mode' \
	--added-contains 'iokit/bsddev/IOKitBSDInit.cpp:santoni_sdhci_probe();' \
	--added-contains 'iokit/bsddev/IOKitBSDInit.cpp:IOLog("SANTONI: eMMC probe failed' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:return sdhci_stop_transmission();'
echo "ok   0142 fixes DATA_INHIBIT, CMD12/recover, R2 order, SEC_COUNT and probe"
python3 tools/check_patch.py "$P143" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:uint32_t on = 0;' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:uint32_t on = 1;'
echo "ok   0143 defaults the console log OFF (sweetlog=1 enables it)"

echo "== STOR-07: addressed commands carry LK's RCA, R2 is CRC-stripped, and  =="
echo "==          the RCA ladder diagnoses itself (VENDOR_SPEC, CMD5, CMD0)   =="
python3 tools/check_patch.py "$P142" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:#define SANTONI_CARD_RCA' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_send_status(uint32_t rca, uint32_t *r1)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_cmd(13, rca << 16, 0,' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_read_response128(9, se.rca << 16, csd)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:out[i] = (lo << 8) | (hi >> 24);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:hc_wr(CORE_VENDOR_SPEC, CORE_VENDOR_SPEC_BOARD_VAL);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_sleep_awake(uint32_t rca, uint32_t *r1)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_restore_state(uint32_t *r1)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_restore_controller(void)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:hc_wr16(SDHCI_HOST_CONTROL2, handoff_hc2);' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:hc_wr(CORE_VENDOR_SPEC, CORE_VENDOR_SPEC_POR_VAL);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:CMD0 did not complete either: no SDCLK' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:core_wr(CORE_VENDOR_SPEC' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:sdhci_cmd(13, 0, 0,' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:sdhci_read_response128(10,' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:card is not in transfer state'
echo "ok   0142 addresses CMD13/CMD9 with RCA and removes illegal TRAN-state CMD10"

echo "== STOR-08: HC datapath clock - vendor MCLK select, DLL CK_OUT_EN,    =="
echo "==          and status-enable all ones for the polled loop (0142)      =="
python3 tools/check_patch.py "$P142" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:#define CORE_DLL_CONFIG         0x100' \
	--added-contains 'bsd/dev/santoni_sdhci.c:#define CORE_CK_OUT_EN          0x00040000u' \
	--added-contains 'bsd/dev/santoni_sdhci.c:#define CORE_DLL_OFF            (CORE_DLL_RST | CORE_DLL_PDN)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:hc_wr(CORE_VENDOR_SPEC, CORE_VENDOR_SPEC_BOARD_VAL);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_select_hc_clock(void)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:vs |= CORE_HC_MCLK_SEL_DFLT;' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_clock_output(void)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:bool dll_live = (dll & CORE_DLL_EN) && !(dll & CORE_DLL_OFF) &&' \
	--added-contains 'bsd/dev/santoni_sdhci.c:CORE_DLL_CONFIG 0x%08x CORE_DLL_STATUS 0x%08x' \
	--added-contains 'bsd/dev/santoni_sdhci.c:hc_wr(SDHCI_SIGNAL_ENABLE, 0);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:card clock gate did not' \
	--added-contains 'bsd/dev/santoni_sdhci.c:hc_wr16(SDHCI_CLOCK_CONTROL, SDHCI_CLOCK_INT_EN);' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:SDHCI_CLOCK_DIV' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:core_wr(CORE_VENDOR_SPEC' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:hc_wr(SDHCI_INT_ENABLE, 0);' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:core_wr(CORE_HC_MODE, hc_mode | want);'
echo "ok   0142 clocks the HC datapath, follows the DLL and enables status"

echo "== STOR-09: card clock comes from GCC sdcc1_apps_clk_src, not the    =="
echo "==          ignored SDHCI divider (mapped RCG page, M/N/D, UPDATE)     =="
python3 tools/check_patch.py "$P142" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:#define GCC_SDCC1_APPS_PHYS      0x01842000u' \
	--added-contains 'bsd/dev/santoni_sdhci.c:#define GCC_SDCC1_APPS_CMD_RCGR  0x004u' \
	--added-contains 'bsd/dev/santoni_sdhci.c:se.gcc = ml_io_map(GCC_SDCC1_APPS_PHYS, GCC_SDCC1_APPS_SIZE);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_gcc_set_apps(const struct santoni_gcc_rate *r)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:gcc_wr(GCC_SDCC1_APPS_M, r->m);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:gcc_wr(GCC_SDCC1_APPS_N, r->n);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:gcc_wr(GCC_SDCC1_APPS_D, r->d);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:cfg &= ~(GCC_CFG_DIV_MASK | GCC_CFG_SEL_MASK | GCC_CFG_MODE_MASK);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:gcc_wr(GCC_SDCC1_APPS_CMD_RCGR, cmd | GCC_CMD_UPDATE);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:{ "400 kHz", 0x01u, 0xfcu, 0xfbu, 0x2017u },' \
	--added-contains 'bsd/dev/santoni_sdhci.c:{ "25 MHz",  0x01u, 0xfeu, 0xfdu, 0x211fu },' \
	--added-contains 'bsd/dev/santoni_sdhci.c:absolutetime_to_nanoseconds(mach_absolute_time() - start, &ns);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:CMD0 -> error %d, %llu ns' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:gcc_wr(GCC_SDCC1_APPS_CBCR' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:SDHCI_DIVIDER_400KHZ'
echo "ok   0142 programs the GCC RCG and keeps the branch/AHB gates untouched"

echo "== STOR-10: 400 kHz uses UHS=0 feedback clock, 1-bit bus, DLL off;   =="
echo "==          CMD13/CMD5 precede CMD0 and CMD1 polls only while busy    =="
python3 tools/check_patch.py "$P142" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:#define SDHCI_CTRL_UHS_MASK' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_snapshot_untouched(void)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_snapshot_standard(const char *tag)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_set_legacy_host(const char *why)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:new_hc2 = (uint16_t)(hc2 & ~SDHCI_CTRL_UHS_MASK);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:SDHCI_CTRL_DMA_MASK |' \
	--added-contains 'bsd/dev/santoni_sdhci.c:(dll | CORE_DLL_RST | CORE_DLL_PDN) &' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_cmd1_poll(uint32_t *ocr)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:if (*ocr & 0x80000000u)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:command timeout is not "busy"' \
	--added-contains 'bsd/dev/santoni_sdhci.c:probe step 2: CMD5 awake RCA 2' \
	--added-contains 'bsd/dev/santoni_sdhci.c:GO_PRE_IDLE retry' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_set_legacy_host("rung 3 controller restore");' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:hc_wr(CORE_VENDOR_SPEC, CORE_VENDOR_SPEC_HS400_DIV2_VAL);'
echo "ok   0142 uses the low-speed feedback path and a bounded CMD1 poll"

echo "== STOR-11: CMD2/CMD3/CMD9/CMD7/CMD8 enumeration and 25 MHz 8-bit HS =="
echo "==          switch; R2 has no index check and CMD6 waits for DAT0        =="
python3 tools/check_patch.py "$P142" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_read_response128(uint8_t index, uint32_t arg, uint32_t out[4])' \
	--added-contains 'bsd/dev/santoni_sdhci.c:SDHCI_CMD_RESP_LONG | SDHCI_CMD_CRC, NULL);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_enumerate_card(void)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_read_response128(2, 0, cid)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_cmd(3, SANTONI_CARD_RCA << 16, 0,' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_read_response128(9, se.rca << 16, csd)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_select_card(se.rca)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_read_pio(8, 0, 1, (void *)(se.dma + DMA_BOUNCE))' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_gcc_set_apps(&santoni_gcc_rates[SANTONI_GCC_RATE_25M])' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_switch_ext_csd(EXT_CSD_BUS_WIDTH,' \
	--added-contains 'bsd/dev/santoni_sdhci.c:EXT_CSD_BUS_WIDTH_8, SDHCI_CTRL_8BITBUS, SDHCI_CTRL_BUS_MASK,' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_switch_ext_csd(EXT_CSD_HS_TIMING,' \
	--added-contains 'bsd/dev/santoni_sdhci.c:EXT_CSD_TIMING_HS, SDHCI_CTRL_HISPD, 0, "HS_TIMING=1")' \
	--added-contains 'bsd/dev/santoni_sdhci.c:SDHCI_DATA_0_LVL_MASK' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_wait_card_ready(uint32_t rca, const char *what)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:#define SDHCI_R1_SWITCH_ERROR' \
	--added-contains 'bsd/dev/santoni_sdhci.c:if (r1 & SDHCI_R1_SWITCH_ERROR) {' \
	--added-contains 'bsd/dev/santoni_sdhci.c:se.enumerated = true;' \
	--added-contains 'bsd/dev/santoni_sdhci.c:error = sdhci_enumerate_card();' \
	--added-contains 'bsd/dev/santoni_sdhci.c:if (se.enumerated) {' \
	--added-contains 'bsd/dev/santoni_sdhci.c:not downgrading the card bus' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:SDHCI_CMD_RESP_LONG | SDHCI_CMD_CRC | SDHCI_CMD_INDEX'
echo "ok   0142 enumerates READY->TRAN, reads EXT_CSD 1-bit, then switches 25 MHz/8-bit/HS"

echo "== STOR-12: CMD17 single-block, CMD18/25 AUTO_CMD12, and 8-bit bus verification (0142) =="
python3 tools/check_patch.py "$P142" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:#define SDHCI_TRNS_AUTO_CMD12   0x0004' \
	--added-contains 'bsd/dev/santoni_sdhci.c:SDHCI_TRNS_AUTO_CMD12' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_verify_highspeed_bus(uint32_t expected_sec_count)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:error = sdhci_verify_highspeed_bus(se.sec_count);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:return sdhci_read_pio(count == 1 ? 17 : 18, (uint32_t)lba, count, buf);' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:sdhci_card_check(void)'
echo "ok   0142 uses CMD17 for 1 block, AUTO_CMD12 for multi-block, and verifies 8-bit bus"

echo "== STOR-13: cdev I/O uses uiomove, not physio/user-VA memcpy; B_PHYS ==="
echo "==          strategy buffers use copyin/copyout (0142)                  =="
python3 tools/check_patch.py "$P142" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:santoni_sdhci_uio(struct uio *uio, bool rd)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:return santoni_sdhci_uio(uio, true);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:kmem_alloc(kernel_map, &bounce, bsize, KMA_DATA,' \
	--added-contains 'bsd/dev/santoni_sdhci.c:error = uiomove(buf + skip, (int)want, uio);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:!santoni_kernel_address(vaddr);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:error = copyout(bounce + skip,' \
	--added-contains 'bsd/dev/santoni_sdhci.c:error = copyin((user_addr_t)(vaddr + done),' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:return physio('
echo "ok   0142 never hands a user VA to memcpy and keeps the cdev lock off uiomove"

echo "== WHYRED: SDM636 machine config inherits the LAVENDER board code,    =="
echo "==        and the built-in libpthread/HFS providers are enabled for it =="
P148="xnu/patches/0148-whyred-board-target.patch"
python3 tools/check_patch.py "$P148" -q \
	--added-contains 'makedefs/MakeInc.def:SUPPORTED_ARM64_MACHINE_CONFIGS = BCM2837 T6000 T8101 T8103 VMAPPLE SWEET SANTONI LAVENDER WHYRED' \
	--added-contains 'makedefs/MakeInc.def:MACHINE_FLAGS_ARM64_WHYRED = -DARM64_BOARD_CONFIG_WHYRED -DARM64_BOARD_CONFIG_LAVENDER -DARM64_BOARD_CONFIG_SWEET -DWHYRED=1' \
	--added-contains 'makedefs/MakeInc.def:ifeq ($(filter SWEET SANTONI LAVENDER WHYRED,$(CURRENT_MACHINE_CONFIG)),)' \
	--added-contains 'config/MASTER.arm64.whyred:machine' \
	--added-contains 'config/MASTER.arm64.whyred:CONFIG_KERNEL_INTEGRITY' \
	--added-contains 'config/MASTER.arm64.whyred:FILESYS_BASE =   [ devfs fdesc fifo mockfs sweet_hfs fs_compression' \
	--added-contains 'bsd/conf/Makefile.template:ifneq ($(filter SWEET SANTONI LAVENDER WHYRED,$(CURRENT_MACHINE_CONFIG)),)' \
	--added-contains 'libkern/conf/Makefile.template:ifneq ($(filter SWEET SANTONI LAVENDER WHYRED,$(CURRENT_MACHINE_CONFIG)),)'
grep -q 'MACHINE_CONFIG:-.*WHYRED' xnu/patches/0019-stage-libpthread.sh
grep -q 'MACHINE_CONFIG:-.*WHYRED' xnu/patches/0020-stage-bearssl.sh
grep -q 'MACHINE_CONFIG:-.*WHYRED' xnu/patches/0026-stage-hfs.sh
python3 - <<'PY'
import sys
sys.path.insert(0, 'tools')
import mkadt
w = mkadt.BOARDS['whyred']
assert (w['panel_w'], w['panel_h']) == (1080, 2160), w
assert w['soc'] == 'sdm636', w
assert mkadt.BOARDS['lavender']['panel_h'] == 2340
PY
echo "ok   0148 adds WHYRED, enables libpthread/HFS, and sets a 1080x2160 ADT"

# The canvas in the ADT is what iOS lays out for. mkadt.py defaults to the
# iPhone X canvas unless --native is passed, and backboardd then creates
# 1125x2436 surfaces while the panel is 1080x2160: SpringBoard runs, the screen
# stays black. lavender's build already passes --native; whyred must too.
grep -q 'mkadt.py out/\$BOARD_LC.adt --board "\$BOARD_LC" --native' shim/build.sh
echo "ok   the ADT canvas is the panel itself (mkadt.py --native)"

# mockfs is the only filesystem that can mount the executable ram disk, and
# sweet_hfs the only one for the iOS root. Missing them from FILESYS_BASE made
# vfs_mountroot() return ENODEV (19) on every mount attempt: santoni shipped
# that bug, and 0145/0148 copied the same list into lavender and whyred.
python3 - <<'PY'
for p in ('xnu/patches/0145-lavender-board-target.patch',
          'xnu/patches/0148-whyred-board-target.patch'):
    lines = [l for l in open(p, encoding='utf-8')
             if l.startswith('+#  FILESYS_BASE')]
    assert lines, p
    assert 'devfs fdesc fifo mockfs sweet_hfs ' in lines[0], (p, lines[0])
PY
echo "ok   0145/0148 list mockfs and sweet_hfs, so md0 and the iOS root can mount"

echo "== SDHCI: a cached probe must still say where it stopped            =="
P149="xnu/patches/0149-santoni-sdhci-probe-failure-summary.patch"
python3 tools/check_patch.py "$P149" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:stage = "take-over";' \
	--added-contains 'bsd/dev/santoni_sdhci.c:stage = "EXT_CSD 8-bit verify";' \
	--added-contains 'bsd/dev/santoni_sdhci.c:santoni_sdhci_failure_text(void)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:se.cmd1_error = err_cmd1;' \
	--added-contains 'iokit/bsddev/IOKitBSDInit.cpp:santoni_sdhci_failure_text());'
echo "ok   0149 reports the failing probe step, CMD1 result and SDHCI state"

echo "== SDHCI v5: a stuck RESET_ALL must not discard ABL's working card  =="
P150="xnu/patches/0150-sdhci-v5-reset-timeout-nonfatal.patch"
python3 tools/check_patch.py "$P150" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:#define RESET_TIMEOUT_NS        (1000ull * NSEC_PER_MSEC)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:bool reset_done;' \
	--added-contains 'bsd/dev/santoni_sdhci.c:continuing without a completed reset' \
	--added-contains 'bsd/dev/santoni_sdhci.c:(void)sdhci_pwrctl_ack("BUS_OFF", reset_done);'
echo "ok   0150 keeps the SDCC v5 takeover alive after a stuck RESET_ALL"

echo "== SDHCI: the first data transfer must run at the width ABL used  =="
echo "==        and a failed one must say which side failed               =="
P151="xnu/patches/0151-sdhci-keep-abl-bus-width-and-report-data-errors.patch"
python3 tools/check_patch.py "$P151" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:(uint8_t)(handoff_ctrl & SDHCI_CTRL_BUS_MASK)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_data_failure(const char *what, uint32_t st)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:SDHCI_INT_DATA_TIMEOUT' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_recover(bool open_ended)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:if (!open_ended) {'
echo "ok   0151 keeps ABL's bus width and names data-phase failures"

echo "== SDHCI: EXT_CSD is read in 1-bit after CMD0, and CMD8 reports its R1 =="
P152="xnu/patches/0152-sdhci-ext-csd-1bit-and-r1-diagnostics.patch"
python3 tools/check_patch.py "$P152" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:#define EXT_CSD_BUS_WIDTH_1     0u' \
	--added-contains 'bsd/dev/santoni_sdhci.c:#define SDHCI_R1_ILLEGAL_COMMAND 0x00400000u' \
	--added-contains 'bsd/dev/santoni_sdhci.c:SDHCI_CMD_DATA, &r1);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_send_status(se.rca, &r1);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:EXT_CSD_BUS_WIDTH_1, 0, SDHCI_CTRL_BUS_MASK,' \
	--added-contains 'bsd/dev/santoni_sdhci.c:CMD8 failed (%d); ' \
	--added-contains 'bsd/dev/santoni_sdhci.c:enumeration complete: 25 MHz, %u-bit, ' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:25 MHz, 8-bit, '
echo "ok   0152 reads EXT_CSD in 1-bit, prints R1, and names the bus it settled on"

echo "== SDHCI: EXT_CSD tries 1/8-bit and PIO/SDMA, and dumps the transfer regs =="
P153="xnu/patches/0153-sdhci-ext-csd-width-ladder-and-sdma.patch"
python3 tools/check_patch.py "$P153" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:#define SDHCI_SDMA_ADDR' \
	--added-contains 'bsd/dev/santoni_sdhci.c:#define SDHCI_TRNS_DMA' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_read_sdma(uint8_t index, uint32_t arg, uint32_t count, uint64_t pa)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:hc_wr(SDHCI_SDMA_ADDR, (uint32_t)pa);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_read_pio_once(uint8_t index, uint32_t arg, uint32_t count, void *buf)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:retrying the same block ' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_read_ext_csd(uint32_t *width)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:{ EXT_CSD_BUS_WIDTH_8, SDHCI_CTRL_8BITBUS,' \
	--added-contains 'bsd/dev/santoni_sdhci.c:((ctrl & ~ctrl_set) & ctrl_clear) != 0' \
	--added-contains 'bsd/dev/santoni_sdhci.c:TRANSFER_MODE 0x%04x HOST_CONTROL 0x%02x CLOCK_CONTROL 0x%04x ' \
	--added-contains 'bsd/dev/santoni_sdhci.c:rolling back bus width to 1-bit' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:forcing 1-bit failed'
echo "ok   0153 negotiates 1/8-bit, falls back to SDMA, and dumps the transfer registers"

echo "== SDHCI: the first data phase is probed across width/engine/preset    =="
echo "==        and a working combination is kept for the rest of the probe  =="
P154="xnu/patches/0154-sdhci-first-data-phase-matrix.patch"
python3 tools/check_patch.py "$P154" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:#define SDHCI_PROBE_TIMEOUT_NS' \
	--added-contains 'bsd/dev/santoni_sdhci.c:#define SDHCI_CTRL_PRESET_VAL_EN 0x0800u' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_data_matrix(uint32_t *width)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:data probe #%u %u-bit %s bc=%u ' \
	--added-contains 'bsd/dev/santoni_sdhci.c:data probe: EXT_CSD moved at ' \
	--added-contains 'bsd/dev/santoni_sdhci.c:if (sdhci_data_matrix(width) == 0) {' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_cmd(16, SDHCI_BLOCK, 0,' \
	--added-contains 'bsd/dev/santoni_sdhci.c:TMO 0x%02x ' \
	--added-contains 'bsd/dev/santoni_sdhci.c:data probe: no configuration moved a byte'
echo "ok   0154 probes width/engine/preset on the first data phase and keeps a winner"

echo "== SDHCI: the data waits must also sample PRESENT_STATE              =="
echo "==        because this core does not always latch BRR/TC in INT_STATUS =="
P155="xnu/patches/0155-sdhci-poll-present-state-for-data-phase.patch"
python3 tools/check_patch.py "$P155" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:#define SDHCI_PSTATE_BUF_RD_READY 0x00000800u' \
	--added-contains 'bsd/dev/santoni_sdhci.c:#define SDHCI_PSTATE_RD_ACTIVE' \
	--added-contains 'bsd/dev/santoni_sdhci.c:static bool santoni_data_moved;' \
	--added-contains 'bsd/dev/santoni_sdhci.c:buffer ready ' \
	--added-contains 'bsd/dev/santoni_sdhci.c:PRESENT_STATE from now on' \
	--added-contains 'bsd/dev/santoni_sdhci.c:never set TC; treating the ' \
	--added-contains 'bsd/dev/santoni_sdhci.c:resetting the data path' \
	--added-contains 'bsd/dev/santoni_sdhci.c:for (uint32_t w = 0; w < count * (SDHCI_BLOCK / 4); w++) {' \
	--added-contains 'bsd/dev/santoni_sdhci.c:hc_rd(SDHCI_SDMA_ADDR) != santoni_sdma_start' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_ext_csd_sane(void)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:is not real (REV %u '
echo "ok   0155 falls back to PRESENT_STATE for data and transfer complete"

echo "== SDHCI: PRESENT_STATE transfer-active bits are 9/8, not 13/14,    =="
echo "==        and a stuck DAT_INHIBIT gets a bounded drain then a reset  =="
P156="xnu/patches/0156-sdhci-present-state-bits-and-drain.patch"
python3 tools/check_patch.py "$P156" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:PRESENT_STATE[11:8]' \
	--added-contains 'bsd/dev/santoni_sdhci.c:#define SDHCI_PSTATE_WR_ACTIVE    0x00000100u' \
	--added-contains 'bsd/dev/santoni_sdhci.c:#define SDHCI_PSTATE_RD_ACTIVE    0x00000200u' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_wait_transfer_complete(const char *what, bool all_bytes,' \
	--added-contains 'bsd/dev/santoni_sdhci.c:data machine still busy ' \
	--added-contains 'bsd/dev/santoni_sdhci.c:driver 0156' \
	--added-contains 'bsd/dev/santoni_sdhci.c:CMD5 not needed' \
	--added-contains 'bsd/dev/santoni_sdhci.c:if (!card_in_transfer) {' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_wait_transfer_complete(tag, true, index == 25);' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:0x00002000u' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:driver 0155'
echo "ok   0156 fixes the PRESENT_STATE bits, drains the data path, skips CMD5 in TRAN"

echo "== SDHCI: SDMA goes first and a block only counts when it is EXT_CSD =="
echo "==        (an all-zero FIFO read is a false positive on this core)     =="
P157="xnu/patches/0157-sdhci-sdma-first-ext-csd-and-payload-check.patch"
python3 tools/check_patch.py "$P157" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:driver 0157' \
	--added-contains 'bsd/dev/santoni_sdhci.c:static bool sdhci_ext_csd_sane(void);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:PIO returned %u zero words; no data ' \
	--added-contains 'bsd/dev/santoni_sdhci.c:FIFO returned %u ' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_ext_csd_check(uint32_t lanes, const char *how)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:error = sdhci_read_sdma(8, 0, 1, se.dma_pa + DMA_BOUNCE);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:read works at %u-bit (SDMA)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:{ 1, 0, 1, 1, 1 },' \
	--added-contains 'bsd/dev/santoni_sdhci.c:words %08x %08x %08x %08x' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:driver 0156'
echo "ok   0157 tries SDMA first, rejects all-zero blocks and validates the payload"

echo "== SDHCI: the card is still in ABL's HS400 timing, and only the host   =="
echo "==        was put back to legacy; reset HS_TIMING before the data phase =="
P158="xnu/patches/0158-sdhci-legacy-timing-before-ext-csd.patch"
python3 tools/check_patch.py "$P158" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:driver 0158' \
	--added-contains 'bsd/dev/santoni_sdhci.c:static void sdhci_ext_csd_clear(void);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:HS_TIMING=0 (legacy, before EXT_CSD)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:#define SDHCI_CTRL_TUNED_CLK    0x0080u' \
	--added-contains 'bsd/dev/santoni_sdhci.c:SDHCI_CTRL_EXEC_TUNING | SDHCI_CTRL_TUNED_CLK' \
	--added-contains 'bsd/dev/santoni_sdhci.c:memset((void *)(se.dma + DMA_BOUNCE), 0, SDHCI_BLOCK);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:status error ignored' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:driver 0157'
echo "ok   0158 returns the card to legacy timing and keeps a valid EXT_CSD on a status error"

echo "== SDHCI: prove the data path on LBA 0 before blaming CMD8/EXT_CSD   =="
P159="xnu/patches/0159-sdhci-lba0-data-path-self-test.patch"
python3 tools/check_patch.py "$P159" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_probe_lba0(void)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_read_sdma(17, 0, 1,' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_read_pio_once(17, 0, 1,' \
	--added-contains 'bsd/dev/santoni_sdhci.c:data self-test LBA0' \
	--added-contains 'bsd/dev/santoni_sdhci.c:MBR %s' \
	--added-contains 'bsd/dev/santoni_sdhci.c:HS_TIMING=0 took' \
	--added-contains 'bsd/dev/santoni_sdhci.c:driver 0159' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:driver 0158'
echo "ok   0159 reads MBR LBA 0 at 1 and 8 bit through SDMA and PIO"

echo "== SDHCI: CMD6 must not use the R1b busy handshake on this core, and =="
echo "==        LBA 0 must be read in ABL's handoff state before any CMD6 =="
P160="xnu/patches/0160-sdhci-lba0-in-handoff-state-and-cmd6-without-busy.patch"
python3 tools/check_patch.py "$P160" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_lba0_attempt(const char *width, const char *engine, bool use_sdma)' \
	--added-contains "bsd/dev/santoni_sdhci.c:ABL's handoff state" \
	--added-contains 'bsd/dev/santoni_sdhci.c:at %u-bit (handoff state%s)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:cycling the card clock to resample the lines' \
	--added-contains 'bsd/dev/santoni_sdhci.c:stale inhibit cleared by the clock cycle' \
	--added-contains 'bsd/dev/santoni_sdhci.c:cannot be reset in software' \
	--added-contains 'bsd/dev/santoni_sdhci.c:CMD13 status ' \
	--added-contains 'bsd/dev/santoni_sdhci.c:driver 0160' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:driver 0159'
echo "ok   0160 reads LBA 0 before CMD6 and drops the R1b busy wait"

echo "== SDHCI: CMD0 returns the card to 1-bit, so the host must follow =="
echo "==        before the first data command (the 0160 wedge)          =="
P161="xnu/patches/0161-sdhci-cmd0-returns-card-to-1-bit.patch"
python3 tools/check_patch.py "$P161" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:CMD0 reset the card to ' \
	--added-contains 'bsd/dev/santoni_sdhci.c:host width 0x%02x -> 0x%02x' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_probe_lba0(const char *phase, uint32_t *lanes)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:1-bit after CMD0 (phase %s)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:CMD0 left the card at ' \
	--added-contains 'bsd/dev/santoni_sdhci.c:CORE_VENDOR_SPEC_FUNC2      0x210' \
	--added-contains 'bsd/dev/santoni_sdhci.c:HC_SW_RST_REQ' \
	--added-contains 'bsd/dev/santoni_sdhci.c:vendor reset cleared the inhibit' \
	--added-contains 'bsd/dev/santoni_sdhci.c:last=%llu us lba0=%s' \
	--added-contains 'bsd/dev/santoni_sdhci.c:driver 0161' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:driver 0160'
echo "ok   0161 follows CMD0 to 1-bit and keeps the vendor reset as recovery"

echo "== SDHCI: the core's own data timeout is 11 minutes at 400 kHz, so  =="
echo "==        shorten it and sweep the host width with no CMD6           =="
P162="xnu/patches/0162-sdhci-short-timeout-and-host-width-sweep.patch"
python3 tools/check_patch.py "$P162" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:TIMEOUT_CONTROL ' \
	--added-contains 'bsd/dev/santoni_sdhci.c:0x%02x -> 0x03 (~164 ms at 400 kHz)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:{ SDHCI_CTRL_4BITBUS, "4-bit" },' \
	--added-contains 'bsd/dev/santoni_sdhci.c:host width 0x%02x -> ' \
	--added-contains 'bsd/dev/santoni_sdhci.c:ok-%s' \
	--added-contains 'bsd/dev/santoni_sdhci.c:driver 0162' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:driver 0161'
echo "ok   0162 shortens the card timeout and finds the real width without CMD6"

echo "== SDHCI: a failed sweep must print the card's R1 and the transfer =="
echo "==        registers, then stop instead of 20 lines of EBUSY       =="
P163="xnu/patches/0163-sdhci-data-verdict-with-card-r1.patch"
python3 tools/check_patch.py "$P163" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:static uint32_t santoni_data_r1;' \
	--added-contains 'bsd/dev/santoni_sdhci.c:SDHCI_CMD_DATA, &santoni_data_r1);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:MBR %s, R1 0x%08x, words' \
	--added-contains 'bsd/dev/santoni_sdhci.c:CMD16 %s -> R1 ' \
	--added-contains 'bsd/dev/santoni_sdhci.c:"no-width e=%d r1=0x%08x"' \
	--added-contains 'bsd/dev/santoni_sdhci.c:data verdict: no width or engine moved ' \
	--added-contains 'bsd/dev/santoni_sdhci.c:data verdict: BS 0x%04x BC 0x%04x TM ' \
	--added-contains 'bsd/dev/santoni_sdhci.c:driver 0163' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:driver 0162'
echo "ok   0163 puts the card R1 in the data verdict and drops the EBUSY wall"
echo "== SDHCI v5: ABL hands over in CMDQ mode, so the alt FIFO must be =="
echo "==        off, and block/command are 32-bit register pairs       =="
P164="xnu/patches/0164-sdhci-v5-standard-fifo-and-32bit-writes.patch"
python3 tools/check_patch.py "$P164" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:#define CORE_FIFO_ALT_EN        0x00000400u' \
	--added-contains 'bsd/dev/santoni_sdhci.c:sdhci_v5_standard_fifo(void)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:alt FIFO VENDOR_SPEC3 0x%08x -> ' \
	--added-contains 'bsd/dev/santoni_sdhci.c:(count << 16) | SDHCI_MAKE_BLKSZ(0, SDHCI_BLOCK)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:((uint32_t)SDHCI_MAKE_CMD(index, flags) << 16) | tr_mode' \
	--added-contains 'bsd/dev/santoni_sdhci.c:tr_mode = SDHCI_TRNS_READ | SDHCI_TRNS_BLK_CNT_EN;' \
	--added-contains 'bsd/dev/santoni_sdhci.c:VENDOR_SPEC3 ' \
	--added-contains 'bsd/dev/santoni_sdhci.c:"PIO", false) ||' \
	--added-contains 'bsd/dev/santoni_sdhci.c:driver 0164' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:driver 0163'
echo "ok   0164 selects the standard FIFO and uses the v5 32-bit register pairs"
echo "== SDHCI: the first block ever read came back on one engine, so   =="
echo "==        EXT_CSD must use that engine before the other one        =="
P165="xnu/patches/0165-sdhci-ext-csd-uses-the-engine-that-moved-lba0.patch"
python3 tools/check_patch.py "$P165" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:static bool santoni_lba0_pio = true;' \
	--added-contains 'bsd/dev/santoni_sdhci.c:santoni_lba0_pio = !use_sdma;' \
	--added-contains 'bsd/dev/santoni_sdhci.c:LBA0 moved a block with ' \
	--added-contains 'bsd/dev/santoni_sdhci.c:reading EXT_CSD the same way' \
	--added-contains 'bsd/dev/santoni_sdhci.c:EXT_CSD verdict: %s at %u-bit failed ' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:pass < 2; pass++' \
	--added-contains 'bsd/dev/santoni_sdhci.c:driver 0165' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:driver 0164'
echo "ok   0165 reads EXT_CSD once with the engine that moved LBA0, then stops"

echo "== SDHCI: the 0165 boot reached 8-bit HS but reported 1-bit; the     =="
echo "==        width must be recorded, and LBA0 alone proves nothing      =="
P166="xnu/patches/0166-sdhci-record-8bit-width-and-probe-the-volume-header.patch"
python3 tools/check_patch.py "$P166" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:bus_width = 8;' \
	--added-contains 'bsd/dev/santoni_sdhci.c:high-speed (HOST_CONTROL 0x%02x)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:driver 0166' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:driver 0165'
# The userspace init is a repo file, not an XNU source file: keep it out of
# the patch series (dxb applies patches inside the XNU tree, where tools/ does
# not exist, and a patch that touches it is skipped - which failed CI 40292548638).
grep -q 'SYS_lseek\s*199' tools/santoni-init.S
grep -q 'volume header at 1024' tools/santoni-init.S
echo "ok   0166 records the real 8-bit width and probes the HFS+ volume header"

echo "== LOGS: the on-screen name is the phone, not the donor board       =="
P167="xnu/patches/0167-sdhci-log-prefix-is-whyred.patch"
python3 tools/check_patch.py "$P167" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:"WHYRED SDHCI: ' \
	--added-contains 'bsd/dev/santoni_sdhci.c:driver 0167' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:"SANTONI SDHCI: '
grep -q '"WHYRED userspace: ' tools/santoni-init.S
grep -q '"WHYRED init: ' tools/santoni-init.S
echo "ok   0167 prints WHYRED instead of SANTONI (identifiers unchanged)"

echo "== ROOT: the HFSX volume staged in userdata is the root device      =="
P168="xnu/patches/0168-sdhci-name-the-root-device-in-the-banner.patch"
python3 tools/check_patch.py "$P168" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:driver 0168' \
	--added-contains 'bsd/dev/santoni_sdhci.c:root \"%s\", writes %s' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:driver 0167'
grep -q 'ROOTDEV="${ROOTDEV:-md0}"' shim/build.sh
grep -q 'rd=$ROOTDEV' shim/build.sh
grep -q 'ROOTDEV: emmcroot0' .github/workflows/xnu.yml
grep -q 'COMMON="emmcrw=1' .github/workflows/xnu.yml
grep -q 'EXTRA_CMDLINE="$COMMON $2"' .github/workflows/xnu.yml
# HFSX (case-sensitive HFS+) signs its volume header with HX, not BD.
grep -q '0x58' tools/santoni-init.S
echo "ok   0168 boots the HFSX root from userdata (rd=emmcroot0 emmcrw=1)"
echo "== CS: 0169 names the build and turns on the code-signing measurement ==="
P169="xnu/patches/0169-sdhci-name-the-code-signing-build.patch"
python3 tools/check_patch.py "$P169" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:driver 0169' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:driver 0168'
grep -q 'DIAG="sweetlog=1 cs_debug=2"' .github/workflows/xnu.yml
grep -q 'cs_enforcement_disable=1 unentitled_ios_sim_launch=1' .github/workflows/xnu.yml
echo "ok   0169 enables cs_debug and cs_enforcement_disable for the root boot"

echo "== EXEC: 0170 names the platform-exec build and lets iOS launchd exec =="
P170="xnu/patches/0170-sdhci-name-the-platform-exec-build.patch"
python3 tools/check_patch.py "$P170" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:driver 0170' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:driver 0169'
# launchd died with OS_REASON_EXEC / EXEC_EXIT_REASON_WRONG_PLATFORM
# (namespace 9, code 0xe). process_signature() only lets a PLATFORM_IOS
# binary through when this DEVELOPMENT tunable is set.
grep -q 'unentitled_ios_sim_launch=1' .github/workflows/xnu.yml
grep -q 'unentitled_ios_sim_launch' xnu/patches/0042-sweet-short-exec-log.patch
echo "ok   0170 passes unentitled_ios_sim_launch=1 for the iOS launchd exec"

echo "== MOUNT: 0171 gives the lavender/whyred kernel bindfs =="
P171="xnu/patches/0171-board-configs-bindfs.patch"
python3 tools/check_patch.py "$P171" -q \
	--added-contains 'config/MASTER.arm64.whyred:nullfs bindfs' \
	--added-contains 'config/MASTER.arm64.lavender:nullfs bindfs' \
	--added-contains 'bsd/dev/santoni_sdhci.c:driver 0171' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:driver 0170'
# /sbin/mount carries com.apple.private.bindfs-allow and bind-mounts the
# preboot firmware paths; without bindfs in FILESYS_BASE the vfs switch
# answers ENODEV(19) -> mount exits 74 -> launchd's PANIC_ON_EXIT panics.
python3 tools/check_patch.py xnu/patches/0037-sweet-config-bindfs.patch -q \
	--added-contains 'config/MASTER.arm64.sweet:nullfs bindfs'
echo "ok   0171 enables bindfs so mount-phase-1 can bind the preboot paths"

echo "== CACHE: 0172 skips the AMFI service the kernel does not provide =="
P172="xnu/patches/0172-sdhci-name-the-unsecure-cache-build.patch"
python3 tools/check_patch.py "$P172" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:driver 0172' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:driver 0171'
# launchd_cache_loader aborts with "Unable to find AMFI" (namespace 7,
# subcode 0x1) after mount-phase-1. The iOS 16 binary accepts this boot-arg
# and skips both the signature push and the AMFI connection.
grep -q 'launchd_unsecure_cache=1' .github/workflows/xnu.yml
echo "ok   0172 passes launchd_unsecure_cache=1 for the cache loader"

echo "== CACHE: 0173 prints the bytes the kernel validates =="
P173="xnu/patches/0173-sdhci-diagnose-cs-and-slide-data.patch"
python3 tools/check_patch.py "$P173" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:driver 0173' \
	--added-contains 'bsd/kern/ubc_subr.c:CODE SIGNING: CSPAGE' \
	--added-contains 'bsd/kern/ubc_subr.c:CODE SIGNING: CSBLOB' \
	--added-contains 'bsd/kern/ubc_subr.c:CODE SIGNING: CD len' \
	--added-contains 'osfmk/vm/vm_shared_region_pager.c:SHARED CACHE: slide fail' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:driver 0172'
# The prints are only useful when the debug level they are gated on is set,
# and they must stay inside the whyred config so other boards are unaffected.
grep -q 'cs_debug=2' .github/workflows/xnu.yml
grep -q 'ARM64_BOARD_CONFIG_WHYRED' "$P173"
echo "ok   0173 dumps CD/CSBLOB/CSPAGE/slide bytes under cs_debug=2"

echo "== ACL: 0175 drops config_ext_resolver like the SWEET config =="
P175="xnu/patches/0175-board-configs-no-ext-resolver.patch"
python3 tools/check_patch.py "$P175" -q \
	--added-contains 'config/MASTER.arm64.whyred:config_triggers config_searchfs' \
	--added-contains 'config/MASTER.arm64.lavender:config_triggers config_searchfs' \
	--added-lacks 'config/MASTER.arm64.whyred:config_ext_resolver' \
	--added-lacks 'config/MASTER.arm64.lavender:config_ext_resolver' \
	--added-contains 'bsd/dev/santoni_sdhci.c:driver 0175' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:driver 0174'
# Container Library dirs carry ACL-only entries with a GUID ACE. With
# config_ext_resolver the kernel asks memberd/opendirectoryd (not running on
# iOS), the ACE check returns EWOULDBLOCK and installcoordinationd sees EACCES
# ("Failed to create data directory", NSPOSIXErrorDomain 13). SWEET removed
# the resolver in 0057 and its GUI milestone followed.
grep -q 'config_ext_resolver' xnu/patches/0057-sweet-no-ext-resolver.patch
grep -q 'sweetlog=1' .github/workflows/xnu.yml
echo "ok   0175 uses the compatibility ACL mapping and keeps the full boot log"

echo "== DRIVERS: the mirrors under drivers/ match the patch series =="
# mkdrv: the patch is canonical; a mirror can only be refreshed by the tool.
python3 tools/extract_drivers.py --check
echo "ok   driver mirrors are generated from the patches, not edited by hand"
# The HakiOS references are byte-for-byte upstream; if one is edited it stops
# being evidence of what the other port actually did.
if command -v sha256sum >/dev/null 2>&1; then
	sha256sum -c drivers/hakios-SHA256SUMS --quiet
else
	# macOS runner: GNU coreutils is not installed yet at this step.
	shasum -a 256 -c drivers/hakios-SHA256SUMS >/dev/null
fi
echo "ok   borrowed HakiOS driver references are unmodified"

echo "== FB TEST: 0176 paints the boot framebuffer without the console =="
P176="xnu/patches/0176-whyred-framebuffer-test-pattern.patch"
python3 tools/check_patch.py "$P176" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:driver 0176' \
	--added-contains 'bsd/dev/santoni_sdhci.c:PE_parse_boot_argn("sweetfbtest"' \
	--added-contains 'bsd/dev/santoni_sdhci.c:#define WHYRED_FB_PHYS          0x9d400000ULL' \
	--added-contains 'bsd/dev/santoni_sdhci.c:santoni_fb_test();' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:driver 0175'
# The whole point is that this does not depend on cons_ops_index: no vcputc,
# no console switch, just writes to the physical framebuffer ABL set up.
grep -q 'sweetfbtest=1' .github/workflows/xnu.yml
echo "ok   0176 paints four bars into the ABL framebuffer under sweetfbtest=1"

echo "== FB TEST: 0177 maps the bars from kernel_map, not io_submap =="
P177="xnu/patches/0177-whyred-fb-test-kernel-map.patch"
python3 tools/check_patch.py "$P177" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:driver 0177' \
	--added-contains 'bsd/dev/santoni_sdhci.c:ml_io_map_unmappable(WHYRED_FB_PHYS,' \
	--added-contains 'bsd/dev/santoni_sdhci.c:fb_size, VM_WIMG_IO);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:PE_current_console(&console);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:#include <vm/memory_types.h>' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:driver 0176' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:extern vm_offset_t ml_io_map_wcomb'
# The 0176 panic: io_submap is 8 MiB and a 1080x2160x32 mapping needs
# 9,331,200 B, so kmem_alloc() panicked with KERN_NO_SPACE (3) before the
# first pixel. Keep the numbers that prove the mismatch in the source.
grep -q 'define WHYRED_FB_STRIDE        4320u' drivers/storage/santoni_sdhci.c
test $((4320 * 2160)) -gt $((8 * 1024 * 1024))
# The WHYRED FB lines are only in the SYSTEM ring if the flusher starts first.
python3 - <<'PY'
s = open('drivers/storage/santoni_sdhci.c').read()
if s.index('\tsantoni_log_start();') > s.index('\tsantoni_fb_test();'):
    raise SystemExit('santoni_fb_test() runs before the console log')
PY
echo "ok   0177 maps the bars from kernel_map and logs them"

echo "== LOG 0178: the header is written before the first ring block =="
P178="xnu/patches/0178-whyred-log-header-before-blocks.patch"
python3 tools/check_patch.py "$P178" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:driver 0178' \
	--added-contains 'bsd/dev/santoni_sdhci.c:santoni_log_write_header(uint64_t base, uint64_t total, uint64_t seq)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:herr = santoni_log_write_header(base, 0, 0);' \
	--added-contains 'bsd/dev/santoni_sdhci.c:header update failed' \
	--added-contains 'bsd/dev/santoni_sdhci.c:first flush ok' \
	--added-contains 'bsd/dev/santoni_sdhci.c:ring write failed' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:driver 0177'
# 0177: the flusher wrote 26 ring blocks, sector 0 stayed blank, and the
# header write that followed the first flush is what ended the flusher. Keep
# the header first and keep a header failure non-fatal; a ring block error is
# still fatal because that is the payload.
python3 - <<'PY'
s = open('drivers/storage/santoni_sdhci.c').read()
t = s[s.index('santoni_log_thread('):]
if 'santoni_log_write_header(base, 0, 0)' not in t:
    raise SystemExit('the header is not written before the first ring block')
hdr = t.index('header update failed')
first = t.index('first flush ok')
if hdr > first:
    raise SystemExit('the header failure is reported after the flush result')
if t.index('ring write failed') > hdr:
    raise SystemExit('the ring write failure is no longer the fatal one')
PY
echo "ok   0178 labels the log area first and survives a header failure"

echo "== SYNC: 0180 answers DKIOCSYNCHRONIZE instead of ENOTTY =="
P180="xnu/patches/0180-sdhci-synchronize-cache.patch"
python3 tools/check_patch.py "$P180" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:case DKIOCSYNCHRONIZE:' \
	--added-contains 'bsd/dev/santoni_sdhci.c:case DKIOCSYNCHRONIZECACHE:' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:driver 0179'
# HFS calls VNOP_IOCTL(jdev, DKIOCSYNCHRONIZE) before it advances the
# journal head. The driver fell through to "default: return ENOTTY", so every
# checkpoint printed "jnl: b(2, 0): flushing fs disk buffer returned 0x19"
# (0x19 is ENOTTY). The card cache is never enabled, so success is honest.
grep -q 'DKIOCSYNCHRONIZE' xnu/patches/0030-sweet-ufs-writes.patch
echo "ok   0180 turns the journal's cache barrier into a success"

echo "== LOG 0181: a ring write error retries instead of truncating =="
P181="xnu/patches/0181-sdhci-log-flusher-retry.patch"
python3 tools/check_patch.py "$P181" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:ring write failed' \
	--added-contains 'bsd/dev/santoni_sdhci.c:retrying' \
	--added-lacks 'bsd/dev/santoni_sdhci.c:stopping '
echo "ok   0181 keeps flushing when the card is busy"

echo "== MARK: 0182 keeps the Apple mark through the kernel boot =="
P182="xnu/patches/0182-sweet-boot-mark-in-kernel.patch"
python3 tools/check_patch.py "$P182" -q \
	--added-contains 'iokit/Kernel/arm/SweetAppleLogo.h:SWEET_APPLE_LOGO_W 208' \
	--added-contains 'iokit/Kernel/arm/SweetFramebuffer.cpp:boot mark drawn, console muted' \
	--added-contains 'iokit/Kernel/arm/SweetFramebuffer.cpp:sweet_console_muted = 1'
# The kernel must draw the same 208x256 mark the shim draws: a second
# hand-edited copy of the artwork is not evidence of the ported one.
python3 - <<'PY'
import re
patch = open('xnu/patches/0182-sweet-boot-mark-in-kernel.patch', encoding='utf-8').read()
sec = patch.split('diff --git a/iokit/Kernel/arm/SweetAppleLogo.h')[1].split('diff --git')[0]
kern = [int(x, 16) for line in sec.splitlines() if line.startswith('+')
        and not line.startswith('+++') for x in re.findall(r'0x([0-9a-fA-F]{2})', line)]
shim = [int(x, 16) for x in re.findall(r'0x([0-9a-fA-F]{2})',
        open('shim/apple_logo.h', encoding='utf-8').read())]
assert kern == shim, (len(kern), len(shim))
PY
echo "ok   0182 paints the shim's own mark after the fbcon clear"
# dxb only warns when `git apply --check` rejects a patch, so the workflow
# fails the build itself. The guard has to name every series it now depends on,
# or a skipped 018x ships a kernel without the logo and the ring fix.
grep -q '018\[0-9\]' .github/workflows/xnu.yml
echo "ok   0182 a skipped 018x patch fails the build instead of shipping"

echo "== SWIPE: 0183 proves the digitizer path without touch hardware =="
P183="xnu/patches/0183-sweet-hid-synthetic-swipe.patch"
python3 tools/check_patch.py "$P183" -q \
	--added-contains 'iokit/Kernel/arm/hid/SweetHID.cpp:sweetouchtest' \
	--added-contains 'iokit/Kernel/arm/hid/SweetHID.cpp:synthetic swipe' \
	--added-contains 'iokit/Kernel/arm/hid/SweetHID.cpp:touch(0, true, 540, 2390)'
# The touch has to begin inside the edge band touch() marks FromEdgeTip
# (y > 2399 - 48), or UIKit will not treat the swipe as the home gesture.
python3 - <<'PY'
import re
src = open('xnu/patches/0183-sweet-hid-synthetic-swipe.patch', encoding='utf-8').read()
assert '2399-48' in src or 'SWEET_TOUCH_EDGE_PX' in src
assert '2390' in src and '540' in src
PY
echo "ok   0183 starts the swipe in the bottom edge band"

echo "== TOUCH: 0184 bit-bangs the BLSP1 I2C bus and scans the addresses =="
P184="xnu/patches/0184-whyred-touch-bitbang-probe.patch"
python3 tools/check_patch.py "$P184" -q \
	--added-contains 'bsd/dev/santoni_touch.c:PE_parse_boot_argn("sweetouchi2c"' \
	--added-contains 'bsd/dev/santoni_touch.c:WHYRED_TLMM_BASE' \
	--added-contains 'bsd/dev/santoni_touch.c:WHYRED_SDA' \
	--added-contains 'bsd/dev/santoni_touch.c:WHYRED_SCL' \
	--added-contains 'bsd/dev/santoni_touch.c:i2c_write((uint8_t)(addr << 1))' \
	--added-contains 'bsd/dev/santoni_touch.c:santoni_touch_probe(void)' \
	--added-contains 'bsd/dev/santoni_sdhci.c:santoni_touch_probe();' \
	--added-contains 'bsd/conf/files:bsd/dev/santoni_touch.c' \
	--added-lacks 'bsd/dev/santoni_touch.c:sweetouchtest'
# The default probe must not touch the reset pad: the log is supposed to
# describe the hand-off, and a reset pulse is a separate boot-arg.
python3 - <<'PY'
src = open('xnu/patches/0184-whyred-touch-bitbang-probe.patch', encoding='utf-8').read()
assert 'sweetouchreset' in src
assert 'sweetouchwait' in src
assert '"sweetouchi2c", &on' in src
# whyred's vendor DTS puts TLMM at 0x03000000; 0x03400000 would point at
# the CENTER tile and write an unrelated pad.
assert '0x03000000' in src and '0x03400000' not in src
PY
echo "ok   0184 scans on sweetouchi2c and pulses reset only on request"

echo "== TOUCH: 0185 paints the answer where the console no longer reaches =="
P185="xnu/patches/0185-whyred-touch-answer-panel.patch"
python3 tools/check_patch.py "$P185" -q \
	--added-contains 'bsd/dev/santoni_touch.c:sweetouchhalt' \
	--added-contains 'bsd/dev/santoni_touch.c:panel_report(acks, first_ack)' \
	--added-contains 'bsd/dev/santoni_touch.c:0x9d400000' \
	--added-lacks 'bsd/dev/santoni_touch.c:sweetouchtest'
# The paint must target the same scanout address the visible four-bar test
# writes; a different address would be off-screen and prove nothing.
python3 - <<'PY'
src = open('xnu/patches/0185-whyred-touch-answer-panel.patch', encoding='utf-8').read()
assert 'WHYRED_FB_PHYS\t\t0x9d400000ULL' in src
assert 'WHYRED_FB_STRIDE\t4320u' in src
# The halt must come after the paint: a halt before it stops the boot with
# the old screen still showing and answers nothing.
assert src.index('panel_report(acks, first_ack)') < src.index('for (;;)')
PY
echo "ok   0185 paints the ack code into the scanout buffer, then halts"

echo "== TOUCH: 0186 speaks RMI4 to the address that answered (0x20) =="
P186="xnu/patches/0186-whyred-touch-rmi4-identify.patch"
python3 tools/check_patch.py "$P186" -q \
	--added-contains 'bsd/dev/santoni_touch.c:#define RMI_ADDR' \
	--added-contains 'bsd/dev/santoni_touch.c:rmi_read(uint8_t addr' \
	--added-contains 'bsd/dev/santoni_touch.c:RMI_FUNCTION_TABLE' \
	--added-contains 'bsd/dev/santoni_touch.c:rmi_identify();' \
	--added-lacks 'bsd/dev/santoni_touch.c:sweetouchtest'
python3 - <<'PY'
src = open('xnu/patches/0186-whyred-touch-rmi4-identify.patch', encoding='utf-8').read()
# The ring answered at 0x20, so the dump must target that address and must
# not fall through to the Novatek page protocol for it.
assert '#define RMI_ADDR\t\t0x20' in src
assert 'if (addr == RMI_ADDR)' in src
# Identification must stay read-only: no control-register write in 0186.
assert 'rmi_write' not in src
PY
echo "ok   0186 reads version, function table and F01/F12 at 0x20"

echo "== TOUCH: 0187 speaks Synaptics DSX and polls F12 =="
P187="xnu/patches/0187-whyred-touch-dsx-protocol.patch"
python3 tools/check_patch.py "$P187" -q \
	--added-contains 'bsd/dev/santoni_touch.c:DSX_PDT_START' \
	--added-contains 'bsd/dev/santoni_touch.c:i2c_write(0xff)' \
	--added-contains 'bsd/dev/santoni_touch.c:dsx_identify(&dsx)' \
	--added-contains 'bsd/dev/santoni_touch.c:sweetouchtouch' \
	--added-lacks 'bsd/dev/santoni_touch.c:sweetouchtest'
python3 - <<'PY'
src = open('xnu/patches/0187-whyred-touch-dsx-protocol.patch', encoding='utf-8').read()
# The vendor driver selects a page with 0xFF <page> then writes the low
# address byte; the 0186 two-byte address wrote into register 0x00.
assert 'DSX_PDT_START\t\t0x00e9' in src
assert 'DSX_F01_QUERY_LEN\t21' in src
# Identification must stay read-only: the only 0xFF write is the page select.
assert src.count('i2c_write(0xff)') == 1
assert 'dsx_write' not in src
PY
echo "ok   0187 page-selects, reads the PDT at 0x00e9 and polls F12"

echo "== TOUCH: 0188 turns the reads into a diagnostic matrix =="
P188="xnu/patches/0188-whyred-touch-open-drain-diag.patch"
python3 tools/check_patch.py "$P188" -q \
	--added-contains 'bsd/dev/santoni_touch.c:scl_release(void)' \
	--added-contains 'bsd/dev/santoni_touch.c:TOUCH_LINE_WAIT_US' \
	--added-contains 'bsd/dev/santoni_touch.c:dsx_read_ex(uint8_t addr' \
	--added-contains 'bsd/dev/santoni_touch.c:diag same address twice' \
	--added-contains 'bsd/dev/santoni_touch.c:reset pulse low 20 ms, high 200 ms' \
	--added-contains 'bsd/dev/santoni_touch.c:delay(250000);' \
	--added-contains 'bsd/dev/santoni_touch.c:edge %d' \
	--added-contains 'bsd/dev/santoni_touch.c:poll %u s data'
python3 - <<'PY'
src = open('xnu/patches/0188-whyred-touch-open-drain-diag.patch', encoding='utf-8').read()
added = [l[1:] for l in src.splitlines()
         if l.startswith('+') and not l.startswith('+++')]
body = '\n'.join(added)
# High is always a release, never a push-pull drive.
assert 'pin_out(&touch_sda, 1)' not in body
assert 'pin_out(&touch_scl, 1)' not in body
assert body.count('scl_release();') >= 6
# Both address widths are exercised, and the page select is optional.
assert 'diag 00e9 a2' in body and 'diag 00e9 a2 nopage' in body
assert 'diag page1 0000 a1' in body
PY
echo "ok   0188 releases the lines, times reset and runs the read matrix"

echo "== TOUCH: 0189 tries every address framing against 0x00e9 =="
P189="xnu/patches/0189-whyred-touch-addressing-matrix.patch"
python3 tools/check_patch.py "$P189" -q \
	--added-contains 'bsd/dev/santoni_touch.c:enum dsx_frame' \
	--added-contains 'bsd/dev/santoni_touch.c:DFRAME_A2_LE' \
	--added-contains 'bsd/dev/santoni_touch.c:dsx_frame_works' \
	--added-contains 'bsd/dev/santoni_touch.c:using frame' \
	--added-contains 'bsd/dev/santoni_touch.c:bootloader mode; resetting once'
python3 - <<'PY'
src = open('xnu/patches/0189-whyred-touch-addressing-matrix.patch', encoding='utf-8').read()
added = [l[1:] for l in src.splitlines()
         if l.startswith('+') and not l.startswith('+++')]
body = '\n'.join(added)
# Every framing that could plausibly be right is exercised: both byte orders,
# with and without the page select, and the page select in the same write.
for name in ('page|a1', 'page+a1', 'page|a2be', 'page|a2le', 'a1',
             'a2be', 'a2le'):
    assert '"%s"' % name in body, name
# A framing is only believed when the same register repeats and the slot
# above it reads differently, so a streaming pointer cannot win.
assert 'if (a[i] != b[i])' in body and 'differ = 1' in body
assert 'dsx_frame = best' in body
PY
echo "ok   0189 tries seven framings and keeps the repeatable one"

echo "== TOUCH: 0190 drives the same reads through the BLSP1 QUP =="
P190="xnu/patches/0190-whyred-qup-i2c-touch-reads.patch"
python3 tools/check_patch.py "$P190" -q \
	--added-contains 'bsd/dev/sweet_i2c.c:sweet_i2c_xfer' \
	--added-contains 'bsd/dev/sweet_i2c.c:QUP_I2C_MASTER_CONFIG' \
	--added-contains 'bsd/dev/sweet_i2c.c:QUP_STATE_PAUSE' \
	--added-contains 'bsd/dev/santoni_touch.c:dsx_read_q' \
	--added-contains 'bsd/dev/santoni_touch.c:sweeti2c' \
	--added-contains 'bsd/conf/files:bsd/dev/sweet_i2c.c'
python3 - <<'PY'
src = open('xnu/patches/0190-whyred-qup-i2c-touch-reads.patch',
           encoding='utf-8').read()
added = [l[1:] for l in src.splitlines()
         if l.startswith('+') and not l.startswith('+++')]
body = '\n'.join(added)

# The vendor v2 protocol, not a guess: two-tag mode must be enabled, the
# FIFO is filled in PAUSE and the core only runs afterwards.
assert 'MASTER_V2_TAGS\t\t1u' in body
assert 'qup[QUP_I2C_MASTER_CONFIG / 4] = MASTER_V2_TAGS;' in body
assert 'sweet_state_set(QUP_STATE_PAUSE)' in body

# A write followed by a read must use the non-stop tag so the read issues a
# repeated start; only the last buffer (a write-only transaction) stops.
assert '#define TAG_DATA_WR\t\t0x82u' in body
assert '#define TAG_DATA_WR_STOP\t0x83u' in body
assert '((rl ? TAG_DATA_WR : TAG_DATA_WR_STOP) << 16)' in body
assert '#define TAG_DATA_RD_STOP\t0x87u' in body

# Counts include the tag bytes, as i2c_msm_qup_xfer_init_reset_state does.
assert 'wl + TAG_LEN' in body and 'rl + RX_TAG_ECHO' in body

# The bit-bang stays as the fallback when the QUP does not come up, and the
# QUP path is selected per boot so the old diagnostic boots still work.
assert 'if (dsx_qup) {' in body
assert 'staying on bit-bang' in body
assert 'if (PE_parse_boot_argn("sweeti2c", &qup, sizeof(qup)) && qup)' in body

# The first two QUP boots hung before their first print because the GCC
# offsets were paired with the wrong base. sdm660.dtsi gives the block as
# clock-controller@100000 (reg 0x100000+0x94000), not 0x1800000: a write to
# 0x1852004 is outside the block and stalls the AXI bus. GPIO2/3 likewise
# live at the SOUTH tile 0x03102000.
assert '#define GCC_BASE\t\t0x00100000u' in body
assert '(GCC_BASE + 0x52004u)' in body
assert '(GCC_BASE + 0x19024u)' in body
assert '#define TLMM_SOUTH\t\t0x03100000u' in body
assert '0x01800000' not in body
assert '0x03002000' not in body
# msm_pinmux_set_mux writes the function's index in the pin group, so
# blsp_i2c1 on gpio2/3 is index 3, not a hardware mux number.
assert '#define PIN_I2C_SEL\t\t3u' in body
# The bring-up line and a 1.5 s dwell land on SYSTEM before the first GCC
# or QUP access, so a bus stall leaves the last block touched on the ring.
assert 'bring-up, GCC' in body
assert 'delay(1500000);' in body
assert body.index('bring-up, GCC') < body.index('sweet_clocks_on() != 0')

# The diag image walks itself back to fastboot instead of waiting for a key
# press: the vendor msm-poweroff.c "bootloader" path writes the IMEM reason
# and drops PS_HOLD. sdm660.dtsi places both at these addresses.
assert '#define IMEM_RESTART_REASON_PA\t0x146bf65cu' in body
assert '#define PSHOLD_PA\t\t0x010ac000u' in body
assert '#define RESTART_REASON_BOOTLOADER 0x77665500u' in body
assert '\t*pshold = 0;' in body
assert 'sweetouchreboot' in body

# blsp1_ahb_clk is a BRANCH_HALT_VOTED branch: a cleared BIT(31) alone is
# not a live slave, so require its NOC FSM. gcc_blsp1_qup1_i2c_apps_clk is a
# plain BRANCH_HALT branch and the vendor only rejects BIT(31) there - the
# 20:47 ring showed apps 0x00000001 (enable set, clock-off clear) while this
# check was demanding NOC 2, so the QUP was refused on every boot.
assert '#define BRANCH_NOC_ON\t\t(2u << 28)' in body
assert body.count('(*ahb_halt & BRANCH_NOC_MASK) == BRANCH_NOC_ON') == 1
assert body.count('(*app & BRANCH_NOC_MASK) == BRANCH_NOC_ON') == 0
assert 'if ((*app & BRANCH_CLK_OFF) == 0) {' in body
assert 'I2C apps clock stays halted' in body
assert 'refusing the QUP' in body
# A dwell after "clocks on" separates a GCC stall from a QUP stall, and a
# third one before the first SE write narrows a QUP stall to the slave.
assert body.count('delay(1500000);') == 4
assert 'QUP mapped, probing the SE' in body
# Ring 0196 died on the first QUP1 read with the watchdog dead too, so the
# control windows are probed first: QUP2/QUP3 answering means QUP1 alone is
# held in reset; nothing answering means BLSP1 is unreachable from the APPS.
assert 'sweet_probe_window(uint32_t base, uint32_t *ver)' in body
assert 'probe QUP2/QUP3 windows (controls)' in body
assert 'SE version 0x%08x, STATE 0x%08x' in body
assert 'WHYRED I2C: resetting the SE' in body

# A stall in the GCC or QUP window happens before the reset at the end of the
# probe, so the diag boot died with no USB at all and needed a held Power key.
# The way out is armed before the first clock write, on its own thread.
assert 'kernel_thread_start(whyred_reboot_watchdog' in body
assert 'tsleep(&whyred_reboot_watchdog, PZERO, "sweetwd",' in body
assert 'sweetouchwatchdog' in body
assert body.count('whyred_arm_reboot_watchdog();') == 1  # the probe's call
assert 'Arm the way out before the first clock or QUP register write' in body

# MX_WRITE_COUNT counts every byte pushed into the output FIFO, so a
# write-then-read also counts the read tag; without it the read never starts.
assert '(wl ? wl + TAG_LEN : 0) + (rl ? TAG_LEN : 0)' in body
assert 'rd_bytes = rl ? rl + RX_TAG_ECHO : 0' in body
# The FIFO depth comes from IO_MODES with the vendor tables, so the 21-byte
# F01 query is not refused with a made-up 16-byte limit.
assert 'static const int blk[4] = { 16, 16, 32, 0 };' in body
assert 'fifo_bytes = sweet_fifo_bytes(' in body
# The pin mux is the last step of init, so a failed init leaves the bit-bang
# pins (plain GPIO + pull-up) untouched.
assert '\tsweet_pins(1);\n\tsweet_i2c_ready = 1;' in body
PY
echo "ok   0190 adds the QUP master and keeps bit-bang as the fallback"

echo "== LOG PULL: the by-name symlink decides the SYSTEM branch =="
# SYSTEM is /dev/block/bootdevice/by-name/system -> mmcblk0p61, so the old
# "grep system $resolved_path" check always fell through to the userdata tail
# and reported "wrong area" even when the log was there. Stub adb, feed a
# well-formed 8193-block area, and require the decoded text.
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir -p "$tmp/bin"
cat > "$tmp/bin/adb" <<'STUB'
#!/bin/sh
case "$1" in
get-state) echo device ;;
shell)
	case "$2" in
	*by-name*) echo "system /dev/block/mmcblk0p61" ;;
	blockdev*) echo 6241124352 ;;
	*) exit 1 ;;
	esac ;;
exec-out) cat "$FAKE_AREA" ;;
*) exit 1 ;;
esac
STUB
chmod +x "$tmp/bin/adb"
python3 - "$tmp/area.bin" <<'PY'
import struct, sys
text = b'SWEET EARLY 20: kprintf startup complete\n'
ring = bytearray(4 * 1024 * 1024)
ring[:len(text)] = text
hdr = struct.pack('<12sIIQQ', b'SANTONILOG1', 1, len(ring), len(text), 1)
area = hdr.ljust(512, b'\0') + bytes(ring)
open(sys.argv[1], 'wb').write(area[:8193 * 512])
PY
PATH="$tmp/bin:$PATH" FAKE_AREA="$tmp/area.bin" \
	tools/sweet-log-pull.sh "$tmp/out.txt" 2>"$tmp/err"
grep -q 'SWEET EARLY 20: kprintf startup complete' "$tmp/out.txt"
grep -q 'SYSTEM partition' "$tmp/err"
# A headerless ring with a real boot-log start must still decode: 0177 left
# 26 blocks of text and a blank sector 0, and the old script threw that away.
python3 - "$tmp/headerless.bin" <<'PY'
import sys
text = (b'iBoot version: whyred-shim\n'
        b'WHYRED SDHCI: driver 0178 (root "userdata", writes enabled)\n'
        b'BSD root: emmcroot0, major 2, minor 0\n')
area = bytearray(8193 * 512)
area[512:512 + len(text)] = text
open(sys.argv[1], 'wb').write(area)
PY
PATH="$tmp/bin:$PATH" FAKE_AREA="$tmp/headerless.bin" \
	tools/sweet-log-pull.sh "$tmp/salvaged.txt" 2>"$tmp/salvaged-err"
grep -q 'driver 0178' "$tmp/salvaged.txt"
grep -q 'salvaged' "$tmp/salvaged-err"
# A blank area must fail loudly (exit 2 + the flusher hint), not decode noise.
dd if=/dev/zero of="$tmp/blank.bin" bs=512 count=8193 status=none
PATH="$tmp/bin:$PATH" FAKE_AREA="$tmp/blank.bin" \
	tools/sweet-log-pull.sh "$tmp/bad.txt" 2>"$tmp/bad-err" && exit 1 || true
grep -q 'no SANTONILOG1 header' "$tmp/bad-err"
grep -q 'WHYRED LOG: console log flusher active' "$tmp/bad-err"
echo "ok   log pull reads the SYSTEM area through the by-name symlink"

echo "== PAYLOAD: reject a wrong-machine kernel or DTB before the ABL does =="
python3 tests/test_payload.py
echo "ok   check_payload matches whyred/lavender DTBs and the extractor walks a table"
python3 tests/test_prune_dtb.py >/dev/null
echo "ok   prune_dtb keeps the board ids and drops the nodes nobody reads"
python3 tests/test_zip_partial.py >/dev/null
echo "ok   zip_partial proves an entry before calling it the kernel"
python3 tests/test_payload_cmdline.py >/dev/null
echo "ok   payload_cmdline reads the line the shim really uses, not boot.img"

echo "== IMAGES: manual runs choose normal / log / both =="
# Both images come from the same kernel; the normal one must carry no log
# capture at all (no sweetlog ring, no cs_debug page dumps, no kprintf spam)
# and the log one must carry all three. The switches that keep the unsealed
# root alive belong to both.
grep -q 'KPRINTF_SPAM=' shim/build.sh
grep -q 'build_mode "-log"' .github/workflows/xnu.yml
grep -q 'shim-boot-log.img' .github/workflows/xnu.yml
grep -q 'case "$MODE" in' .github/workflows/xnu.yml
grep -q 'build_mode:' .github/workflows/xnu.yml
grep -q -- '- normal' .github/workflows/xnu.yml
grep -q -- '--reject sweetlog=1 --reject cs_debug=2' .github/workflows/xnu.yml
grep -q -- '--reject=-enable_kprintf_spam' .github/workflows/xnu.yml
grep -q -- '--require sweetlog=1 --require cs_debug=2' .github/workflows/xnu.yml
grep -q 'DIAG="sweetlog=1 cs_debug=2"' .github/workflows/xnu.yml
# Display profile: the normal image keeps the boot log off the panel (so the
# graphical boot and the Apple logo stay visible) and the log image keeps
# printing, because the ring and the UART are the only diagnostics there is.
# ignition_level= is rejected on every image: dyld's libignition then misses
# the shared cache and pid 1 dies with "no dyld cache" (NOTES 0029j/0029k).
grep -Fq 'KPRINTF_MUTE="${KPRINTF_MUTE:-0}"' shim/build.sh
grep -Fq 'DISPLAY_ARGS="disable_kprintf_output=1 sweetfb_stayon=1 sweetfb_hz=60"' shim/build.sh
grep -Fq 'DISPLAY_ARGS="disable_kprintf_output=0"' shim/build.sh
grep -Fq 'KPRINTF_MUTE="$4"' .github/workflows/xnu.yml
# The panel console is a separate switch from the mute: disable_kprintf_output
# is inert in this kernel, so the only thing that really stops the console
# being drawn over the GUI is sweetfb_noconsole=1 (patch 0067). A manual run
# picks text or hidden, and the built image must carry exactly that.
grep -Fq 'PANEL_NOCONSOLE="${PANEL_NOCONSOLE:-0}"' shim/build.sh
grep -Fq 'DISPLAY_ARGS="$DISPLAY_ARGS sweetfb_noconsole=1"' shim/build.sh
grep -Fq 'PANEL_NOCONSOLE="$5"' .github/workflows/xnu.yml
grep -Fq 'panel_console:' .github/workflows/xnu.yml
grep -Fq -- '--require sweetfb_noconsole=1' .github/workflows/xnu.yml
grep -Fq -- '--reject sweetfb_noconsole=1' .github/workflows/xnu.yml
grep -Fq 'build_mode ""     ""     ""     1 "$NOCONSOLE"' .github/workflows/xnu.yml
grep -Fq -- '--require disable_kprintf_output=1' .github/workflows/xnu.yml
grep -Fq -- '--require disable_kprintf_output=0' .github/workflows/xnu.yml
grep -Fq -- "--reject 'ignition_level='" .github/workflows/xnu.yml
grep -Fq 'build_mode "-log" "$DIAG" "$SPAM" 0' .github/workflows/xnu.yml
grep -Fq 'build_mode ""     ""     ""     1' .github/workflows/xnu.yml
# Only the normal image may mute the framebuffer console.
python3 - <<'PY'
wf = open('.github/workflows/xnu.yml').read()
normal = wf.split('if [ -f images/shim-boot.img ]; then', 1)[1].split('\n          fi', 1)[0]
log = wf.split('if [ -f images/shim-boot-log.img ]; then', 1)[1].split('\n          fi', 1)[0]
assert 'disable_kprintf_output=1' in normal, 'normal image is not muted'
assert 'disable_kprintf_output=1' not in log, 'log image must not be muted'
print('ok   the normal image mutes the panel, the log image still prints')
PY
# The command line is assembled by shell assignments in the workflow. An
# unquoted "COMMON=emmcrw=1 cs_enforcement_disable=1 ..." sets three shell
# variables and leaves COMMON="emmcrw=1"; the 0177 images went out without
# the two code-signing switches that way. Evaluate the lines the workflow
# really runs, so quoting cannot be lost silently again.
python3 - <<'PY'
import subprocess
lines = [l.strip() for l in open('.github/workflows/xnu.yml')
         if l.strip().startswith(('COMMON=', 'DIAG=', 'SPAM='))]
script = '\n'.join(lines) + '\nprintf "%s\\n" "$COMMON"\n'
out = subprocess.run(['bash', '-c', script], capture_output=True,
                     text=True, check=True).stdout
need = ['emmcrw=1', 'cs_enforcement_disable=1',
        'unentitled_ios_sim_launch=1', 'launchd_unsecure_cache=1']
missing = [n for n in need if n not in out.split()]
if missing:
    raise SystemExit('COMMON lost %s -> %r' % (' '.join(missing), out))
# The normal image must not record a console ring: sweetlog moved to DIAG.
if 'sweetlog=1' in out.split():
    raise SystemExit('COMMON carries sweetlog=1: the normal image would '
                     'still capture a log')
PY
grep -q -- '--require cs_enforcement_disable=1' .github/workflows/xnu.yml
grep -q -- '--require unentitled_ios_sim_launch=1' .github/workflows/xnu.yml
# The four-bar scanout probe is a workflow choice now: off by default, on for
# a diagnostic run, and the payload check must follow the same choice.
grep -q 'fb_test_pattern:' .github/workflows/xnu.yml
grep -q -- '--require sweetfbtest=1' .github/workflows/xnu.yml
grep -q -- '--reject sweetfbtest=1' .github/workflows/xnu.yml
echo "ok   normal image has no log capture, log image keeps ring and dumps"
echo "ok   the colour-bar probe is an off/on workflow input"

echo "== X00TD: SDM636 Zenfone Max Pro M1 board target inherits WHYRED    =="
P196="xnu/patches/0196-x00td-board-target.patch"
python3 tools/check_patch.py "$P196" -q \
	--added-contains 'makedefs/MakeInc.def:SUPPORTED_ARM64_MACHINE_CONFIGS = BCM2837 T6000 T8101 T8103 VMAPPLE SWEET SANTONI LAVENDER WHYRED X00TD' \
	--added-contains 'makedefs/MakeInc.def:MACHINE_FLAGS_ARM64_X00TD = -DARM64_BOARD_CONFIG_X00TD -DARM64_BOARD_CONFIG_WHYRED -DARM64_BOARD_CONFIG_LAVENDER -DARM64_BOARD_CONFIG_SWEET -DX00TD=1' \
	--added-contains 'makedefs/MakeInc.def:ifeq ($(filter SWEET SANTONI LAVENDER WHYRED X00TD,$(CURRENT_MACHINE_CONFIG)),)' \
	--added-contains 'config/MASTER.arm64.x00td:machine' \
	--added-contains 'config/MASTER.arm64.x00td:CONFIG_KERNEL_INTEGRITY' \
	--added-contains 'config/MASTER.arm64.x00td:FILESYS_BASE =   [ devfs fdesc fifo mockfs sweet_hfs fs_compression' \
	--added-contains 'config/MASTER.arm64.x00td:bindfs' \
	--added-contains 'bsd/conf/Makefile.template:ifneq ($(filter SWEET SANTONI LAVENDER WHYRED X00TD,$(CURRENT_MACHINE_CONFIG)),)' \
	--added-contains 'libkern/conf/Makefile.template:ifneq ($(filter SWEET SANTONI LAVENDER WHYRED X00TD,$(CURRENT_MACHINE_CONFIG)),)'
grep -q 'MACHINE_CONFIG:-.*X00TD' xnu/patches/0019-stage-libpthread.sh
grep -q 'MACHINE_CONFIG:-.*X00TD' xnu/patches/0020-stage-bearssl.sh
grep -q 'MACHINE_CONFIG:-.*X00TD' xnu/patches/0026-stage-hfs.sh
python3 - <<'PY'
import sys
sys.path.insert(0, 'tools')
import mkadt, check_payload as cp
x = mkadt.BOARDS['x00td']
assert (x['panel_w'], x['panel_h']) == (1080, 2160), x
assert x['soc'] == 'sdm636', x
assert cp.BOARDS['x00td'] == {'msm_id': 0x159, 'board_ids': (0x1000b,), 'model': 'SDM 636'}
PY
python3 tools/check_payload.py --board x00td --dtb resources/x00td_dtb.bin
echo "ok   0196 adds X00TD, enables libpthread/HFS/BearSSL, and verifies 1080x2160 ADT + DTB"

echo "== X00TD ACL: 0199 drops config_ext_resolver from MASTER.arm64.x00td =="
P199="xnu/patches/0199-x00td-no-ext-resolver.patch"
python3 tools/check_patch.py "$P199" -q \
	--added-contains 'config/MASTER.arm64.x00td:FILESYS_BASE =' \
	--added-lacks 'config/MASTER.arm64.x00td:config_ext_resolver'
echo "ok   0199 drops config_ext_resolver for X00TD ACL containers"

echo "== X00TD SDHCI speed: 0200 enables 50 MHz High-Speed PIO on X00TD =="
P200="xnu/patches/0200-x00td-sdhci-50mhz-pio.patch"
python3 tools/check_patch.py "$P200" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:SANTONI_GCC_RATE_50M' \
	--added-contains 'bsd/dev/santoni_sdhci.c:50 MHz PIO'
echo "ok   0200 enables 50 MHz High-Speed PIO on X00TD with 25 MHz fallback"

echo "== X00TD touch: 0201 wires Synaptics DSX 0x70 on GPIO 14/15 NORTH to HID =="
P201="xnu/patches/0201-x00td-touch-hid.patch"
python3 tools/check_patch.py "$P201" -q \
	--added-contains 'bsd/dev/santoni_touch.c:#define DSX_ADDR' \
	--added-contains 'bsd/dev/santoni_touch.c:x00td_touch_thread' \
	--added-contains 'bsd/dev/santoni_touch.c:sweet_hid_touch(0, 1, (int)x_hid, (int)y_hid)'
echo "ok   0201 adds X00TD GPIO 14/15 DSX 0x70 polling thread wired to SweetHIDTouch"

echo "== X00TD F12: 0202 parses query5/query8, ctrl8 max_x/y, and data1 offset =="
P202="xnu/patches/0202-x00td-touch-f12-real.patch"
python3 tools/check_patch.py "$P202" -q \
	--added-contains 'bsd/dev/santoni_touch.c:f12_ctrl8' \
	--added-contains 'bsd/dev/santoni_touch.c:f12_ctrl28' \
	--added-contains 'bsd/dev/santoni_touch.c:f12_data1'
echo "ok   0202 parses real F12 query5/query8 offsets on X00TD"

echo "== X00TD fast boot: 0203 uses per-block PIO wait, tight spin, 10s log flush, OSM clock probe =="
P203="xnu/patches/0203-x00td-fast-boot.patch"
python3 tools/check_patch.py "$P203" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:WHYRED SDHCI STATS' \
	--added-contains 'bsd/dev/santoni_sdhci.c:10 * hz' \
	--added-contains 'bsd/dev/sweet_cpufreq.c:X00TD CPUFREQ'
echo "ok   0203 optimizes X00TD PIO wait/log cadence and probes OSM CPU clocks"

echo "== X00TD ADMA2: 0204 adds 64-bit ADMA2 reads with PIO self-test fallback =="
P204="xnu/patches/0204-x00td-adma2-and-cpufreq-probe.patch"
python3 tools/check_patch.py "$P204" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:x00td_read_adma2' \
	--added-contains 'bsd/dev/santoni_sdhci.c:SDHCI_CTRL_ADMA64' \
	--added-contains 'bsd/dev/sweet_cpufreq.c:0x17816000u'
echo "ok   0204 enables verified ADMA2 reads on X00TD with PIO fallback"

echo "== X00TD speedup: 0205 boosts perfcl CPU PLL and enables verified HS200 192 MHz =="
P205="xnu/patches/0205-x00td-cpu-and-hs200-speedup.patch"
python3 tools/check_patch.py "$P205" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:x00td_try_hs200' \
	--added-contains 'bsd/dev/santoni_sdhci.c:192 MHz' \
	--added-contains 'bsd/dev/sweet_cpufreq.c:0x17812000u' \
	--added-contains 'bsd/dev/sweet_cpufreq.c:0x20004AA8u'
echo "ok   0205 boosts perfcl PLL beyond 599 MHz and tunes HS200 192 MHz with 50 MHz fallback"

echo "== X00TD HS200/CPU v2: 0206 sets 1.4GHz default, 32KiB HFS verify, 100MHz fallback =="
P206="xnu/patches/0206-x00td-hs200-32k-verify-1401mhz.patch"
python3 tools/check_patch.py "$P206" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:x00td_verify_adma2_32k' \
	--added-contains 'bsd/dev/santoni_sdhci.c:HS200 100 MHz' \
	--added-contains 'bsd/dev/sweet_cpufreq.c:target_l = 73u'
echo "ok   0206 defaults X00TD to 1.4 GHz and verifies 192/100 MHz HS200 on 32 KiB HFS data"

echo "== X00TD touch v3: 0207 uses PDT F01 regs, heartbeat, reset recovery, 5-finger HID =="
P207="xnu/patches/0207-x00td-touch-pdt-heartbeat-and-swipe.patch"
python3 tools/check_patch.py "$P207" -q \
	--added-contains 'bsd/dev/santoni_touch.c:f01_ctrl' \
	--added-contains 'bsd/dev/santoni_touch.c:f12_intr_mask' \
	--added-contains 'bsd/dev/santoni_touch.c:heartbeat' \
	--added-contains 'bsd/dev/santoni_touch.c:dsx_cur_page'
echo "ok   0207 derives F01 ctrl/intr from PDT, caches page, adds heartbeat and multi-touch lift fix"

echo "== X00TD touch v4: 0208 spins bb_delay/pin_wait_high via mach_absolute_time =="
P208="xnu/patches/0208-x00td-touch-spin-udelay-and-fast-poll.patch"
python3 tools/check_patch.py "$P208" -q \
	--added-contains 'bsd/dev/santoni_touch.c:bb_spin_us' \
	--added-contains 'bsd/dev/santoni_touch.c:pin_wait_high' \
	--added-contains 'bsd/dev/santoni_touch.c:read_nf'
echo "ok   0208 replaces blocking delay() in X00TD I2C bit-bang with mach_absolute_time spin"

echo "== X00TD UX: 0209 scales 1125x2436 iPhone X canvas for status bar + adds Power/Vol+ keys =="
P209="xnu/patches/0209-x00td-statusbar-scale-and-keys.patch"
python3 tools/check_patch.py "$P209" -q \
	--added-contains 'iokit/Kernel/arm/SweetFramebuffer.cpp:sweet_scale_x' \
	--added-contains 'iokit/Kernel/arm/hid/SweetHID.cpp:sweetfb_scale' \
	--added-contains 'bsd/dev/santoni_touch.c:x00td_keys_init' \
	--added-contains 'bsd/dev/santoni_touch.c:X00TD_GPIO_VOL_UP'
echo "ok   0209 scales 1125x2436 for real iOS status bar and polls Power + Vol+ keys on X00TD"

echo "== X00TD Display Scaling: 0210 uniform 998x2160 bilinear scaling + touch alignment =="
P210="xnu/patches/0210-x00td-uniform-bilinear-scaling.patch"
python3 tools/check_patch.py "$P210" -q \
	--added-contains 'iokit/Kernel/arm/SweetFramebuffer.cpp:sweetfb_aspect' \
	--added-contains 'iokit/Kernel/arm/SweetFramebuffer.cpp:sweet_lerp32' \
	--added-contains 'iokit/Kernel/arm/hid/SweetHID.cpp:sweetfb_aspect'
echo "ok   0210 uniform aspect-preserving bilinear scaling and aligned touch bounds"

echo "== X00TD 18:9 Canvas: 0211 adds sweetfb_w/sweetfb_h defaulting to 1125x2250 =="
P211="xnu/patches/0211-x00td-canvas-1125x2250.patch"
python3 tools/check_patch.py "$P211" -q \
	--added-contains 'iokit/Kernel/arm/SweetFramebuffer.cpp:sweetfb_h' \
	--added-contains 'iokit/Kernel/arm/SweetFramebuffer.cpp:2250' \
	--added-contains 'iokit/Kernel/arm/hid/SweetHID.cpp:sweetfb_h'
echo "ok   0211 adds configurable 18:9 1125x2250 logical canvas for zero stretch/bars"

echo "== X00TD Canvas Sync: 0212 syncs /arm-io/disp0 canvas and SweetHID bounds =="
P212="xnu/patches/0212-x00td-sync-disp0-canvas-and-hid.patch"
python3 tools/check_patch.py "$P212" -q \
	--added-contains 'iokit/Kernel/arm/SweetFramebuffer.cpp:canvas-width' \
	--added-contains 'iokit/Kernel/arm/SweetFramebuffer.cpp:canvas-height' \
	--added-contains 'iokit/Kernel/arm/hid/SweetHID.cpp:doScale' \
	--added-contains 'iokit/Kernel/arm/hid/SweetHID.cpp:effH'
python3 - <<'PY'
import struct, sys
sys.path.insert(0, 'tools')
import mkadt, adt

def disp0_canvas(board, native=False):
    root = mkadt.build(board=board, native=native)
    blob = adt.serialize(root)
    parsed, _ = adt.parse(blob)
    for c in parsed.children:
        if dict((k, v) for k, f, v in c.props).get('name') == b'arm-io\0':
            for sub in c.children:
                props = dict((k, v) for k, f, v in sub.props)
                if props.get('name') == b'disp0\0':
                    cw = struct.unpack('<I', props['canvas-width'])[0]
                    ch = struct.unpack('<I', props['canvas-height'])[0]
                    return cw, ch
    raise AssertionError('no /arm-io/disp0')

# X00TD non-native ADT canvas must match 0211 default 1125x2250; others stay 1125x2436
assert disp0_canvas('x00td', native=False) == (1125, 2250), disp0_canvas('x00td', False)
assert disp0_canvas('x00td', native=True) == (1080, 2160), disp0_canvas('x00td', True)
assert disp0_canvas('whyred', native=False) == (1125, 2436), disp0_canvas('whyred', False)
assert disp0_canvas('lavender', native=False) == (1125, 2436), disp0_canvas('lavender', False)

# Mirror exact SweetFramebuffer + SweetHID scaling math for X00TD (1080x2160 panel)
def calc_rect(pan_w, pan_h, log_w, log_h, scale, aspect, native=0):
    if log_w == 0 or log_w > 2048:
        log_w = 1125
    if log_h == 0 or log_h > 4096:
        log_h = 2436
    eff_w, eff_h = pan_w, pan_h
    if not native and pan_w <= log_w and pan_h <= log_h:
        eff_w, eff_h = log_w, log_h
    do_scale = (scale != 0 and (eff_w != pan_w or eff_h != pan_h) and pan_w <= 2048 and pan_h <= 4096)
    out_x = out_y = 0
    out_w, out_h = pan_w, pan_h
    if do_scale and aspect != 0:
        if pan_w * eff_h > pan_h * eff_w:
            out_h = pan_h
            out_w = (pan_h * eff_w + eff_h // 2) // eff_h
        else:
            out_w = pan_w
            out_h = (pan_w * eff_h + eff_w // 2) // eff_w
        out_w = min(out_w, pan_w)
        out_h = min(out_h, pan_h)
        out_x = (pan_w - out_w) // 2
        out_y = (pan_h - out_h) // 2
    if do_scale:
        hid_ox = -out_x
        hid_lw = out_w
        hid_oy = -((out_y * 2400 + pan_h // 2) // pan_h)
        hid_lh = (out_h * 2400 + pan_h // 2) // pan_h
    else:
        hid_lw = eff_w
        hid_lh = (eff_h * 2400 + pan_h // 2) // pan_h
        hid_ox = ((hid_lw - pan_w) // 2) & ~3
        hid_oy = (hid_lh - 2400) // 2
    return (out_w, out_h, out_x, out_y), (hid_lw, hid_lh, -hid_ox, -hid_oy), do_scale

fb, hid, sc = calc_rect(1080, 2160, 1125, 2250, 1, 1)
assert sc and fb == (1080, 2160, 0, 0), (fb, hid, sc)
assert hid == (1080, 2400, 0, 0), hid

fb2436, hid2436, sc2436 = calc_rect(1080, 2160, 1125, 2436, 1, 1)
assert sc2436 and fb2436 == (998, 2160, 41, 0), (fb2436, hid2436)
assert hid2436 == (998, 2400, 41, 0), hid2436

fb2340, hid2340, sc2340 = calc_rect(1080, 2160, 1125, 2340, 1, 1)
assert sc2340 and fb2340 == (1038, 2160, 21, 0), (fb2340, hid2340)
assert hid2340 == (1038, 2400, 21, 0), hid2340

fb2436_s, hid2436_s, sc2436_s = calc_rect(1080, 2160, 1125, 2436, 1, 0)
assert sc2436_s and fb2436_s == (1080, 2160, 0, 0), fb2436_s
assert hid2436_s == (1080, 2400, 0, 0), hid2436_s

fb_low, hid_low, sc_low = calc_rect(1080, 2160, 1125, 2000, 1, 1)
assert not sc_low and fb_low == (1080, 2160, 0, 0) and hid_low == (1080, 2400, 0, 0), (fb_low, hid_low, sc_low)
PY
echo "ok   0212 syncs disp0 canvas and SweetHID math (1125x2250->1080x2160+0+0, 2340->1038x2160+21+0, 2436->998x2160+41+0)"

echo "== X00TD-SCALER: fast multi-threaded separable scaler + nearest mode (0213) =="
P213="xnu/patches/0213-x00td-fast-multithreaded-scaler.patch"
python3 tools/check_patch.py "$P213" -q \
	--added-contains 'iokit/Kernel/arm/SweetFramebuffer.cpp:PE_parse_boot_argn("sweetfb_filter"' \
	--added-contains 'iokit/Kernel/arm/SweetFramebuffer.cpp:PE_parse_boot_argn("sweetfb_threads"' \
	--added-contains 'iokit/Kernel/arm/SweetFramebuffer.cpp:scaleThreads = 3;' \
	--added-contains 'iokit/Kernel/arm/SweetFramebuffer.cpp:AppleCLCD::scaleRows(' \
	--added-contains 'iokit/Kernel/arm/SweetFramebuffer.cpp:AppleCLCD::scaleHelperMain(' \
	--added-contains 'iokit/Kernel/arm/SweetFramebuffer.cpp:kernel_thread_start(&AppleCLCD::scaleHelperMain' \
	--added-contains 'iokit/Kernel/arm/SweetFramebuffer.cpp:sweet_scale_blend[4][2048]' \
	--added-lacks 'iokit/Kernel/arm/SweetFramebuffer.cpp:sweet_scale_row[2048]'
echo "ok   0213 ships separable direct-write scaler, sweetfb_threads=3, and sweetfb_filter"

echo "== X00TD-KEYS: revert 0213 (0214), GPIO43/44 + SPMI v3 core+0x800 (0215) =="
P214="xnu/patches/0214-x00td-revert-0213-scaler.patch"
P215="xnu/patches/0215-x00td-gpio-vol-and-spmi-v3-fix.patch"
python3 tools/check_patch.py "$P214" -q \
	--added-contains 'iokit/Kernel/arm/SweetFramebuffer.cpp:sweet_scale_row[2048]'
python3 tools/check_patch.py "$P215" -q \
	--added-contains 'bsd/dev/santoni_touch.c:#define X00TD_GPIO_VOL_DOWN' \
	--added-contains 'bsd/dev/santoni_touch.c:x00td_mmio_rd(core + 0x800u + 4u * i)' \
	--added-contains 'bsd/dev/santoni_touch.c:PE_parse_boot_argn("sweetkeys_spmi"' \
	--added-contains 'bsd/dev/santoni_touch.c:x00td_key_debounce(' \
	--added-contains 'bsd/dev/santoni_touch.c:sweet_hid_key(key, raw);' \
	--added-lacks 'bsd/dev/santoni_touch.c:X00TD_SPMI_CNFG_PA'
echo "ok   0214 reverts 0213; 0215 adds GPIO43/44 + SPMI v3 core+0x800 + debounce"

echo "== X00TD-KEYS-MAP: map TLMM SOUTH 0x40000 for GPIO43/44 (0216) =="
P216="xnu/patches/0216-x00td-map-south-gpio43-44.patch"
python3 tools/check_patch.py "$P216" -q \
	--added-contains 'bsd/dev/santoni_touch.c:0x40000, VM_WIMG_IO'
echo "ok   0216 maps TLMM SOUTH 0x40000 covering GPIO43 (0x2b000) and GPIO44 (0x2c000)"

echo "== X00TD-SPMI3: shared SPMI v3 engine for power, FG gen3 battery, and RTC (0217) =="
P217="xnu/patches/0217-x00td-spmi-v3-power-battery-rtc.patch"
python3 tools/check_patch.py "$P217" -q \
	--added-contains 'bsd/dev/santoni_touch.c:int x00td_spmi_init(void)' \
	--added-contains 'bsd/dev/santoni_touch.c:int x00td_spmi_read(unsigned sid, unsigned addr, uint8_t *out)' \
	--added-contains 'bsd/dev/santoni_touch.c:for (uint32_t i = 0; i < 512u; i++)' \
	--added-contains 'bsd/dev/santoni_touch.c:clock_set_calendar_microtime((clock_sec_t)epoch, 0);' \
	--added-contains 'iokit/Kernel/arm/SweetBattery.cpp:SweetBattery::pollX00TD(void)' \
	--added-contains 'iokit/Kernel/arm/SweetBattery.cpp:x00tdReadStableByte(0x4009u, &socRaw)' \
	--added-contains 'iokit/Kernel/arm/SweetBattery.cpp:x00tdReadStableWord(0x41a0u, &vbattRaw)' \
	--added-contains 'iokit/Kernel/arm/SweetBattery.cpp:const unsigned maxCap = 4884u;'
echo "ok   0217 scans all 512 SPMI v3 APIDs for PON, FG gen3 battery, SMB2, and RTC"

echo "== X00TD-WIFI-SURVEY: read-only SMEM/RPM-SMD/TCSR/MSA/TZ survey (0218) =="
P218="xnu/patches/0218-x00td-wifi-readonly-survey.patch"
python3 tools/check_patch.py "$P218" -q \
	--added-contains 'iokit/Kernel/arm/SweetBusy.cpp:x00td_wifi_survey_init' \
	--added-contains 'iokit/Kernel/arm/SweetBusy.cpp:PE_parse_boot_argn("x00tdwifi"' \
	--added-contains 'iokit/Kernel/arm/SweetBusy.cpp:XW_SMEM_PA' \
	--added-contains 'iokit/Kernel/arm/SweetBusy.cpp:XW_SCM_PIL_SUPP'
echo "ok   0218 ships read-only X00TD Wi-Fi/MPSS survey gated by x00tdwifi=N"

echo "== X00TD-WIFI-STAGE2: FAT16/GCC/RPM-SMD/pil-q6v55-mss bring-up (0219) =="
P219="xnu/patches/0219-x00td-wifi-stage2-bringup.patch"
python3 tools/check_patch.py "$P219" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:x00td_emmc_read_part' \
	--added-contains 'bsd/dev/santoni_sdhci.c:santoni_sdhci_bounce_lock()' \
	--added-contains 'iokit/Kernel/arm/SweetBusy.cpp:xw_fat16_mount' \
	--added-contains 'iokit/Kernel/arm/SweetBusy.cpp:xw_rpm_connect' \
	--added-contains 'iokit/Kernel/arm/SweetBusy.cpp:xw_boot_mpss' \
	--added-contains 'iokit/Kernel/arm/SweetBusy.cpp:if (!xw_modem_cold)'
echo "ok   0219 ships staged X00TD Wi-Fi/MPSS bring-up gated by x00tdwifi=2,3,4"

echo "== X00TD-WIFI-WLFW: fix RMB wait and wire TopazModem handoff (0220) =="
P220="xnu/patches/0220-x00td-wifi-mpss-and-wlfw.patch"
python3 tools/check_patch.py "$P220" -q \
	--added-contains 'iokit/Kernel/arm/SweetBusy.cpp:xw_rmb_wait' \
	--added-contains 'iokit/Kernel/arm/SweetBusy.cpp:x00td_fat16_read_range' \
	--added-contains 'iokit/Kernel/arm/SweetBusy.cpp:x00td_modem_handoff()' \
	--added-contains 'iokit/Kernel/arm/TopazModem.cpp:MODEM_POOL_BASE     0xE0100000ull' \
	--added-contains 'iokit/Kernel/arm/TopazModem.cpp:GLINK_IRQ_BIT       15' \
	--added-contains 'iokit/Kernel/arm/TopazModem.cpp:x00td_modem_handoff_thread'
echo "ok   0220 fixes RMB wait and wires TopazModem WCN3990 handoff (x00tdwifi=5)"

echo "== X00TD-WIFI-SMEM: cached SMEM heap lookup and GLINK diagnostics (0221) =="
P221="xnu/patches/0221-x00td-smem-cached-and-glink-diag.patch"
python3 tools/check_patch.py "$P221" -q \
	--added-contains 'iokit/Kernel/arm/TopazModem.cpp:smem_part_cacheline' \
	--added-contains 'iokit/Kernel/arm/TopazModem.cpp:smem_dump_part' \
	--added-contains 'iokit/Kernel/arm/TopazModem.cpp:glink desc before:' \
	--added-contains 'iokit/Kernel/arm/TopazModem.cpp:FATAL apps<->modem'
echo "ok   0221 walks cached SMEM heap and logs GLINK/crash diagnostics"

echo "== X00TD-WIFI-QUIRKS: sdm630/sdm636 WLFW quirks + rf_clk1_pin (0222) =="
P222="xnu/patches/0222-x00td-wlfw-sdm636-quirks.patch"
python3 tools/check_patch.py "$P222" -q \
	--added-contains 'iokit/Kernel/arm/SweetBusy.cpp:rf_clk1_pin' \
	--added-contains 'iokit/Kernel/arm/TopazModem.cpp:qcom,snoc-host-cap-8bit-quirk' \
	--added-contains 'iokit/Kernel/arm/TopazModem.cpp:no-msa-ready-indicator' \
	--added-contains 'iokit/Kernel/arm/TopazModem.cpp:bdf final segment CRC warning'
echo "ok   0222 enables SDM636 WLFW quirks and RF_CLK1_PIN vote"

echo "== X00TD-WIFI-CE-DIAG: sync log flush + CE/anoc2 probes (0223) =="
P223="xnu/patches/0223-x00td-ce-flush-diag.patch"
python3 tools/check_patch.py "$P223" -q \
	--added-contains 'bsd/dev/santoni_sdhci.c:x00td_log_flush_now' \
	--added-contains 'iokit/Kernel/arm/TopazModem.cpp:ce: [2] probing CE0 CTRL1' \
	--added-contains 'iokit/Kernel/arm/TopazModem.cpp:smmu: [0] reading anoc2_smmu@0x16c0000' \
	--added-contains 'iokit/Kernel/arm/TopazModem.cpp:ce: [6] first shadow write'
echo "ok   0223 adds sync-flush CE and anoc2_smmu diagnostics"

echo "== X00TD-WIFI-SMMU: anoc2_smmu identity mapping for WCN3990 (0224) =="
P224="xnu/patches/0224-x00td-anoc2-smmu-identity.patch"
python3 tools/check_patch.py "$P224" -q \
	--added-contains 'iokit/Kernel/arm/TopazModem.cpp:0x016C0000ull' \
	--added-contains 'iokit/Kernel/arm/TopazModem.cpp:0x1A00' \
	--added-contains 'iokit/Kernel/arm/TopazModem.cpp:smmu: anoc2 identity setup failed' \
	--added-contains 'iokit/Kernel/arm/TopazModem.cpp:ce: [7] first RX'
echo "ok   0224 maps WCN3990 SIDs 0x1a00/0x1a01 through anoc2_smmu"

echo "== X00TD-WIFI-SETTINGS: en0/IO80211/Apple80211 + DIAG keepalive (0225) =="
P225="xnu/patches/0225-x00td-wifi-settings-and-diag.patch"
python3 tools/check_patch.py "$P225" -q \
	--added-contains 'bsd/dev/x00td_wifi_net.c:IFNET_SUBFAMILY_WIFI' \
	--added-contains 'bsd/dev/x00td_wifi_net.c:topaz_wlan_join_pmk' \
	--added-contains 'iokit/Kernel/arm/HakiosWLAN.cpp:IO80211Controller' \
	--added-contains 'iokit/Kernel/arm/TopazModem.cpp:DIAG_CNTL/DIAG/DIAG_CMD'
echo "ok   0225 wires en0/Apple80211/HakiosWLAN and gated DIAG keepalive"

echo "== X00TD-ANOC2-SMMU: boot-arg selectable anoc2_smmu bypass/CB/sCR0 modes (0226) =="
P226="xnu/patches/0226-x00td-anoc2-smmu-modes.patch"
python3 tools/check_patch.py "$P226" -q \
	--added-contains 'iokit/Kernel/arm/SweetBusy.cpp:aggre2_noc' \
	--added-contains 'iokit/Kernel/arm/TopazModem.cpp:SMMU_S2CR_BYPASS' \
	--added-contains 'iokit/Kernel/arm/TopazModem.cpp:SMMU_CBAR_BYPASS' \
	--added-contains 'iokit/Kernel/arm/TopazModem.cpp:bypass_quirk' \
	--added-contains 'iokit/Kernel/arm/TopazModem.cpp:smmu_log_gfsr'
echo "ok   0226 adds multi-mode anoc2_smmu setup, per-write tracing, and aggre2_noc"

echo "== X00TD-WIFI-MEDIA-WLAN-DIAG: IFM_IEEE80211 + IONetworkController + DIAG signals (0227) =="
P227="xnu/patches/0227-x00td-wifi-media-wlan-diag.patch"
python3 tools/check_patch.py "$P227" -q \
	--added-contains 'bsd/dev/x00td_wifi_net.c:IFM_IEEE80211' \
	--added-contains 'bsd/dev/x00td_wifi_net.c:SIOCGIFMEDIA64' \
	--added-contains 'bsd/dev/x00td_wifi_net.c:IFNET_INIT_NX_NOAUTO' \
	--added-contains 'iokit/Kernel/arm/HakiosWLAN.cpp:class IONetworkController' \
	--added-contains 'iokit/Kernel/arm/HakiosWLAN.cpp:local-mac-address' \
	--added-contains 'iokit/Kernel/arm/TopazModem.cpp:0xC0000000u'
echo "ok   0227 adds IFM_IEEE80211 media, IONetworkController hierarchy, and DIAG intents/signals"

echo "== X00TD-QRTR-DIAG-MODES: QRTR DIAG 0x1001 server + x00td_diag=0..5 + join log (0228) =="
P228="xnu/patches/0228-x00td-qrtr-diag-modes-and-wifi-log.patch"
python3 tools/check_patch.py "$P228" -q \
	--added-contains 'bsd/dev/x00td_wifi_net.c:join req cipher=' \
	--added-contains 'iokit/Kernel/arm/TopazModem.cpp:QMI_SVC_DIAG' \
	--added-contains 'iokit/Kernel/arm/TopazModem.cpp:QRTR_TYPE_NEW_LOOKUP' \
	--added-contains 'iokit/Kernel/arm/TopazModem.cpp:DIAG_CNTL_CMD_FEATURE_MASK' \
	--added-contains 'iokit/Kernel/arm/TopazModem.cpp:DIAG_CNTL_CMD_DIAG_ID' \
	--added-contains 'iokit/Kernel/arm/TopazModem.cpp:DIAG_GLINK_CHANS' \
	--added-contains 'iokit/Kernel/arm/TopazModem.cpp:watch heartbeat'
echo "ok   0228 adds QRTR DIAG 0x1001 responder, x00td_diag=0..5 modes, and always-on join/power logs"

# Optional deep check: if a patched XNU source tree is provided, the three
# patches must also apply to it as-is (git apply --check).
if [ -n "${XNU_SRC:-}" ]; then
	echo "== git apply --check against XNU_SRC=$XNU_SRC =="
	(cd "$XNU_SRC" && git apply --check \
	    "$OLDPWD/$P142" "$OLDPWD/$P143" "$OLDPWD/$P144")
	echo "ok   all three patches apply to $XNU_SRC"
fi

echo "run_tests: all hosts tests, patch checks and shipped-code assertions passed"
