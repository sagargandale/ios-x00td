#!/usr/bin/env python3
"""Transplant a CI X00TD x00td-boot-img kernel onto a proven X00TD base image.

CI's x00td-boot-img artifact ships a minimal 7328 B ADT (rsize=0). Transplanting
the CI SWEETXNU header (0x408 B, keeping CI's exact segment table!) and segments
onto a proven 10016 B ADT + 50 B ramdisk + exact DTB base image avoids the 0213
dtb_diff / segment-offset bugs.

Example:
  python3 tools/x00td_pack_boot.py \
      --base images/local-0211/shim-boot-0211-18_9-fast.img \
      --ci images/ci-0228/shim-boot.img \
      --out images/local-0228/shim-boot-0228-diag1.img \
      --extra "sweetlog=1 x00tdwifi=5 wifi=1 x00td_diag=1 x00td_smmu=1" \
      --expect "announced diag 0x1001"
"""
import argparse
import gzip
import os
import struct
import zlib

PAGE = 4096
MAGIC = b"SWEETXNU"
CMDLINE_OFF = 0x48
CMDLINE_LEN = 608
HDR_END = 0x408

DEFAULT_COMMON = (
    "debug=0x14e serial=3 disable_kprintf_output=1 sweetfb_stayon=1 "
    "sweetfb_hz=30 sweetfb_noconsole=1 sweetfb_native=0 sweetfb_scale=1 "
    "sweetfb_aspect=1 sweetfb_h=2250 sweetcpufreq=0 rd=emmcroot0 -v keepsyms=1 "
    "x00td cpus=4 emmcrw=1 cs_enforcement_disable=1 unentitled_ios_sim_launch=1 "
    "launchd_unsecure_cache=1 sweettouch=1 x00tdcpul=91 x00tdhs200=100 "
    "sweetkeys=1 sweetkeys_spmi=1 sweetbattery=1 sweetrtc=1"
)


def parse_boot(data):
    assert data[:8] == b"ANDROID!", "not an Android boot image"
    ks, ka, rs, ra, ss, sa, ta, ps = struct.unpack_from("<8I", data, 8)
    hv, ov = struct.unpack_from("<2I", data, 40)
    assert ps == PAGE and hv in (0, 1, 2), f"unexpected page={ps} hv={hv}"
    return dict(ks=ks, ka=ka, rs=rs, ra=ra, ss=ss, sa=sa, ta=ta, ps=ps,
                hv=hv, ov=ov, hdr_rest=data[48:ps])


def split_kernel(data, h):
    field = data[h["ps"]:h["ps"] + h["ks"]]
    dc = zlib.decompressobj(16 + zlib.MAX_WBITS)
    img = dc.decompress(field) + dc.flush()
    assert dc.eof, "truncated gzip kernel payload"
    return img, dc.unused_data


def pad(b):
    r = len(b) % PAGE
    return b if r == 0 else b + b"\x00" * (PAGE - r)


