/*
 * WHYRED touch bring-up, step 1: does the panel's touch controller answer on
 * the BLSP1 QUP1 bus at all?
 *
 * whyred has no I2C controller driver in this kernel, so this file does not
 * touch the QUP engine. It re-muxes the two bus lines as plain TLMM GPIOs
 * (SDA GPIO 2, SCL GPIO 3, both blsp_i2c1 in the whyred DTS) and bit-bangs
 * I2C at roughly 100 kHz. That is enough to answer one question per boot: is
 * the controller powered, out of reset and acknowledging its address? The
 * Novatek chip ID is read in the same run. A QUP driver and the HID report
 * path come only after an address answers.
 *
 * Register layout follows the vendor pinctrl-sdm660 tables: one 0x1000
 * window per pin, CTRL at +0x0 (mux bits 2..5, pull bits 0..1, drive bits
 * 6..8, output enable bit 9) and IO at +0x4 (bit 0 pad level, bit 1 driven
 * value). GPIO 2/3 live in the SOUTH tile (TLMM + 0x100000); the reset/IRQ
 * pair lives in NORTH (TLMM + 0x900000), both relative to the vendor
 * pinctrl@03000000 window. The internal pull-up is used
 * because whyred has no external pull resistors on this bus.
 *
 * Boot-args:
 *   sweetouchi2c=1    enable the probe
 *   sweeti2c=1        after the bit-bang scan, bring up the BLSP1 QUP1
 *                     hardware master (bsd/dev/sweet_i2c.c) and read the
 *                     DSX through it instead of bit-banging
 *   sweetouchreset=1  drive reset (GPIO 66) low for 10 ms and high for
 *                     60 ms before the scan; use it only in the boot that
 *                     asks whether the bootloader hand-off left the
 *                     controller held in reset
 *   sweetouchwait=N   hold the panel with the result for N seconds after
 *                     the scan (default 15, 0 continues at once, max 60)
 * The 0184 ring showed exactly one acknowledging address, 0x20. That is a
 * Synaptics part, not the Novatek 0x62/0x01 pair, so 0186 adds a real RMI4
 * read (two-byte register address, no page prefix), dumps the version
 * register, the function descriptor table and the F01/F12 query blocks.
 *
 *   sweetouchtouch=N  poll F12 touch data for N seconds: the top band of
 *                     the panel is blue while waiting and turns green on the
 *                     first change, and every change is written to the ring
 *   sweetouchhalt=1   diagnostic: paint the answer on the panel and stop
 *                     the boot there, repeating the result line forever.
 *                     The console stops reaching the panel somewhere around
 *                     the framebuffer hand-off, so the answer is written
 *                     straight into the scanout buffer instead of relying
 *                     on printf being visible.
 *
 * The probe is read-mostly on purpose: with no reset pulse it does not touch
 * GPIO 66/67 at all, so the log still describes the state ABL handed over.
 */
#if defined(ARM64_BOARD_CONFIG_WHYRED)

#include <sys/param.h>
#include <sys/systm.h>
#include <sys/errno.h>
#include <kern/clock.h>
#include <sys/kernel.h>
#include <kern/thread.h>
#include <kern/sched_prim.h>
#include <machine/machine_routines.h>
#include <pexpert/pexpert.h>
#include <vm/memory_types.h>
#include <vm/pmap.h>

/* osfmk/arm/machine_routines.h, not exported to the BSD layer */
extern vm_offset_t ml_io_map_unmappable(vm_offset_t phys_addr, vm_size_t size,
    uint32_t flags);

/*
 * bsd/dev/sweet_i2c.c: the BLSP1 QUP1 hardware master. The bit-bang below
 * cannot make the DSX take a register address, so when sweeti2c=1 the probe
 * hands the same transactions to the QUP after the address scan.
 */
extern int sweet_i2c_init(void);
extern int sweet_i2c_xfer(uint8_t addr, const uint8_t *w, int wl, uint8_t *r,
    int rl);
extern void sweet_hid_touch(int finger, int down, int x, int y);
extern void sweet_hid_key(int key, int down);

#define WHYRED_TLMM_BASE	0x03000000ULL	/* vendor DTS: pinctrl@03000000 */
#define WHYRED_TLMM_SOUTH	0x00100000u	/* GPIO 0..9 (GPIO 10..15 are NORTH) */
#define WHYRED_TLMM_NORTH	0x00900000u	/* GPIO 66..67 */

#define TLMM_REG_SIZE		0x1000u
#define TLMM_CTRL		0x000u
#define TLMM_IO			0x004u
#define TLMM_OE			(1u << 9)

#if defined(ARM64_BOARD_CONFIG_X00TD)
/* X00TD (SDM636): Synaptics DSX at 0x70 on i2c@c178000 (GPIO 14/15, NORTH). */
#define WHYRED_SDA		14
#define WHYRED_SCL		15
#define WHYRED_RST		66
#define WHYRED_IRQ		67
#define X00TD_GPIO_VOL_DOWN	43
#define X00TD_GPIO_VOL_UP	44
#define X00TD_SPMI_CORE_PA	0x0800f000ULL
#define X00TD_SPMI_OBS_PA	0x09400000ULL
#define X00TD_SPMI_PON_PPID	0x008u
#define X00TD_SPMI_SMB_CHGR	0x010u
#define X00TD_SPMI_SMB_USB	0x013u
#define X00TD_SPMI_FG_SOC	0x040u
#define X00TD_SPMI_FG_INFO	0x041u
#define X00TD_SPMI_RTC_RW	0x060u
#define X00TD_SPMI_PON_RT	0x0810u
#define X00TD_SPMI_RTC_READ	0x6048u
/* Exact offset captured 2026-12-28 in TWRP: date -u 1798458454 - rtc0 1797092 */
#define X00TD_RTC_DEFAULT_OFF	1796661362u
#else
#define WHYRED_SDA		2
#define WHYRED_SCL		3
#define WHYRED_RST		66
#define WHYRED_IRQ		67
#endif

#if defined(ARM64_BOARD_CONFIG_X00TD)
#define TOUCH_I2C_DELAY_US	3	/* ~166 kHz true busy-spin bit-bang for X00TD */
#else
#define TOUCH_I2C_DELAY_US	10	/* half a bit, ~50 kHz: the internal
					 * pull-up makes the edges slow */
#endif

static inline uint32_t
tlmm_rd(vm_offset_t addr)
{
	uint32_t v = *(volatile uint32_t *)addr;

	__asm__ volatile("dmb oshld" ::: "memory");
	return v;
}

static inline void
tlmm_wr(vm_offset_t addr, uint32_t v)
{
	__asm__ volatile("dmb oshst" ::: "memory");
	*(volatile uint32_t *)addr = v;
	__asm__ volatile("dsb osh" ::: "memory");
}

struct touch_pin {
	vm_offset_t cfg;
	vm_offset_t io;
	uint32_t idle;		/* CTRL with mux=gpio, pull-up, OE=0 */
};

static struct touch_pin touch_sda, touch_scl;
static int touch_probe_done;

/*
 * Re-mux one pad as a plain GPIO with the internal pull-up on. Returns the
 * CTRL value so output/input transitions do not have to re-read it.
 */
static uint32_t
pin_gpio(vm_offset_t ctl)
{
	uint32_t v = tlmm_rd(ctl);

	v &= ~(0xfu << 2);	/* mux 0: plain GPIO, not blsp_i2c1 */
	v &= ~(3u << 0);
	v |= (3u << 0);		/* pull-up */
	v &= ~(7u << 6);
	v |= (3u << 6);		/* drive strength 3 */
	v &= ~TLMM_OE;		/* start as input */
	tlmm_wr(ctl, v);
	return v;
}

static void
pin_setup(struct touch_pin *p, vm_offset_t tile, unsigned pin)
{
	p->cfg = tile + TLMM_REG_SIZE * pin;
	p->io = p->cfg + (TLMM_IO - TLMM_CTRL);
	p->idle = pin_gpio(p->cfg);
}

static void
pin_out(struct touch_pin *p, int value)
{
	uint32_t io = tlmm_rd(p->io);

	/* Value first, then output enable: no glitch on the bus. */
	io = (io & ~(1u << 1)) | (value ? (1u << 1) : 0u);
	tlmm_wr(p->io, io);
	tlmm_wr(p->cfg, p->idle | TLMM_OE);
}

static void
pin_in(struct touch_pin *p)
{
	tlmm_wr(p->cfg, p->idle);
}

static int
pin_read(struct touch_pin *p)
{
	return (tlmm_rd(p->io) & 1u) != 0;
}

/*
 * Open-drain bit-bang. Only ever drive a line low; release it (input with
 * the internal pull-up) for a high. A push-pull high would fight a slave
 * that holds SCL low to stretch the clock - and a Synaptics controller does
 * stretch while it fetches a register - so every high is a release followed
 * by a wait for the line to actually rise. A timeout keeps a stuck bus from
 * hanging the boot.
 */
#define TOUCH_LINE_WAIT_US	2000

#if defined(ARM64_BOARD_CONFIG_X00TD)
/*
 * On X00TD cpu_idle_latency is 0, so XNU's delay() calls thread_block() when
 * interrupts are enabled (~milliseconds per call instead of microseconds).
 * Spin against mach_absolute_time() directly for sub-millisecond I2C timing.
 */
static void
bb_spin_us(unsigned us)
{
	uint64_t span, end;

	nanoseconds_to_absolutetime((uint64_t)us * 1000ULL, &span);
	end = mach_absolute_time() + span;
	while (mach_absolute_time() < end) {
		__asm__ volatile("yield" ::: "memory");
	}
}

static void
bb_delay(void)
{
	bb_spin_us(TOUCH_I2C_DELAY_US);
}
#else
static void
bb_delay(void)
{
	delay(TOUCH_I2C_DELAY_US);
}
#endif

static void
sda_low(void)
{
	pin_out(&touch_sda, 0);
}

static void
scl_low(void)
{
	pin_out(&touch_scl, 0);
}

#if defined(ARM64_BOARD_CONFIG_X00TD)
static int
pin_wait_high(struct touch_pin *p)
{
	uint64_t span, end;

	pin_in(p);
	if (pin_read(p)) {
		return 1;
	}
	nanoseconds_to_absolutetime((uint64_t)TOUCH_LINE_WAIT_US * 1000ULL,
	    &span);
	end = mach_absolute_time() + span;
	while (mach_absolute_time() < end) {
		if (pin_read(p)) {
			return 1;
		}
		__asm__ volatile("yield" ::: "memory");
	}
	return pin_read(p);
}

static int
sda_release(void)
{
	return pin_wait_high(&touch_sda);
}

static int
scl_release(void)
{
	return pin_wait_high(&touch_scl);
}
#else
static int
sda_release(void)
{
	int i;

	pin_in(&touch_sda);
	for (i = 0; i < TOUCH_LINE_WAIT_US; i++) {
		if (pin_read(&touch_sda)) {
			return 1;
		}
		delay(1);
	}
	return 0;
}

static int
scl_release(void)
{
	int i;

	pin_in(&touch_scl);
	for (i = 0; i < TOUCH_LINE_WAIT_US; i++) {
		if (pin_read(&touch_scl)) {
			return 1;
		}
		delay(1);
	}
	return 0;
}
#endif

static void
i2c_start(void)
{
	sda_release();
	bb_delay();
	scl_release();
	bb_delay();
	sda_low();
	bb_delay();
	scl_low();
	bb_delay();
}

static void
i2c_stop(void)
{
	sda_low();
	bb_delay();
	scl_release();
	bb_delay();
	sda_release();
	bb_delay();
}

/* Returns 1 when the slave acknowledged the byte. */
static int
i2c_write(uint8_t byte)
{
	int bit, ack;

	for (bit = 7; bit >= 0; bit--) {
		if ((byte >> bit) & 1) {
			sda_release();
		} else {
			sda_low();
		}
		bb_delay();
		scl_release();
		bb_delay();
		scl_low();
		bb_delay();
	}
	sda_release();
	bb_delay();
	scl_release();
	bb_delay();
	ack = !pin_read(&touch_sda);
	scl_low();
	bb_delay();
	return ack;
}

static uint8_t
i2c_read(int ack)
{
	uint8_t value = 0;
	int bit;

	sda_release();
	bb_delay();
	for (bit = 0; bit < 8; bit++) {
		scl_release();
		bb_delay();
		value = (uint8_t)((value << 1) | (pin_read(&touch_sda) ? 1 : 0));
		scl_low();
		bb_delay();
	}
	if (ack) {
		sda_low();
	}
	bb_delay();
	scl_release();
	bb_delay();
	scl_low();
	bb_delay();
	sda_release();
	return value;
}

/*
 * Clock a slave out of a half-finished transfer: nine pulses with SDA
 * released. Only used when the idle bus is stuck low, which is the one case
 * where a scan would otherwise report nothing at all.
 */
static int
i2c_clear_bus(void)
{
	int i, pulsed = 0;

	sda_release();
	for (i = 0; i < 9 && !pin_read(&touch_sda); i++) {
		scl_release();
		bb_delay();
		scl_low();
		bb_delay();
		pulsed++;
	}
	if (pulsed) {
		i2c_stop();
	}
	return pulsed;
}

static int
i2c_ack(uint8_t addr)
{
	int ack;

	i2c_start();
	ack = i2c_write((uint8_t)(addr << 1));
	i2c_stop();
	return ack;
}

/*
 * Novatek register read: page select through 0xFF, then the byte offset
 * inside that page, then a repeated start and the data. The controller
 * answers at 0x62 in bootloader mode and at 0x01 once its firmware runs.
 */
static int
nvt_read(uint8_t addr, uint8_t page, uint8_t reg, uint8_t *buf, int len)
{
	int i, ok = 1;

	i2c_start();
	ok &= i2c_write((uint8_t)(addr << 1));
	ok &= i2c_write(0xff);
	ok &= i2c_write(0x00);
	ok &= i2c_write(page);
	i2c_stop();
	if (!ok) {
		return EIO;
	}
	i2c_start();
	ok &= i2c_write((uint8_t)(addr << 1));
	ok &= i2c_write(reg);
	if (!ok) {
		i2c_stop();
		return EIO;
	}
	i2c_start();
	ok &= i2c_write((uint8_t)((addr << 1) | 1));
	if (!ok) {
		i2c_stop();
		return EIO;
	}
	for (i = 0; i < len; i++) {
		buf[i] = i2c_read(i + 1 < len);
	}
	i2c_stop();
	return 0;
}

/*
 * Synaptics DSX over I2C. The vendor driver
 * (drivers/input/touchscreen/synaptics_dsx/synaptics_dsx_i2c.c) selects a
 * page with a two-byte write 0xFF <page>, then writes the low address byte
 * and reads the data with a repeated start. The earlier RMI4 guess (two
 * address bytes, no 0xFF) was wrong: it wrote the second address byte into
 * register 0x00 of the chip.
 *
 * Register map used here, from synaptics_dsx_core.h: the page descriptor
 * table starts at 0x00E9 and steps down by 6 bytes per entry. Every base is
 * one byte inside the page named by the high address byte:
 *
 *   b[0] query base   b[1] command base   b[2] control base
 *   b[3] data base    b[4] interrupt count (low 3 bits) + function version
 *   b[5] function number
 *
 * The full 16-bit address is base | (page << 8). The table is not sorted, so
 * F01 is not guaranteed to be the 0x00E9 entry: on this panel 0x00E9 is F34
 * and F01 sits at 0x00E3.
 */
#if defined(ARM64_BOARD_CONFIG_X00TD)
#define DSX_ADDR		0x70
#else
#define DSX_ADDR		0x20
#endif
#define DSX_PDT_START		0x00e9
#define DSX_PDT_END		0x00d0
#define DSX_PDT_ENTRY_SIZE	0x0006
#define DSX_F01_QUERY_LEN	21
#define DSX_PRODUCT_ID_OFFSET	11
#define DSX_PRODUCT_ID_SIZE	10

/*
 * Every framing we can build for "read register <reg>" leaves the same trace
 * in the 0187/0188 logs: the bytes look like a coherent page descriptor table
 * but the requested address is ignored (0x00e9 -> 27 00 09 00 21 34, the entry
 * that lives at 0x00e9, then 0x00e9 again -> the next six bytes). The chip
 * only ever streams from wherever its pointer happens to be, so the address
 * phase never lands.
 *
 * That leaves the framing itself as the suspect, and there are two variants
 * nobody has tried: a 16-bit address sent little endian, and the page select
 * and the address in one write. This table enumerates all of them; 0189 tries
 * each against the one fact we know for certain - the page descriptor table
 * starts at 0x00e9 with the F34 entry 27 00 09 00 21 34 - and keeps the first
 * framing that returns it twice in a row.
 */
enum dsx_frame {
	DFRAME_PAGE_A1,		/* 0xFF page, stop; address byte, restart */
	DFRAME_PAGE_A1_COMB,	/* 0xFF page address, one write, restart */
	DFRAME_PAGE_A2_BE,	/* page; 16-bit address, big endian */
	DFRAME_PAGE_A2_LE,	/* page; 16-bit address, little endian */
	DFRAME_A1,		/* address byte, no page select */
	DFRAME_A2_BE,		/* 16-bit address, big endian, no page */
	DFRAME_A2_LE,		/* 16-bit address, little endian, no page */
	DFRAME_COUNT
};

static const char *dsx_frame_name[DFRAME_COUNT] = {
	"page|a1", "page+a1", "page|a2be", "page|a2le",
	"a1", "a2be", "a2le",
};

/* The vendor driver's framing until the self test says otherwise. */
static int dsx_frame = DFRAME_PAGE_A1;

/* Nonzero once the QUP1 master owns the bus; all DSX reads then use it. */
static int dsx_qup;

/*
 * The same seven framings, built as QUP transactions. Each /page/ prefix is a
 * separate write transaction with a real stop; the address phase and the read
 * are one write-without-stop followed by a read-with-stop, which is the
 * repeated start the DSX asks for and the one thing the bit-bang cannot get
 * right. A failed write returns before the read so a NACK names the phase.
 */
static int
dsx_read_q(uint8_t addr, uint16_t reg, uint8_t *buf, int len, int frame)
{
	uint8_t p[3], w[3];
	uint8_t hi = (uint8_t)((reg >> 8) & 0xff);
	uint8_t lo = (uint8_t)(reg & 0xff);
	int wl, rc;

	if (frame == DFRAME_PAGE_A1 || frame == DFRAME_PAGE_A2_BE ||
	    frame == DFRAME_PAGE_A2_LE) {
		p[0] = 0xff;
		p[1] = hi;
		rc = sweet_i2c_xfer(addr, p, 2, NULL, 0);
		if (rc != 0) {
			return rc;
		}
	}
	wl = 0;
	switch (frame) {
	case DFRAME_PAGE_A1:
	case DFRAME_A1:
		w[wl++] = lo;
		break;
	case DFRAME_PAGE_A1_COMB:
		w[wl++] = 0xff;
		w[wl++] = hi;
		w[wl++] = lo;
		break;
	case DFRAME_PAGE_A2_BE:
	case DFRAME_A2_BE:
		w[wl++] = hi;
		w[wl++] = lo;
		break;
	case DFRAME_PAGE_A2_LE:
	case DFRAME_A2_LE:
		w[wl++] = lo;
		w[wl++] = hi;
		break;
	default:
		return EINVAL;
	}
	return sweet_i2c_xfer(addr, w, wl, buf, len);
}

static int dsx_cur_page = -1;

static int
dsx_read_f(uint8_t addr, uint16_t reg, uint8_t *buf, int len, int frame)
{
	uint8_t hi = (uint8_t)((reg >> 8) & 0xff);
	uint8_t lo = (uint8_t)(reg & 0xff);
	int i, ok = 1;

	if (dsx_qup) {
		return dsx_read_q(addr, reg, buf, len, frame);
	}

	if (frame == DFRAME_PAGE_A1 || frame == DFRAME_PAGE_A2_BE ||
	    frame == DFRAME_PAGE_A2_LE) {
		if (dsx_cur_page != (int)hi) {
			/* page select: 0xFF <page>, its own transaction */
			i2c_start();
			ok &= i2c_write((uint8_t)(addr << 1));
			ok &= i2c_write(0xff);
			ok &= i2c_write(hi);
			i2c_stop();
			if (!ok) {
				dsx_cur_page = -1;
				return EIO;
			}
			dsx_cur_page = (int)hi;
		}
	}

	i2c_start();
	ok &= i2c_write((uint8_t)(addr << 1));
	switch (frame) {
	case DFRAME_PAGE_A1:
	case DFRAME_A1:
		ok &= i2c_write(lo);
		break;
	case DFRAME_PAGE_A1_COMB:
		/* the vendor write, with the address appended to it */
		ok &= i2c_write(0xff);
		ok &= i2c_write(hi);
		ok &= i2c_write(lo);
		break;
	case DFRAME_PAGE_A2_BE:
	case DFRAME_A2_BE:
		ok &= i2c_write(hi);
		ok &= i2c_write(lo);
		break;
	case DFRAME_PAGE_A2_LE:
	case DFRAME_A2_LE:
		ok &= i2c_write(lo);
		ok &= i2c_write(hi);
		break;
	default:
		ok = 0;
		break;
	}
	if (!ok) {
		i2c_stop();
		dsx_cur_page = -1;
		return EIO;
	}
	i2c_start();
	ok &= i2c_write((uint8_t)((addr << 1) | 1));
	if (!ok) {
		i2c_stop();
		dsx_cur_page = -1;
		return EIO;
	}
	for (i = 0; i < len; i++) {
		buf[i] = i2c_read(i + 1 < len);
	}
	i2c_stop();
	return 0;
}