def pack_boot(base_path, ci_path, out_path, cmdline, expects):
    base_data = open(base_path, "rb").read()
    bh = parse_boot(base_data)
    base_img, base_dtb = split_kernel(base_data, bh)
    base_off = base_img.rfind(MAGIC)
    assert base_off >= 0, "SWEETXNU magic missing in base image"
    base_shim = base_img[:base_off]
    b_adt_off, b_adt_len = struct.unpack_from("<QQ", base_img, base_off + 0x20)
    base_adt = base_img[base_off + b_adt_off:base_off + b_adt_off + b_adt_len]
    rd_start = bh["ps"] + len(pad(base_data[bh["ps"]:bh["ps"] + bh["ks"]]))
    base_rd = base_data[rd_start:rd_start + bh["rs"]]

    dtb_tot = struct.unpack_from(">I", base_dtb, 4)[0]
    assert base_dtb[:4] == b"\xd0\x0d\xfe\xed" and len(base_dtb) == dtb_tot, "DTB trailing bytes mismatch"

    ci_data = open(ci_path, "rb").read()
    ci_img, _ = split_kernel(ci_data, parse_boot(ci_data))
    ci_off = ci_img.rfind(MAGIC)
    assert ci_off >= 0, "SWEETXNU magic missing in CI image"
    c_adt_off, _ = struct.unpack_from("<QQ", ci_img, ci_off + 0x20)
    ci_hdr = ci_img[ci_off:ci_off + HDR_END]
    ci_segs = ci_img[ci_off + HDR_END:ci_off + c_adt_off]

    for s in expects:
        sb = s.encode("utf-8")
        assert sb in ci_segs, f"missing expected marker string: {s!r}"

    hdr = bytearray(ci_hdr)
    assert len(hdr) == HDR_END and hdr[:8] == MAGIC
    struct.pack_into("<QQ", hdr, 0x20, HDR_END + len(ci_segs), len(base_adt))
    cb = cmdline.encode("ascii")
    assert len(cb) < CMDLINE_LEN, f"cmdline too long: {len(cb)} >= {CMDLINE_LEN}"
    hdr[CMDLINE_OFF:CMDLINE_OFF + CMDLINE_LEN] = cb + b"\x00" * (CMDLINE_LEN - len(cb))

    gz_img = gzip.compress(base_shim + bytes(hdr) + ci_segs + base_adt, compresslevel=6, mtime=0)
    kfield = gz_img + base_dtb
    out = bytearray(PAGE)
    out[:8] = b"ANDROID!"
    struct.pack_into(
        "<8I", out, 8,
        len(kfield), bh["ka"], len(base_rd), bh["ra"],
        bh["ss"], bh["sa"], bh["ta"], bh["ps"],
    )
    struct.pack_into("<2I", out, 40, bh["hv"], bh["ov"])
    out[48:PAGE] = bh["hdr_rest"]
    out += pad(kfield) + pad(base_rd)

    # Round-trip sanity checks.
    vd = bytes(out)
    vh = parse_boot(vd)
    vimg, vdtb = split_kernel(vd, vh)
    voff = vimg.rfind(MAGIC)
    assert len(vdtb) == struct.unpack_from(">I", vdtb, 4)[0]
    assert vimg[voff + 0x2a8:voff + HDR_END] == ci_img[ci_off + 0x2a8:ci_off + HDR_END]
    assert struct.unpack_from("<Q", vimg, voff + 0x28)[0] == len(base_adt)
    assert vh["rs"] == len(base_rd)
    got_cmd = vimg[voff + CMDLINE_OFF:voff + CMDLINE_OFF + CMDLINE_LEN].split(b"\x00", 1)[0].decode("ascii")
    assert got_cmd == cmdline

    os.makedirs(os.path.dirname(os.path.abspath(out_path)), exist_ok=True)
    with open(out_path, "wb") as f:
        f.write(vd)
    print(f"WROTE {out_path} ({len(vd)} B): adt={len(base_adt)} B, rd={len(base_rd)} B, cmd_len={len(cb)}")


def main():
    ap = argparse.ArgumentParser(description="Transplant CI X00TD kernel onto proven base boot image.")
    ap.add_argument("--base", required=True, help="Proven X00TD base boot image (e.g. 10016 B ADT, rsize=50)")
    ap.add_argument("--ci", required=True, help="CI shim-boot.img from x00td-boot-img artifact")
    ap.add_argument("--out", required=True, help="Output boot image path")
    ap.add_argument("--cmdline", help="Full boot-args cmdline (overrides --common/--extra)")
    ap.add_argument("--common", default=DEFAULT_COMMON, help="Base boot-args cmdline")
    ap.add_argument("--extra", default="", help="Extra boot-args appended to --common")
    ap.add_argument("--expect", action="append", default=[], help="Marker string that must exist in CI kernel segments")
    args = ap.parse_args()

    cmdline = args.cmdline if args.cmdline is not None else (
        f"{args.common} {args.extra}".strip() if args.extra else args.common
    )
    pack_boot(args.base, args.ci, args.out, cmdline, args.expect)


if __name__ == "__main__":
    main()