static int
dsx_read(uint8_t addr, uint16_t reg, uint8_t *buf, int len)
{
	return dsx_read_f(addr, reg, buf, len, dsx_frame);
}

/*
 * A framing is only believed when the same register reads back the same six
 * bytes twice and the entry one slot above it reads back something else. A
 * streaming pointer fails the first test, and an off-by-one framing fails the
 * second.
 */
static int
dsx_frame_works(int frame, uint8_t *out)
{
	uint8_t a[DSX_PDT_ENTRY_SIZE], b[DSX_PDT_ENTRY_SIZE];

	dsx_cur_page = -1;
	uint8_t c[DSX_PDT_ENTRY_SIZE];
	int i, differ = 0;

	if (dsx_read_f(DSX_ADDR, DSX_PDT_START, a, sizeof(a), frame) != 0 ||
	    dsx_read_f(DSX_ADDR, DSX_PDT_START, b, sizeof(b), frame) != 0 ||
	    dsx_read_f(DSX_ADDR, DSX_PDT_START - DSX_PDT_ENTRY_SIZE, c,
	    sizeof(c), frame) != 0) {
		return 0;
	}
	for (i = 0; i < (int)sizeof(a); i++) {
		if (a[i] != b[i]) {
			return 0;
		}
		if (a[i] != c[i]) {
			differ = 1;
		}
	}
	if (!differ || (!a[0] && !a[5])) {
		return 0;
	}
	for (i = 0; i < (int)sizeof(a); i++) {
		out[i] = a[i];
	}
	return 1;
}

/* Hex plus printable text: the product and build strings are ASCII. */
static void
dsx_dump(const char *what, uint16_t reg, const uint8_t *b, int len)
{
	char text[32];
	int i;

	printf("WHYRED TOUCH: dsx %s [0x%04x]", what, reg);
	for (i = 0; i < len; i++) {
		printf(" %02x", b[i]);
	}
	printf(" |");
	for (i = 0; i < len && i < (int)sizeof(text) - 1; i++) {
		text[i] = (b[i] >= 0x20 && b[i] < 0x7f) ? (char)b[i] : '.';
	}
	text[i] = 0;
	printf("%s|\n", text);
}

struct dsx_funcs {
	uint16_t f01_query;
	uint16_t f01_ctrl;
	uint16_t f01_data;
	uint16_t f12_query;
	uint16_t f12_ctrl;
	uint16_t f12_data;
	uint16_t f12_ctrl8;
	uint16_t f12_ctrl28;
	uint16_t f12_data1;
	uint8_t f12_intr_mask;
	int found_f01;
	int found_f12;
	int entries;
	int num_fingers;
	uint16_t max_x;
	uint16_t max_y;
};

#if defined(ARM64_BOARD_CONFIG_X00TD)
static int
dsx_popcnt8(uint8_t v)
{
	int c = 0;
	while (v) {
		c += (v & 1);
		v >>= 1;
	}
	return c;
}
#endif

/*
 * Read-only identification. No control register is written, so a wrong
 * address cannot wedge the controller: the page table, the F01 query block
 * (manufacturer, product string, build id) and the F12 query block are all
 * plain reads.
 */
static int
dsx_write(uint8_t addr, uint16_t reg, uint8_t val)
{
	uint8_t page = (uint8_t)((reg >> 8) & 0xff);
	int ok = 1;

	if (dsx_cur_page != (int)page) {
		i2c_start();
		ok &= i2c_write((uint8_t)(addr << 1));
		ok &= i2c_write(0xff);
		ok &= i2c_write(page);
		i2c_stop();
		if (!ok) {
			dsx_cur_page = -1;
			return EIO;
		}
		dsx_cur_page = (int)page;
	}

	i2c_start();
	ok &= i2c_write((uint8_t)(addr << 1));
	ok &= i2c_write((uint8_t)(reg & 0xff));
	ok &= i2c_write(val);
	i2c_stop();
	if (!ok) {
		dsx_cur_page = -1;
		return EIO;
	}
	return 0;
}

static void
dsx_identify(struct dsx_funcs *f)
{
	uint8_t b[DSX_F01_QUERY_LEN];
	uint16_t addr;
	uint8_t intr_off = 0;

	f->f01_query = 0;
	f->f01_ctrl = 0;
	f->f01_data = 0;
	f->f12_query = 0;
	f->f12_ctrl = 0;
	f->f12_data = 0;
	f->f12_ctrl8 = 0;
	f->f12_ctrl28 = 0;
	f->f12_data1 = 0;
	f->f12_intr_mask = 0;
	f->found_f01 = 0;
	f->found_f12 = 0;
	f->entries = 0;
	f->num_fingers = 0;
	f->max_x = 0;
	f->max_y = 0;

	for (addr = DSX_PDT_START; addr > DSX_PDT_END;
	    addr = (uint16_t)(addr - DSX_PDT_ENTRY_SIZE)) {
		unsigned fn;
		uint8_t intr_cnt;

		if (dsx_read(DSX_ADDR, addr, b, DSX_PDT_ENTRY_SIZE) != 0) {
			printf("WHYRED TOUCH: dsx pdt read failed at 0x%04x\n",
			    addr);
			return;
		}
		if (!b[5]) {
			break;		/* fn_number 0 ends the table */
		}
		fn = b[5];
		intr_cnt = b[4] & 0x07u;
		f->entries++;
		printf("WHYRED TOUCH: dsx fn %02x query %02x cmd %02x "
		    "ctrl %02x data %02x intr %02x (off %u)\n", fn, b[0], b[1],
		    b[2], b[3], intr_cnt, intr_off);
		if (fn == 0x01 && !f->found_f01) {
			f->f01_query = b[0];
			f->f01_ctrl = b[2];
			f->f01_data = b[3];
			f->found_f01 = 1;
		} else if (fn == 0x12 && !f->found_f12) {
			f->f12_query = b[0];
			f->f12_ctrl = b[2];
			f->f12_data = b[3];
			f->f12_intr_mask = (intr_cnt && intr_off < 8u) ?
			    (uint8_t)(((1u << intr_cnt) - 1u) << intr_off) : 0u;
			f->found_f12 = 1;
		}
		intr_off = (uint8_t)(intr_off + intr_cnt);
	}

	if (!f->found_f01) {
		printf("WHYRED TOUCH: dsx no F01 in the page table\n");
		return;
	}
#if defined(ARM64_BOARD_CONFIG_X00TD)
	{
		uint16_t st_reg = f->f01_data;
		uint16_t ctrl0_reg = f->f01_ctrl;
		uint16_t ie_reg = (uint16_t)(f->f01_ctrl + 1u);
		uint8_t ie_want = f->f12_intr_mask ? f->f12_intr_mask : 0x04u;
		uint8_t ctrl = 0, ie = 0;

		if (dsx_read(DSX_ADDR, st_reg, b, 1) == 0) {
			printf("X00TD TOUCH: F01 status before [0x%04x]=0x%02x "
			    "(unconfigured=%d flashprog=%d)\n",
			    st_reg, b[0], (b[0] >> 7) & 1, (b[0] >> 6) & 1);
		}
		if (dsx_read(DSX_ADDR, ctrl0_reg, &ctrl, 1) == 0) {
			printf("X00TD TOUCH: F01 ctrl before [0x%04x]=0x%02x\n",
			    ctrl0_reg, ctrl);
			ctrl |= 0x84u;	/* configured (0x80) + nosleep (0x04) */
			if (dsx_write(DSX_ADDR, ctrl0_reg, ctrl) == 0) {
				printf("X00TD TOUCH: F01 configured (0x%04x = 0x%02x)\n",
				    ctrl0_reg, ctrl);
			} else {
				printf("X00TD TOUCH: F01 configure FAILED at 0x%04x\n",
				    ctrl0_reg);
			}
		} else {
			printf("X00TD TOUCH: F01 ctrl read FAILED at 0x%04x\n", ctrl0_reg);
		}
		if (dsx_read(DSX_ADDR, ie_reg, &ie, 1) == 0) {
			ie |= ie_want;
			if (dsx_write(DSX_ADDR, ie_reg, ie) == 0) {
				printf("X00TD TOUCH: F01 intr enable (0x%04x = 0x%02x "
				    "f12_mask=0x%02x)\n", ie_reg, ie, ie_want);
			}
		}
		if (dsx_read(DSX_ADDR, st_reg, b, 1) == 0) {
			printf("X00TD TOUCH: F01 status after [0x%04x]=0x%02x "
			    "(unconfigured=%d)\n", st_reg, b[0], (b[0] >> 7) & 1);
		}
	}
#else
	/* Read F01 device status (0x04): bit 7 = unconfigured, bit 6 = flash prog */
	if (dsx_read(DSX_ADDR, 0x0004, b, 1) == 0) {
		printf("WHYRED TOUCH: F01 status before = 0x%02x (unconfigured=%d flashprog=%d)\n",
		    b[0], (b[0] >> 7) & 1, (b[0] >> 6) & 1);
	}
	/* Read-modify-write F01 device control (0x0d): OR in configured (0x80) + no-sleep (0x04) */
	{
		uint8_t ctrl = 0;
		if (dsx_read(DSX_ADDR, 0x000d, &ctrl, 1) == 0) {
			printf("WHYRED TOUCH: F01 ctrl before = 0x%02x\n", ctrl);
			ctrl |= 0x84;
			if (dsx_write(DSX_ADDR, 0x000d, ctrl) == 0) {
				printf("WHYRED TOUCH: F01 configured (0x0d = 0x%02x)\n", ctrl);
			} else {
				printf("WHYRED TOUCH: F01 configure FAILED at 0x000d\n");
			}
		} else {
			printf("WHYRED TOUCH: F01 ctrl read FAILED at 0x000d\n");
		}
	}
	/* Enable F12 interrupt bit (0x0e): OR 0x07 (F34=bit0, F01=bit1, F12=bit2) */
	{
		uint8_t ie = 0;
		if (dsx_read(DSX_ADDR, 0x000e, &ie, 1) == 0) {
			ie |= 0x07;
			if (dsx_write(DSX_ADDR, 0x000e, ie) == 0) {
				printf("WHYRED TOUCH: F01 intr enable (0x0e = 0x%02x)\n", ie);
			}
		}
	}
	/* Read F01 device status after configure */
	if (dsx_read(DSX_ADDR, 0x0004, b, 1) == 0) {
		printf("WHYRED TOUCH: F01 status after = 0x%02x (unconfigured=%d)\n",
		    b[0], (b[0] >> 7) & 1);
	}
#endif
	if (dsx_read(DSX_ADDR, f->f01_query, b, DSX_F01_QUERY_LEN) != 0) {
		printf("WHYRED TOUCH: dsx F01 query read failed\n");
		return;
	}
	dsx_dump("f01", f->f01_query, b, DSX_F01_QUERY_LEN);
	printf("WHYRED TOUCH: dsx manufacturer %u product \"%.*s\" build "
	    "%02x%02x%02x\n", b[0], DSX_PRODUCT_ID_SIZE,
	    &b[DSX_PRODUCT_ID_OFFSET], b[18], b[19], b[20]);

#if defined(ARM64_BOARD_CONFIG_X00TD)
	if (f->found_f12) {
		uint8_t sz5 = 0, sz8 = 0, q5[9], q8[5], c8[4], f01d[2];
		int c8_off = 0, c28_off = 0, has_c8 = 0, has_c28 = 0, d1_off = 0;

		memset(q5, 0, sizeof(q5));
		memset(q8, 0, sizeof(q8));
		if (dsx_read(DSX_ADDR, (uint16_t)(f->f12_query + 4), &sz5, 1) == 0 &&
		    sz5 > 0) {
			if (sz5 > sizeof(q5))
				sz5 = sizeof(q5);
			if (dsx_read(DSX_ADDR, (uint16_t)(f->f12_query + 5), q5, sz5) == 0) {
				dsx_dump("f12_q5", (uint16_t)(f->f12_query + 5), q5, sz5);
				if (sz5 >= 2) {
					c8_off = dsx_popcnt8(q5[1]);
					has_c8 = (sz5 >= 3) && (q5[2] & 0x01);
					c28_off = c8_off;
					if (sz5 >= 3)
						c28_off += dsx_popcnt8(q5[2]);
					if (sz5 >= 4)
						c28_off += dsx_popcnt8(q5[3]);
					if (sz5 >= 5) {
						c28_off += dsx_popcnt8(q5[4] & 0x0f);
						has_c28 = (q5[4] & 0x10) != 0;
					}
				}
			}
		}
		if (dsx_read(DSX_ADDR, (uint16_t)(f->f12_query + 7), &sz8, 1) == 0 &&
		    sz8 > 0) {
			if (sz8 > sizeof(q8))
				sz8 = sizeof(q8);
			if (dsx_read(DSX_ADDR, (uint16_t)(f->f12_query + 8), q8, sz8) == 0) {
				dsx_dump("f12_q8", (uint16_t)(f->f12_query + 8), q8, sz8);
				if (sz8 >= 2)
					d1_off = q8[1] & 0x01;
			}
		}
		f->f12_data1 = (uint16_t)(f->f12_data + d1_off);
		if (has_c8) {
			f->f12_ctrl8 = (uint16_t)(f->f12_ctrl + c8_off);
			if (dsx_read(DSX_ADDR, f->f12_ctrl8, c8, sizeof(c8)) == 0) {
				f->max_x = (uint16_t)((c8[1] << 8) | c8[0]);
				f->max_y = (uint16_t)((c8[3] << 8) | c8[2]);
			}
		}
		if (!f->max_x || !f->max_y) {
			f->max_x = 1079;
			f->max_y = 2159;
		}
		if (has_c28) {
			f->f12_ctrl28 = (uint16_t)(f->f12_ctrl + c28_off);
		}
		f->num_fingers = 5;
		if (f->found_f01 && dsx_read(DSX_ADDR, f->f01_data, f01d, 2) == 0) {
			printf("X00TD TOUCH: f01 data [0x%04x]=%02x intr=%02x\n",
			    f->f01_data, f01d[0], f01d[1]);
		}
		printf("X00TD TOUCH: f12 max_x %u max_y %u ctrl8 0x%04x ctrl28 0x%04x data1 0x%04x (d0=%d)\n",
		    f->max_x, f->max_y, f->f12_ctrl8, f->f12_ctrl28, f->f12_data1, d1_off);
	}
#else
	if (f->found_f12) {
		if (dsx_read(DSX_ADDR, f->f12_query, b, 12) == 0) {
			dsx_dump("f12q", f->f12_query, b, 12);
			f->num_fingers = (b[1] & 0x07) + 1;
			f->max_x = (uint16_t)((b[7] << 8) | b[6]);
			f->max_y = (uint16_t)((b[9] << 8) | b[8]);
			printf("WHYRED TOUCH: dsx f12 fingers %d max_x %u max_y %u\n",
			    f->num_fingers, f->max_x, f->max_y);
		}
		printf("WHYRED TOUCH: dsx f12 ctrl 0x%04x data 0x%04x\n",
		    f->f12_ctrl, f->f12_data);
	}
#endif
}

/* Painted band across the top of the panel; defined with panel_report below. */
static void panel_band(uint32_t colour);

/*
 * Address-framing matrix. Every framing is tried against the one register
 * whose contents we know for certain, 0x00e9, and the first one that gives
 * back the same six bytes twice - and something else one slot above - is
 * kept for the rest of the probe. One boot therefore answers both "does the
 * address phase work at all" and, if it does, which framing the controller
 * wanted.
 */
static void
dsx_diag(void)
{
	uint8_t a[DSX_PDT_ENTRY_SIZE], b[DSX_PDT_ENTRY_SIZE];
	int frame, best = -1;

	printf("WHYRED TOUCH: framing matrix over %s\n",
	    dsx_qup ? "QUP1 (hardware I2C)" : "bit-bang");
	for (frame = 0; frame < DFRAME_COUNT; frame++) {
		if (dsx_frame_works(frame, a)) {
			dsx_dump(dsx_frame_name[frame], DSX_PDT_START, a,
			    sizeof(a));
			printf("WHYRED TOUCH: frame %s addressed\n",
			    dsx_frame_name[frame]);
			if (best < 0) {
				best = frame;
			}
		} else if (dsx_read_f(DSX_ADDR, DSX_PDT_START, b,
		    sizeof(b), frame) == 0) {
			dsx_dump(dsx_frame_name[frame], DSX_PDT_START, b,
			    sizeof(b));
			printf("WHYRED TOUCH: frame %s streams\n",
			    dsx_frame_name[frame]);
		} else {
			printf("WHYRED TOUCH: frame %s failed\n",
			    dsx_frame_name[frame]);
		}
	}
	if (best >= 0) {
		dsx_frame = best;
		printf("WHYRED TOUCH: using frame %s\n",
		    dsx_frame_name[best]);
	} else {
		printf("WHYRED TOUCH: no framing addressed the chip, keeping "
		    "%s\n", dsx_frame_name[dsx_frame]);
	}
}

/*
 * Read F12's 2D data block and report every change. The layout is not
 * assumed: the first sample is the idle snapshot, and a difference in any of
 * the eleven bytes means the controller is reporting something. The top band
 * is blue while nothing is seen and turns green on the first change, so the
 * panel itself answers "does the digitizer see my finger?" without a console.
 */
static struct touch_pin touch_irq;
static int touch_irq_ready;
#if defined(ARM64_BOARD_CONFIG_X00TD)
enum {
	X00TD_LANE_PON = 0,
	X00TD_LANE_SMB_CHGR,
	X00TD_LANE_SMB_USB,
	X00TD_LANE_FG_SOC,
	X00TD_LANE_FG_INFO,
	X00TD_LANE_RTC_RW,
	X00TD_LANE_COUNT
};

static const uint16_t x00td_lane_ppid[X00TD_LANE_COUNT] = {
	X00TD_SPMI_PON_PPID,
	X00TD_SPMI_SMB_CHGR,
	X00TD_SPMI_SMB_USB,
	X00TD_SPMI_FG_SOC,
	X00TD_SPMI_FG_INFO,
	X00TD_SPMI_RTC_RW,
};

static struct touch_pin x00td_vol_up;
static struct touch_pin x00td_vol_down;
static int x00td_vol_ready;
static volatile uint32_t x00td_spmi_lock;
static int x00td_spmi_tried, x00td_spmi_ok;
static uint32_t x00td_arb_ver, x00td_arb_feat, x00td_map0;
static uint16_t x00td_lane_apid[X00TD_LANE_COUNT] = {
	0xffffu, 0xffffu, 0xffffu, 0xffffu, 0xffffu, 0xffffu
};
static vm_offset_t x00td_lane_obs[X00TD_LANE_COUNT];
static uint8_t x00td_lane_poison[X00TD_LANE_COUNT];
static int x00td_keys_sleep_chan;
static int x00td_keys_started;
static int x00td_rtc_synced;

int x00td_spmi_init(void);
int x00td_spmi_read(unsigned sid, unsigned addr, uint8_t *out);

static uint32_t
x00td_mmio_rd(vm_offset_t addr)
{
	uint32_t v = *(volatile uint32_t *)addr;
	__asm__ volatile("dmb oshld" ::: "memory");
	return v;
}

static inline void
x00td_spmi_acquire(void)
{
	while (__sync_lock_test_and_set(&x00td_spmi_lock, 1u) != 0u) {
		__asm__ volatile("yield" ::: "memory");
	}
}

static inline void
x00td_spmi_release(void)
{
	__sync_lock_release(&x00td_spmi_lock);
}

static int
x00td_ppid_to_lane(unsigned ppid)
{
	for (int l = 0; l < X00TD_LANE_COUNT; l++) {
		if (x00td_lane_ppid[l] == ppid) {
			return l;
		}
	}
	return -1;
}

/*
 * Shared read-only SPMI PMIC arbiter v3 (0x30000000) observer engine.
 * On boot36, core+0x4 returned 3 (NOT 512), so clamping the scan to core+0x4
 * missed SID0 PON (0x008). Scanning all 512 PMIC_ARB_REG_CHNL slots inside
 * core+0x800..0xffc (exact 4 KiB core block in X00TD DT) finds PON, FG gen3,
 * SMB2, and RTC in one pass. Only EXT_READL commands are ever issued.
 */
int
x00td_spmi_init(void)
{
	vm_offset_t core;
	uint32_t on = 1;

	(void)PE_parse_boot_argn("sweetkeys_spmi", &on, sizeof(on));
	if (!on) {
		return -1;
	}
	x00td_spmi_acquire();
	if (x00td_spmi_tried) {
		int ok = x00td_spmi_ok;
		x00td_spmi_release();
		return ok ? 0 : -1;
	}
	x00td_spmi_tried = 1;
	core = ml_io_map_unmappable(X00TD_SPMI_CORE_PA, 0x1000, VM_WIMG_IO);
	if (core == 0) {
		x00td_spmi_release();
		printf("X00TD SPMI: core map failed\n");
		return -1;
	}
	x00td_arb_ver = x00td_mmio_rd(core + 0x0u);
	x00td_arb_feat = x00td_mmio_rd(core + 0x4u);
	if (x00td_arb_ver < 0x20000000u || x00td_arb_ver >= 0x40000000u) {
		x00td_spmi_release();
		printf("X00TD SPMI: unsupported arb=0x%x feat=0x%x\n",
		    x00td_arb_ver, x00td_arb_feat);
		return -1;
	}
	for (uint32_t i = 0; i < 512u; i++) {
		uint32_t m = x00td_mmio_rd(core + 0x800u + 4u * i);
		if (m == 0) {
			continue;
		}
		if (x00td_map0 == 0) {
			x00td_map0 = m;
		}
		unsigned ppid = (m >> 8) & 0xfffu;
		int lane = x00td_ppid_to_lane(ppid);
		if (lane >= 0 && x00td_lane_apid[lane] == 0xffffu) {
			x00td_lane_apid[lane] = (uint16_t)i;
		}
	}
	for (int l = 0; l < X00TD_LANE_COUNT; l++) {
		if (x00td_lane_apid[l] < 512u) {
			x00td_lane_obs[l] = ml_io_map_unmappable(
			    X00TD_SPMI_OBS_PA + 0x8000ULL * x00td_lane_apid[l],
			    0x1000, VM_WIMG_IO);
		}
	}
	x00td_spmi_ok = 1;
	x00td_spmi_release();
	printf("X00TD SPMI: v3 arb=0x%x feat=0x%x map0=0x%08x apids pon=%u smb=%u/%u fg=%u/%u rtc=%u\n",
	    x00td_arb_ver, x00td_arb_feat, x00td_map0,
	    x00td_lane_apid[X00TD_LANE_PON],
	    x00td_lane_apid[X00TD_LANE_SMB_CHGR],
		x00td_lane_apid[X00TD_LANE_SMB_USB],
	    x00td_lane_apid[X00TD_LANE_FG_SOC],
	    x00td_lane_apid[X00TD_LANE_FG_INFO],
	    x00td_lane_apid[X00TD_LANE_RTC_RW]);
	return 0;
}

int
x00td_spmi_read(unsigned sid, unsigned addr, uint8_t *out)
{
	int lane;
	vm_offset_t obs;
	uint64_t span, end;
	uint32_t cmd;

	if (!out || sid != 0 || addr > 0xffffu) {
		return -1;
	}
	lane = x00td_ppid_to_lane((sid << 8) | (addr >> 8));
	if (lane < 0) {
		return -1;
	}
	if (!x00td_spmi_tried && x00td_spmi_init() != 0) {
		return -1;
	}
	x00td_spmi_acquire();
	obs = x00td_lane_obs[lane];
	if (!x00td_spmi_ok || obs == 0 || x00td_lane_poison[lane]) {
		x00td_spmi_release();
		return -1;
	}
	cmd = (1u << 27) | ((addr & 0xffu) << 4);
	__asm__ volatile("dmb oshst" ::: "memory");
	*(volatile uint32_t *)obs = cmd;
	__asm__ volatile("dsb osh" ::: "memory");
	nanoseconds_to_absolutetime(1000000ULL, &span);
	end = mach_absolute_time() + span;
	while (mach_absolute_time() < end) {
		uint32_t st = x00td_mmio_rd(obs + 0x08u);
		if (st & 1u) {
			if (st & 0x0eu) {
				x00td_spmi_release();
				return -1;
			}
			*out = (uint8_t)x00td_mmio_rd(obs + 0x18u);
			x00td_spmi_release();
			return 0;
		}
		__asm__ volatile("yield" ::: "memory");
	}
	x00td_lane_poison[lane] = 1;
	x00td_spmi_release();
	printf("X00TD SPMI: timeout sid=%u addr=0x%04x lane=%d disabled\n",
	    sid, addr, lane);
	return -1;
}

static void
x00td_rtc_sync(void)
{
	uint32_t en = 1, off = X00TD_RTC_DEFAULT_OFF;
	uint32_t prev = 0, cur = 0;
	int ok = 0;

	if (x00td_rtc_synced) {
		return;
	}
	x00td_rtc_synced = 1;
	(void)PE_parse_boot_argn("sweetrtc", &en, sizeof(en));
	if (!en) {
		printf("X00TD RTC: disabled (sweetrtc=0)\n");
		return;
	}
	(void)PE_parse_boot_argn("sweetrtc_off", &off, sizeof(off));
	for (int attempt = 0; attempt < 4; attempt++) {
		uint8_t b[4];
		if (x00td_spmi_read(0, X00TD_SPMI_RTC_READ + 0, &b[0]) ||
		    x00td_spmi_read(0, X00TD_SPMI_RTC_READ + 1, &b[1]) ||
		    x00td_spmi_read(0, X00TD_SPMI_RTC_READ + 2, &b[2]) ||
		    x00td_spmi_read(0, X00TD_SPMI_RTC_READ + 3, &b[3])) {
			printf("X00TD RTC: SPMI read failed\n");
			return;
		}
		cur = (uint32_t)b[0] | ((uint32_t)b[1] << 8) |
		    ((uint32_t)b[2] << 16) | ((uint32_t)b[3] << 24);
		if (attempt > 0 && cur == prev) {
			ok = 1;
			break;
		}
		prev = cur;
	}
	if (!ok) {
		printf("X00TD RTC: unstable read (last=%u)\n", cur);
		return;
	}
	uint64_t epoch = (uint64_t)cur + (uint64_t)off;
	clock_set_calendar_microtime((clock_sec_t)epoch, 0);
	printf("X00TD RTC: raw=%u off=%u -> epoch=%llu\n",
	    cur, off, (unsigned long long)epoch);
}

static void
x00td_keys_wait(unsigned ms)
{
	uint64_t deadline;

	clock_interval_to_deadline(ms, NSEC_PER_MSEC, &deadline);
	(void)assert_wait_deadline(&x00td_keys_sleep_chan, THREAD_UNINT, deadline);
	thread_block(THREAD_CONTINUE_NULL);
}

static int
x00td_pon_read(uint8_t *out)
{
	return x00td_spmi_read(0, X00TD_SPMI_PON_RT, out) == 0 ? 0 : EIO;
}

static void
x00td_key_debounce(int key, const char *name, int raw, int *state,
    int *cand, uint8_t *cnt)
{
	if (raw == *state) {
		*cand = raw;
		*cnt = 0;
		return;
	}
	if (raw != *cand) {
		*cand = raw;
		*cnt = 1;
		return;
	}
	if (++(*cnt) >= 2u) {
		*state = raw;
		*cnt = 0;
		printf("X00TD KEYS: key=%d (%s) down=%d\n", key, name, raw);
		sweet_hid_key(key, raw);
	}
}

static void
x00td_keys_thread(__unused void *arg, __unused wait_result_t wr)
{
	int state[3] = { 0, 0, 0 }, cand[3] = { 0, 0, 0 };
	uint8_t cnt[3] = { 0, 0, 0 };
	unsigned pon_errs = 0;

	printf("X00TD KEYS: polling thread started (pon=%d vol_up=%d vol_down=%d)\n",
	    x00td_lane_obs[X00TD_LANE_PON] != 0, x00td_vol_ready, x00td_vol_ready);
	for (;;) {
		if (x00td_lane_obs[X00TD_LANE_PON] != 0) {
			uint8_t pon = 0;
			if (x00td_pon_read(&pon) == 0) {
				int now = (pon & 1u) ? 1 : 0;
				x00td_key_debounce(0, "power", now,
				    &state[0], &cand[0], &cnt[0]);
				pon_errs = 0;
			} else if ((pon_errs++ % 250u) == 0u) {
				printf("X00TD KEYS: PON read error #%u\n", pon_errs);
			}
		}
		if (x00td_vol_ready) {
			/* X00TD DT gpio_keys: vol_up=GPIO44, vol_down=GPIO43 (SOUTH, active-low). */
			int vup = !pin_read(&x00td_vol_up);
			int vdn = !pin_read(&x00td_vol_down);
			x00td_key_debounce(1, "vol_up", vup,
			    &state[1], &cand[1], &cnt[1]);
			x00td_key_debounce(2, "vol_down", vdn,
			    &state[2], &cand[2], &cnt[2]);
		}
		x00td_keys_wait(20);
	}
}

static void
x00td_keys_init(vm_offset_t south)
{
	uint32_t on = 1, spmi_on = 1;
	thread_t thread;

	if (x00td_keys_started) {
		return;
	}
	x00td_keys_started = 1;
	(void)PE_parse_boot_argn("sweetkeys", &on, sizeof(on));
	if (!on) {
		printf("X00TD KEYS: disabled (sweetkeys=0)\n");
		return;
	}
	(void)PE_parse_boot_argn("sweetkeys_spmi", &spmi_on, sizeof(spmi_on));
	pin_setup(&x00td_vol_up, south, X00TD_GPIO_VOL_UP);
	pin_setup(&x00td_vol_down, south, X00TD_GPIO_VOL_DOWN);
	x00td_vol_ready = 1;
	if (spmi_on && x00td_spmi_init() == 0) {
		x00td_rtc_sync();
	}
	printf("X00TD KEYS: spmi=%u arb=0x%x feat=0x%x map0=0x%08x pon-apid=%u vol44=%d vol43=%d\n",
	    spmi_on, x00td_arb_ver, x00td_arb_feat, x00td_map0,
	    x00td_lane_apid[X00TD_LANE_PON],
	    pin_read(&x00td_vol_up), pin_read(&x00td_vol_down));
	if (kernel_thread_start(x00td_keys_thread, NULL, &thread) == KERN_SUCCESS) {
		thread_deallocate(thread);
	}
}
#endif

#if defined(ARM64_BOARD_CONFIG_X00TD)
static struct dsx_funcs x00td_dsx;
static vm_offset_t x00td_north_tlmm;
static int x00td_sleep_chan;

static void dsx_reset(vm_offset_t north);

static void
x00td_touch_wait(unsigned ms)
{
	uint64_t deadline;

	clock_interval_to_deadline(ms, NSEC_PER_MSEC, &deadline);
	(void)assert_wait_deadline(&x00td_sleep_chan, THREAD_UNINT, deadline);
	thread_block(THREAD_CONTINUE_NULL);
}

static void
x00td_enable_f12_reporting(const struct dsx_funcs *f)
{
	uint8_t rpt = 0;

	if (!f->f12_ctrl28) {
		return;
	}
	(void)dsx_read(DSX_ADDR, f->f12_ctrl28, &rpt, 1);
	if (dsx_write(DSX_ADDR, f->f12_ctrl28, (uint8_t)(rpt | 0x1fu)) == 0) {
		printf("X00TD TOUCH: F12 reporting enabled (ctrl28 0x%04x: 0x%02x -> 0x%02x)\n",
		    f->f12_ctrl28, rpt, (uint8_t)(rpt | 0x1fu));
	} else {
		printf("X00TD TOUCH: F12 ctrl28 write FAILED at 0x%04x\n",
		    f->f12_ctrl28);
	}
}

static void
x00td_release_all(uint8_t *f_down, const uint16_t *f_hx,
    const uint16_t *f_hy, uint8_t nf)
{
	for (uint8_t fi = 0; fi < nf; fi++) {
		if (f_down[fi]) {
			sweet_hid_touch((int)fi, 0, (int)f_hx[fi], (int)f_hy[fi]);
			f_down[fi] = 0;
		}
	}
}

static void
x00td_touch_thread(__unused void *arg, __unused wait_result_t wr)
{
	uint8_t buf[5 * 8];
	uint8_t f_down[5] = { 0 };
	uint16_t f_hx[5] = { 0 }, f_hy[5] = { 0 };
	uint16_t max_x = x00td_dsx.max_x ? x00td_dsx.max_x : 1079u;
	uint16_t max_y = x00td_dsx.max_y ? x00td_dsx.max_y : 2159u;
	uint16_t data_reg = x00td_dsx.f12_data1 ? x00td_dsx.f12_data1 :
	    x00td_dsx.f12_data;
	uint8_t nf = (x00td_dsx.num_fingers > 0 && x00td_dsx.num_fingers <= 5) ?
	    (uint8_t)x00td_dsx.num_fingers : 5u;
	int down_logs = 0, pkt_logs = 0;
	unsigned ticks = 0, hb_ticks = 0, total_errs = 0, consec_errs = 0;
	uint8_t last_b0 = 0;

	x00td_enable_f12_reporting(&x00td_dsx);
	x00td_touch_wait(20);
	printf("X00TD TOUCH: polling thread started (data1 0x%04x max %u/%u nf=%u)\n",
	    data_reg, max_x, max_y, nf);
	for (;;) {
		int irq_low = touch_irq_ready && !pin_read(&touch_irq);
		uint8_t any_down = 0;

		for (uint8_t fi = 0; fi < nf; fi++) {
			any_down |= f_down[fi];
		}

		if (irq_low || any_down || (ticks++ % 4u) == 0) {
			uint8_t read_nf = (irq_low || any_down) ? nf : 1u;

			if (irq_low && x00td_dsx.found_f01) {
				uint8_t st_dummy[2];
				(void)dsx_read(DSX_ADDR, x00td_dsx.f01_data, st_dummy, 2);
			}
			if (dsx_read(DSX_ADDR, data_reg, buf, (int)(read_nf * 8u)) != 0) {
				total_errs++;
				consec_errs++;
				if (consec_errs == 1u || (total_errs % 50u) == 0u) {
					printf("X00TD TOUCH: F12 read error (#%u consec=%u)\n",
					    total_errs, consec_errs);
				}
				x00td_release_all(f_down, f_hx, f_hy, nf);
				(void)i2c_clear_bus();
				if (consec_errs >= 10u && x00td_north_tlmm) {
					printf("X00TD TOUCH: %u consecutive errors; resetting DSX\n",
					    consec_errs);
					dsx_reset(x00td_north_tlmm);
					dsx_identify(&x00td_dsx);
					x00td_enable_f12_reporting(&x00td_dsx);
					max_x = x00td_dsx.max_x ? x00td_dsx.max_x : 1079u;
					max_y = x00td_dsx.max_y ? x00td_dsx.max_y : 2159u;
					data_reg = x00td_dsx.f12_data1 ? x00td_dsx.f12_data1 :
					    x00td_dsx.f12_data;
					nf = (x00td_dsx.num_fingers > 0 && x00td_dsx.num_fingers <= 5) ?
					    (uint8_t)x00td_dsx.num_fingers : 5u;
					consec_errs = 0u;
				}
				x00td_touch_wait(50);
				continue;
			}
			consec_errs = 0u;
			last_b0 = buf[0];
			if (buf[0] != 0x00 && pkt_logs < 6) {
				pkt_logs++;
				printf("X00TD TOUCH: pkt %02x %02x %02x %02x %02x %02x %02x %02x\n",
				    buf[0], buf[1], buf[2], buf[3], buf[4], buf[5], buf[6], buf[7]);
			}
			for (uint8_t fi = 0; fi < read_nf; fi++) {
				const uint8_t *rec = &buf[fi * 8u];
				uint8_t obj = rec[0] & 0x07u;

				if (obj >= 1u && obj <= 6u) {
					uint16_t x_raw = (uint16_t)((rec[2] << 8) | rec[1]);
					uint16_t y_raw = (uint16_t)((rec[4] << 8) | rec[3]);

					if (x_raw <= max_x && y_raw <= max_y) {
						unsigned x_hid = (unsigned)((uint32_t)x_raw * 1079u) / max_x;
						/* SweetHIDTouch normalizes y by / 2400; stretch panel height to 0..2399. */
						unsigned y_hid = (unsigned)((uint32_t)y_raw * 2399u) / max_y;

						if (fi == 0 && !f_down[0] && down_logs < 8) {
							down_logs++;
							printf("X00TD TOUCH: down x=%u y=%u -> hid %u,%u\n",
							    x_raw, y_raw, x_hid, y_hid);
						}
						f_hx[fi] = (uint16_t)x_hid;
						f_hy[fi] = (uint16_t)y_hid;
						sweet_hid_touch((int)fi, 1, (int)x_hid, (int)y_hid);
						f_down[fi] = 1u;
					}
				} else if (obj == 0u && f_down[fi]) {
					/* Lift at the finger's last position instead of jumping parent HID coords to (0,0). */
					sweet_hid_touch((int)fi, 0, (int)f_hx[fi], (int)f_hy[fi]);
					f_down[fi] = 0u;
				}
			}
		}
		if (++hb_ticks >= 250u) {
			uint8_t f01_st = 0;
			int irq_lvl = touch_irq_ready ? pin_read(&touch_irq) : -1;

			hb_ticks = 0u;
			if (x00td_dsx.found_f01) {
				(void)dsx_read(DSX_ADDR, x00td_dsx.f01_data, &f01_st, 1);
			}
			printf("X00TD TOUCH: heartbeat irq=%d b0=0x%02x f01=0x%02x errs=%u consec=%u down=%u\n",
			    irq_lvl, last_b0, f01_st, total_errs, consec_errs, any_down);
		}
		x00td_touch_wait(8);
	}
}
#endif

static void
touch_irq_setup(vm_offset_t north)
{
	if (!touch_irq_ready) {
		pin_setup(&touch_irq, north, WHYRED_IRQ);
		touch_irq_ready = 1;
	}
}

static void
dsx_touch_test(const struct dsx_funcs *f, uint32_t seconds)
{
	uint8_t b[8];
	int i, touched = 0, irq_level, irq_edges = 0;
	uint16_t max_x = f->max_x ? f->max_x : 1079;
	uint16_t max_y = f->max_y ? f->max_y : 2159;
	uint32_t hid_on = 0;
	static int was_down = 0;
	(void)PE_parse_boot_argn("sweethidtouch", &hid_on, sizeof(hid_on));

	if (!f->found_f12 || !f->f12_data) {
		printf("WHYRED TOUCH: no F12 data base, cannot poll touch\n");
		return;
	}
	if (seconds > 60) {
		seconds = 60;	/* keep the boot bounded */
	}

	/* Enable active reporting: write 0x00 to the F12 control base. */
	if (dsx_write(DSX_ADDR, f->f12_ctrl, 0x00) == 0) {
		printf("WHYRED TOUCH: F12 active mode enabled (ctrl 0x%04x = 0)\n",
		    f->f12_ctrl);
	} else {
		printf("WHYRED TOUCH: F12 active-mode write FAILED at 0x%04x\n",
		    f->f12_ctrl);
	}
	delay(50000);

	irq_level = touch_irq_ready ? pin_read(&touch_irq) : 1;
	printf("WHYRED TOUCH: polling F12 data 0x%04x for %u s; irq %d at start; "
	    "max_x %u max_y %u\n", f->f12_data, seconds, irq_level, max_x, max_y);
	panel_band(0xff2040e0);		/* blue: waiting for a finger */

	for (i = 0; i < (int)(seconds * 50); i++) {
		int reported = 0;

		if (touch_irq_ready) {
			int level = pin_read(&touch_irq);

			if (level != irq_level) {
				irq_edges++;
				printf("WHYRED TOUCH: irq %d -> %d (edge %d)\n",
				    irq_level, level, irq_edges);
				irq_level = level;
				if (!touched) {
					touched = 1;
					panel_band(0xff20e020);
				}
			}
		}
		if (dsx_read(DSX_ADDR, f->f12_data, b, sizeof(b)) != 0) {
			printf("WHYRED TOUCH: F12 data read failed\n");
			break;
		}
		if (b[0] == 0x01) {
			uint16_t x_raw = (uint16_t)((b[2] << 8) | b[1]);
			uint16_t y_raw = (uint16_t)((b[4] << 8) | b[3]);
			unsigned x_panel, y_panel;

			if (x_raw > max_x || y_raw > max_y) {
				printf("WHYRED TOUCH: garbage read x_raw %u y_raw %u "
				    "(max %u/%u) - skipping\n", x_raw, y_raw,
				    max_x, max_y);
			} else {
				x_panel = (unsigned)((uint32_t)x_raw * 1079u) / max_x;
				y_panel = (unsigned)((uint32_t)y_raw * 2159u) / max_y;
				printf("WHYRED TOUCH: TOUCH x_raw %u y_raw %u -> panel x %u "
				    "y %u (z %u wx %u wy %u)\n", x_raw, y_raw, x_panel,
				    y_panel, b[5], b[6], b[7]);
				if (hid_on) {
					sweet_hid_touch(0, 1, (int)x_panel, (int)y_panel);
				}
				was_down = 1;
			}
			if (!touched) {
				touched = 1;
				panel_band(0xff20e020);	/* green: seen */
			}
			reported = 1;
		} else if (was_down) {
			if (hid_on) {
				sweet_hid_touch(0, 0, 0, 0);
			}
			was_down = 0;
		}
		if (!reported && i % 50 == 0) {
			/* Once a second: prove the poll is alive and show the
			 * idle report so a silent digitizer is obvious. */
			printf("WHYRED TOUCH: poll %u s obj %02x irq %d\n",
			    i / 50, b[0], irq_level);
		}
		delay(20000);
	}
	printf("WHYRED TOUCH: touch test done (%s)\n",
	    touched ? "data changed" : "nothing seen");
}

/*
 * whyred's panel scanout buffer, same constants santoni_fb_test() uses
 * (bsd/dev/santoni_sdhci.c). Painting here is independent of the console:
 * the four-bar test proved writes to this address reach the panel.
 *
 * Colour code, top quarter of the screen:
 *   white    first ack 0x01  Novatek running firmware
 *   yellow   first ack 0x62  Novatek still in bootloader
 *   cyan     first ack 0x20  Synaptics panel
 *   magenta  some other address answered
 *   red      nothing acknowledged
 * Bottom three quarters: green if at least one address answered, else red.
 */
#define WHYRED_FB_PHYS		0x9d400000ULL
#define WHYRED_FB_WIDTH		1080u
#define WHYRED_FB_HEIGHT	2160u
#define WHYRED_FB_STRIDE	4320u	/* bytes, 32 bpp */

static uint32_t
panel_code(int acks, uint8_t first)
{
	if (acks <= 0) {
		return 0xffe02020;	/* red */
	}
	switch (first) {
	case 0x01:
		return 0xffffffff;	/* white */
	case 0x62:
		return 0xffffff20;	/* yellow */
	case 0x20:
		return 0xff20e0e0;	/* cyan */
	default:
		return 0xffff20ff;	/* magenta */
	}
}

static volatile uint32_t *panel_fb;

static volatile uint32_t *
panel_map(void)
{
	if (panel_fb == NULL) {
		panel_fb = (volatile uint32_t *)ml_io_map_unmappable(
		    WHYRED_FB_PHYS,
		    (vm_size_t)WHYRED_FB_STRIDE * WHYRED_FB_HEIGHT,
		    VM_WIMG_IO);
	}
	return panel_fb;
}

static int
panel_fill_rows(uint32_t top, uint32_t bottom)
{
	volatile uint32_t *fb = panel_map();

	if (fb == NULL) {
		return ENOMEM;
	}
	for (uint32_t y = 0; y < WHYRED_FB_HEIGHT; y++) {
		volatile uint32_t *line = fb + (uint64_t)y *
		    (WHYRED_FB_STRIDE / 4);
		uint32_t px = (y < WHYRED_FB_HEIGHT / 4) ? top : bottom;

		for (uint32_t x = 0; x < WHYRED_FB_WIDTH; x++) {
			line[x] = px;
		}
	}
	return 0;
}

/* Cheap visible state for the touch poll: a band across the top. */
static void
panel_band(uint32_t colour)
{
	volatile uint32_t *fb = panel_map();

	if (fb == NULL) {
		return;
	}
	for (uint32_t y = 0; y < 120; y++) {
		volatile uint32_t *line = fb + (uint64_t)y *
		    (WHYRED_FB_STRIDE / 4);

		for (uint32_t x = 0; x < WHYRED_FB_WIDTH; x++) {
			line[x] = colour;
		}
	}
}

static int
panel_report(int acks, uint8_t first)
{
	return panel_fill_rows(panel_code(acks, first),
	    acks > 0 ? 0xff20e020 : 0xffe02020);
}

/*
 * whyred's DT: synaptics,reset-active-ms = 20, reset-delay-ms = 200. The
 * controller boots its firmware during that delay, so wait before any read.
 * This is also the escape hatch from flash-programming mode: a reset after
 * ENABLE_FLASH_PROG brings the part back to application firmware.
 */
static void
dsx_reset(vm_offset_t north)
{
	struct touch_pin rst;

	dsx_cur_page = -1;

	pin_setup(&rst, north, WHYRED_RST);
	pin_out(&rst, 0);
	delay(20000);
	pin_out(&rst, 1);
	delay(250000);
	printf("WHYRED TOUCH: reset pulse low 20 ms, high 200 ms + 50 ms "
	    "settle\n");
}

/*
 * Diagnostics only: hand the phone back to the bootloader without a key
 * press. The vendor msm-poweroff.c does exactly this for
 * "reboot bootloader": write RESTART_REASON_BOOTLOADER into the IMEM slot
 * and drop PS_HOLD. sdm660.dtsi names both:
 *
 *   qcom,msm-imem@146bf000 / restart_reason@65c -> 0x146bf65c
 *   restart@10ac000    ("qcom,pshold")          -> 0x010ac000
 *
 * ABL reads the reason on the next boot and enters fastboot. IMEM is in the
 * always-on domain and survives the warm reset PS_HOLD causes, which is why
 * the reason has to be written first.
 */
#define IMEM_RESTART_REASON_PA	0x146bf65cu
#define PSHOLD_PA		0x010ac000u
#define RESTART_REASON_BOOTLOADER 0x77665500u

static void
whyred_reboot_bootloader(void)
{
	volatile uint32_t *reason, *pshold;

	reason = (volatile uint32_t *)ml_io_map_unmappable(
	    IMEM_RESTART_REASON_PA, 4, VM_WIMG_IO);
	pshold = (volatile uint32_t *)ml_io_map_unmappable(PSHOLD_PA, 4,
	    VM_WIMG_IO);
	if (!reason || !pshold) {
		printf("WHYRED TOUCH: cannot map IMEM/PS_HOLD, staying up\n");
		return;
	}
	*reason = RESTART_REASON_BOOTLOADER;
	__asm__ volatile("dsb sy" ::: "memory");
	printf("WHYRED TOUCH: restart reason 0x%08x set, resetting to fastboot\n",
	    RESTART_REASON_BOOTLOADER);
	/* two flusher ticks, so the ring lands before the reset */
	delay(3000000);
	*pshold = 0;
	for (;;) {
		delay(1000000);
	}
}

/*
 * Once XNU owns the USB controller the diag image has no way back except the
 * reset above, and a stall in the GCC or QUP register window happens before
 * that call is reached - the phone then sits on the colour bars with no USB at
 * all until someone holds Power. Arm this before the first clock write so a
 * hung probe still lands in fastboot: the timer runs on another core, and both
 * the IMEM reason and PS_HOLD are outside the BLSP register window that
 * stalls. sweetouchwatchdog=<seconds> overrides the delay, 0 disables it.
 */
static void
whyred_reboot_watchdog(void *arg, __unused wait_result_t wr)
{
	int seconds = (int)(uintptr_t)arg;

	printf("WHYRED TOUCH: reboot watchdog armed, %d s\n", seconds);
	while (seconds > 0) {
		int chunk = seconds > 10 ? 10 : seconds;

		(void)tsleep(&whyred_reboot_watchdog, PZERO, "sweetwd",
		    chunk * hz);
		seconds -= chunk;
	}
	printf("WHYRED TOUCH: watchdog fired, probe did not finish\n");
	whyred_reboot_bootloader();
}

static void
whyred_arm_reboot_watchdog(void)
{
	uint32_t seconds = 0;
	thread_t thread;

	if (!PE_parse_boot_argn("sweetouchwatchdog", &seconds,
	    sizeof(seconds))) {
		seconds = 300;
	}
	if (seconds == 0) {
		return;
	}
	if (kernel_thread_start(whyred_reboot_watchdog,
	    (void *)(uintptr_t)seconds, &thread) == KERN_SUCCESS) {
		thread_deallocate(thread);
	} else {
		printf("WHYRED TOUCH: cannot arm the reboot watchdog\n");
	}
}

int
santoni_touch_probe(void)
{
	vm_offset_t south, north;
	uint32_t on = 0, pulse = 0, wait, halt, qup = 0, reboot = 0;
	uint8_t id[3] = { 0, 0, 0 };
	uint8_t first_ack = 0;
	struct dsx_funcs dsx;
	int addr, acks = 0, pulsed, saw_rmi = 0;
	uint32_t touch_s;
	uint32_t rst_cfg, rst_io, irq_cfg, irq_io;
	vm_offset_t bus_tile;
#if defined(ARM64_BOARD_CONFIG_X00TD)
	uint32_t enabled = 1, i2c_diag = 0;

	if (touch_probe_done) {
		return 0;
	}
	(void)PE_parse_boot_argn("sweettouch", &enabled, sizeof(enabled));
	(void)PE_parse_boot_argn("sweetouchi2c", &i2c_diag, sizeof(i2c_diag));
	if (!enabled && !i2c_diag) {
		printf("X00TD TOUCH: disabled (sweettouch=0)\n");
		return 0;
	}
	on = i2c_diag;
#else
	if (touch_probe_done) {
		return 0;
	}
	if (!PE_parse_boot_argn("sweetouchi2c", &on, sizeof(on)) || !on) {
		return 0;
	}
#endif
	touch_probe_done = 1;

	/*
	 * Arm the way out before the first clock or QUP register write. A stall
	 * in either window leaves the phone with no USB at all, and the reset
	 * at the end of the probe is never reached, so the timer has to start
	 * here.
	 */
	if (PE_parse_boot_argn("sweetouchreboot", &reboot, sizeof(reboot)) &&
	    reboot) {
		whyred_arm_reboot_watchdog();
	}

#if defined(ARM64_BOARD_CONFIG_X00TD)
	/* X00TD gpio_keys: vol_down=GPIO43 (0x2b000), vol_up=GPIO44 (0x2c000) in SOUTH. */
	south = ml_io_map_unmappable(WHYRED_TLMM_BASE + WHYRED_TLMM_SOUTH,
	    0x40000, VM_WIMG_IO);
#else
	south = ml_io_map_unmappable(WHYRED_TLMM_BASE + WHYRED_TLMM_SOUTH,
	    0x10000, VM_WIMG_IO);
#endif
	north = ml_io_map_unmappable(WHYRED_TLMM_BASE + WHYRED_TLMM_NORTH,
	    0x50000, VM_WIMG_IO);
	if (south == 0 || north == 0) {
		printf("WHYRED TOUCH: TLMM map failed (south %p north %p)\n",
		    (void *)south, (void *)north);
		return ENOMEM;
	}

	/* Raw reset/IRQ state before anything is touched. */
	rst_cfg = tlmm_rd(north + TLMM_REG_SIZE * WHYRED_RST + TLMM_CTRL);
	rst_io = tlmm_rd(north + TLMM_REG_SIZE * WHYRED_RST + TLMM_IO);
	irq_cfg = tlmm_rd(north + TLMM_REG_SIZE * WHYRED_IRQ + TLMM_CTRL);
	irq_io = tlmm_rd(north + TLMM_REG_SIZE * WHYRED_IRQ + TLMM_IO);
	printf("WHYRED TOUCH: tlmm south %p north %p; rst cfg %08x io %08x; "
	    "irq cfg %08x io %08x\n", (void *)south, (void *)north, rst_cfg,
	    rst_io, irq_cfg, irq_io);

#if defined(ARM64_BOARD_CONFIG_X00TD)
	/* SDM636/660 TLMM places GPIO 14/15 (blsp_i2c4) in the NORTH tile. */
	bus_tile = north;
#else
	bus_tile = south;
#endif
	pin_setup(&touch_sda, bus_tile, WHYRED_SDA);
	pin_setup(&touch_scl, bus_tile, WHYRED_SCL);
	printf("WHYRED TOUCH: sda%d ctl %08x scl%d ctl %08x; idle sda %d scl "
	    "%d\n", WHYRED_SDA, touch_sda.idle, WHYRED_SCL, touch_scl.idle,
	    pin_read(&touch_sda), pin_read(&touch_scl));

	pulsed = i2c_clear_bus();
	if (pulsed) {
		printf("WHYRED TOUCH: bus was stuck low, %d clocks\n", pulsed);
	}

	if (PE_parse_boot_argn("sweetouchreset", &pulse, sizeof(pulse)) && pulse) {
		dsx_reset(north);
	}

#if defined(ARM64_BOARD_CONFIG_X00TD)
	(void)addr; (void)id; (void)qup;
	if (i2c_ack(DSX_ADDR)) {
		acks = 1;
		first_ack = DSX_ADDR;
		saw_rmi = 1;
		printf("X00TD TOUCH: ack 0x%02x\n", DSX_ADDR);
	} else if (!pulse) {
		dsx_reset(north);
		if (i2c_ack(DSX_ADDR)) {
			acks = 1;
			first_ack = DSX_ADDR;
			saw_rmi = 1;
			printf("X00TD TOUCH: ack 0x%02x after reset\n", DSX_ADDR);
		}
	}
	if (!saw_rmi) {
		for (addr = 0x08; addr <= 0x77; addr++) {
			if (!i2c_ack((uint8_t)addr)) {
				continue;
			}
			acks++;
			if (acks == 1) {
				first_ack = (uint8_t)addr;
			}
			printf("X00TD TOUCH: fallback ack 0x%02x\n", addr);
		}
		printf("X00TD TOUCH: no DSX at 0x%02x (acks %d, sda %d scl %d)\n",
		    DSX_ADDR, acks, pin_read(&touch_sda), pin_read(&touch_scl));
	}
	x00td_keys_init(south);

	if (saw_rmi) {
		touch_irq_setup(north);
		dsx_diag();
		dsx_identify(&dsx);
		if (!dsx.found_f12) {
			printf("X00TD TOUCH: F12 absent (%d entries), resetting once\n",
			    dsx.entries);
			dsx_reset(north);
			dsx_diag();
			dsx_identify(&dsx);
		}
		touch_s = 0;
		if (PE_parse_boot_argn("sweetouchtouch", &touch_s,
		    sizeof(touch_s)) && touch_s) {
			dsx_touch_test(&dsx, touch_s);
		}
		if (dsx.found_f12 && enabled) {
			thread_t thread;
			kern_return_t kr;

			x00td_dsx = dsx;
			x00td_north_tlmm = north;
			kr = kernel_thread_start(x00td_touch_thread, NULL, &thread);
			if (kr == KERN_SUCCESS) {
				thread_deallocate(thread);
			} else {
				printf("X00TD TOUCH: failed to start polling thread (kr=%d)\n",
				    (int)kr);
			}
		}
	}
#else /* !ARM64_BOARD_CONFIG_X00TD */
	for (addr = 0x08; addr <= 0x77; addr++) {
		if (!i2c_ack((uint8_t)addr)) {
			continue;
		}
		acks++;
		if (acks == 1) {
			first_ack = (uint8_t)addr;
		}
		printf("WHYRED TOUCH: ack 0x%02x\n", addr);
		if (addr == DSX_ADDR) {
			/* Synaptics DSX: the Novatek page protocol would only
			 * return noise, the DSX page-table dump below is the
			 * real identification. */
			saw_rmi = 1;
			continue;
		}
		if (nvt_read((uint8_t)addr, 0x00, 0x00, id, sizeof(id)) == 0) {
			printf("WHYRED TOUCH: id 0x%02x %02x %02x %02x\n", addr,
			    id[0], id[1], id[2]);
		} else {
			printf("WHYRED TOUCH: id 0x%02x read failed\n", addr);
		}
	}

	printf("WHYRED TOUCH: scan done, %d address(es) acknowledged; sda %d "
	    "scl %d\n", acks, pin_read(&touch_sda), pin_read(&touch_scl));

	if (saw_rmi) {
		/*
		 * The address is known and the bus is healthy, so the QUP can
		 * take over the same wires. Init is after the scan on purpose:
		 * it re-muxes GPIO2/3 from plain GPIO to blsp_i2c1, which would
		 * break the bit-bang search if it came first. If the QUP does
		 * not come up, every read below stays on the old path.
		 */
		if (PE_parse_boot_argn("sweeti2c", &qup, sizeof(qup)) && qup) {
			if (sweet_i2c_init() == 0) {
				dsx_qup = 1;
				printf("WHYRED TOUCH: DSX reads over QUP1 "
				    "(hardware I2C, repeated start)\n");
			} else {
				printf("WHYRED TOUCH: QUP1 init failed, "
				    "staying on bit-bang\n");
			}
		}
		touch_irq_setup(north);
		dsx_diag();
		dsx_identify(&dsx);
		if (!dsx.found_f12 && dsx.found_f01 && dsx.entries <= 2) {
			/*
			 * F34 + F01 and nothing else is exactly the table the
			 * flash-programming (bootloader) firmware exposes, and
			 * it is what a part left in flash-pgm mode looks like.
			 * One reset boots it back into application firmware.
			 */
			printf("WHYRED TOUCH: PDT has %d entries, F01 and no "
			    "F12 - bootloader mode; resetting once\n",
			    dsx.entries);
			dsx_reset(north);
			dsx_diag();
			dsx_identify(&dsx);
		}
		touch_s = 0;
		if (PE_parse_boot_argn("sweetouchtouch", &touch_s,
		    sizeof(touch_s)) && touch_s) {
			dsx_touch_test(&dsx, touch_s);
		}
	}
#endif /* ARM64_BOARD_CONFIG_X00TD */

	/*
	 * Hold the panel so the answer is readable without a serial cable:
	 * the first iOS frame clears the console, and these lines print
	 * minutes before it. sweetouchwait=SECONDS overrides the 15 s hold,
	 * 0 continues immediately.
	 */
	/*
	 * sweetouchhalt=1: repeat the result forever instead of booting on.
	 * The panel is the only output on this phone, so a boot that keeps
	 * scrolling is easy to miss; a halted boot can be read at leisure and
	 * then powered off. Diagnostic images only.
	 */
	halt = 0;
	if (PE_parse_boot_argn("sweetouchhalt", &halt, sizeof(halt)) && halt) {
		if (panel_report(acks, first_ack) != 0) {
			printf("WHYRED TOUCH: panel paint failed\n");
		}
		for (;;) {
			printf("WHYRED TOUCH: RESULT acks=%d first=0x%02x sda=%d "
			    "scl=%d id=%02x%02x%02x\n", acks, first_ack,
			    pin_read(&touch_sda), pin_read(&touch_scl), id[0],
			    id[1], id[2]);
			delay(2000000);
		}
	}

#if defined(ARM64_BOARD_CONFIG_X00TD)
	wait = on ? 15 : 0;
#else
	wait = 15;
#endif
	(void)PE_parse_boot_argn("sweetouchwait", &wait, sizeof(wait));
	if (wait) {
		if (wait > 60) {
			wait = 60;
		}
		printf("WHYRED TOUCH: holding the panel %u s\n", wait);
		delay((int)(wait * 1000000u));
	}

	/*
	 * The diag image cannot be recovered by adb once XNU owns the phone,
	 * so it walks itself back to fastboot. Only the diagnostic build
	 * passes this boot argument.
	 */
	if (PE_parse_boot_argn("sweetouchreboot", &reboot, sizeof(reboot)) &&
	    reboot) {
		whyred_reboot_bootloader();
	}
	return acks ? 0 : ENXIO;
}

#else /* !ARM64_BOARD_CONFIG_WHYRED */

int
santoni_touch_probe(void)
{
	return ENXIO;
}

#endif /* ARM64_BOARD_CONFIG_WHYRED */
