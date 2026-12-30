#!/usr/bin/env python3
"""Post-link Mach-O multi-section, load-command & bundle matrix sealer/verifier."""
import argparse
import glob
import hashlib
import hmac
import json
import os
import struct
import sys

FAT_MAGIC = 0xCAFEBABE
FAT_CIGAM = 0xBEBAFECA
MH_MAGIC_64 = 0xFEEDFACF
LC_SEGMENT_64 = 0x19
LC_UUID = 0x1B
LC_CODE_SIGNATURE = 0x1D

DYLIB_AND_RPATH_CMDS = {
    0x0C,              # LC_LOAD_DYLIB
    0x18 | 0x80000000, # LC_LOAD_WEAK_DYLIB
    0x1F | 0x80000000, # LC_REEXPORT_DYLIB
    0x20,              # LC_LAZY_LOAD_DYLIB
    0x23 | 0x80000000, # LC_LOAD_UPWARD_DYLIB
    0x1C | 0x80000000, # LC_RPATH
}

SEAL_MAGIC = bytes([
    0x9B, 0x4E, 0xA1, 0x2F, 0xC8, 0x73, 0x15, 0xE6,
    0x3A, 0x8D, 0x50, 0xF2, 0x61, 0x09, 0xB4, 0x7C,
])

IMMUTABLE_TEXT_SECTIONS = (
    "__text",
    "__cstring",
    "__const",
    "__ustring",
    "__objc_methname",
    "__objc_classname",
    "__objc_methtype",
)


def compute_bundle_matrix_digest(mat_path: str) -> tuple[bytes, int]:
    """Compute SHA-256 over the matrix data blob and sorted *.hwx templates."""
    if not os.path.isfile(mat_path):
        raise RuntimeError(f"Missing matrix blob: {mat_path}")
    h = hashlib.sha256()
    with open(mat_path, "rb") as f:
        data = f.read()
    h.update(data)

    app_dir = os.path.dirname(mat_path)
    for hwx_path in sorted(glob.glob(os.path.join(app_dir, "*.hwx"))):
        name = os.path.basename(hwx_path).encode("utf-8")
        h.update(name + b":")
        with open(hwx_path, "rb") as hf:
            h.update(hf.read())
    return h.digest(), len(data)


def generate_matrix_blob(out_path: str, byte_len: int, key32: bytes, salt32: bytes) -> bytes:
    """Write byte_len incompressible keyed pseudorandom bytes and return bundle digest."""
    with open(out_path, "wb") as f:
        remaining = byte_len
        counter = 0
        chunk_seed = hashlib.sha256(key32 + b":MD-MATRIX-V5:" + salt32).digest()
        while remaining > 0:
            batch = min(remaining, 65536)
            data = hashlib.shake_256(chunk_seed + counter.to_bytes(8, "little")).digest(batch)
            f.write(data)
            remaining -= batch
            counter += 1
    digest, _ = compute_bundle_matrix_digest(out_path)
    return digest


def parse_slice_and_lc_digest(buf: bytes | bytearray, slice_off: int, build_salt: bytes):
    magic, cputype, cpusubtype, filetype, ncmds, _, flags, _ = struct.unpack_from("<IIIIIIII", buf, slice_off)
    if magic != MH_MAGIC_64:
        raise ValueError(f"Unsupported Mach-O magic 0x{magic:08x} at 0x{slice_off:x}")

    cmd_off = slice_off + 32
    text_sections = {}
    seal_sec_range = None

    lc_h = hashlib.sha256()
    lc_h.update(build_salt)
    lc_h.update(struct.pack("<IIIII", magic, cputype, cpusubtype, filetype, flags))
    non_sig_cmds = 0
    load_dylib_cnt = 0

    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", buf, cmd_off)
        if cmdsize < 8:
            raise ValueError(f"Malformed load command size {cmdsize}")

        if cmd == LC_SEGMENT_64:
            seg_raw = buf[cmd_off + 8 : cmd_off + 24]
            segname = seg_raw.split(b"\x00", 1)[0].decode("ascii", "ignore")
            nsects = struct.unpack_from("<I", buf, cmd_off + 64)[0]
            sect_off = cmd_off + 72
            for _s in range(nsects):
                secname = buf[sect_off : sect_off + 16].split(b"\x00", 1)[0].decode("ascii", "ignore")
                _, size, file_off = struct.unpack_from("<QQI", buf, sect_off + 32)
                if segname == "__TEXT" and secname in IMMUTABLE_TEXT_SECTIONS:
                    text_sections[secname] = (slice_off + file_off, size)
                elif segname == "__DATA" and secname == "__mdseal":
                    seal_sec_range = (slice_off + file_off, size)
                sect_off += 80
            if segname != "__LINKEDIT":
                non_sig_cmds += 1
                lc_h.update(buf[cmd_off : cmd_off + cmdsize])
        elif cmd not in (LC_CODE_SIGNATURE, LC_UUID):
            non_sig_cmds += 1
            if cmd in DYLIB_AND_RPATH_CMDS:
                load_dylib_cnt += 1
            lc_h.update(buf[cmd_off : cmd_off + cmdsize])

        cmd_off += cmdsize

    lc_h.update(struct.pack("<II", non_sig_cmds, load_dylib_cnt))
    return text_sections, seal_sec_range, lc_h.digest(), non_sig_cmds, load_dylib_cnt


def compute_text_digest(buf: bytes | bytearray, text_sections: dict, build_salt: bytes):
    h = hashlib.sha256()
    h.update(build_salt)
    sizes_log = []
    for name in IMMUTABLE_TEXT_SECTIONS:
        if name in text_sections:
            off, sz = text_sections[name]
            if sz > 0:
                h.update(buf[off : off + sz])
            sizes_log.append(f"{name}={sz}B")
    return h.digest(), sizes_log


def xor_field(val: bytes, dyn_mask: bytes, rot: int, bias: int, step: int) -> bytes:
    return bytes(val[i] ^ dyn_mask[(i + rot) & 31] ^ ((bias + i * step) & 0xFF) for i in range(32))


def seal_or_verify_slice(
    buf: bytearray,
    slice_off: int,
    slice_size: int,
    label: str,
    meta: dict,
    mat_digest: bytes,
    mat_size: int,
    verify_only: bool,
):
    seal_key = bytes.fromhex(meta["seal_key"])
    build_salt = bytes.fromhex(meta["build_salt"])
    dyn_mask = bytes.fromhex(meta["dyn_mask"])

    text_sections, seal_sec_range, lc_digest, non_sig_cmds, dylib_cnt = parse_slice_and_lc_digest(
        buf, slice_off, build_salt
    )
    if "__text" not in text_sections:
        raise RuntimeError(f"[{label}] Missing __TEXT,__text section")

    text_digest, sizes_log = compute_text_digest(buf, text_sections, build_salt)

    if seal_sec_range is not None:
        s_off, s_sz = seal_sec_range
        search_start, search_end = s_off, s_off + s_sz
    else:
        search_start, search_end = slice_off, slice_off + slice_size

    pos = buf.find(SEAL_MAGIC, search_start, search_end)
    if pos < 0:
        raise RuntimeError(f"[{label}] Seal marker not found in slice")

    has_matrix = mat_size > 0
    effective_mat = mat_digest if has_matrix else (b"\x00" * 32)
    msg = build_salt + lc_digest + text_digest + effective_mat
    auth_hmac = hmac.new(seal_key, msg, hashlib.sha256).digest()

    exp_text_xor = xor_field(text_digest, dyn_mask, meta["text_rot"], meta["text_bias"], meta["text_step"])
    exp_mat_xor = xor_field(effective_mat, dyn_mask, meta["mat_rot"], meta["mat_bias"], meta["mat_step"])
    exp_lc_xor = xor_field(lc_digest, dyn_mask, meta["lc_rot"], meta["lc_bias"], meta["lc_step"])
    exp_flag = meta["seal_flag"] & 0xFF
    exp_flags_field = (0x01 if has_matrix else 0x00) | 0x02

    # struct MDBinarySealSlot layout (160 bytes total):
    #   magic[16]       @ 0
    #   sealedFlag[1]   @ 16
    #   flags[1]        @ 17
    #   reserved[6]     @ 18
    #   textHashXor[32] @ 24
    #   matHashXor[32]  @ 56
    #   lcHashXor[32]   @ 88
    #   hmacTag[32]     @ 120
    #   matrixBytes[8]  @ 152
    if verify_only:
        got_flag = buf[pos + 16]
        got_flags_field = buf[pos + 17]
        got_text_xor = bytes(buf[pos + 24 : pos + 56])
        got_mat_xor = bytes(buf[pos + 56 : pos + 88])
        got_lc_xor = bytes(buf[pos + 88 : pos + 120])
        got_hmac = bytes(buf[pos + 120 : pos + 152])
        got_mat_sz = struct.unpack_from("<Q", buf, pos + 152)[0]
        if (
            got_flag != exp_flag
            or got_flags_field != exp_flags_field
            or got_text_xor != exp_text_xor
            or got_mat_xor != exp_mat_xor
            or got_lc_xor != exp_lc_xor
            or got_hmac != auth_hmac
            or got_mat_sz != mat_size
        ):
            raise RuntimeError(
                f"[{label}] SEAL VERIFY FAILED (flag={got_flag:#x}/{exp_flag:#x}, "
                f"lc_ok={got_lc_xor == exp_lc_xor}, text_ok={got_text_xor == exp_text_xor}, "
                f"mat_ok={got_mat_xor == exp_mat_xor}, hmac_ok={got_hmac == auth_hmac})"
            )
        print(
            f"[seal_binary] VERIFY_OK {label}: nonSigCmds={non_sig_cmds} dylibs={dylib_cnt} "
            f"sections={len(sizes_log)} mat={mat_size}B lc={lc_digest.hex()[:12]}"
        )
        return

    buf[pos + 16] = exp_flag
    buf[pos + 17] = exp_flags_field
    buf[pos + 18 : pos + 24] = b"\x00" * 6
    buf[pos + 24 : pos + 56] = exp_text_xor
    buf[pos + 56 : pos + 88] = exp_mat_xor
    buf[pos + 88 : pos + 120] = exp_lc_xor
    buf[pos + 120 : pos + 152] = auth_hmac
    struct.pack_into("<Q", buf, pos + 152, mat_size)

    print(
        f"[seal_binary] {label}: {' '.join(sizes_log[:3])} (+{max(0, len(sizes_log) - 3)} sects) "
        f"cmds={non_sig_cmds}(libs={dylib_cnt}) matrix={mat_size}B sha256={text_digest.hex()[:16]}... "
        f"sealed@0x{pos - slice_off:x}"
    )


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", help="Path to Mach-O executable")
    parser.add_argument("--seal-json", required=True, help="Path to build-time md_build_seal.json")
    parser.add_argument("--matrix-out", default="", help="Output or verified path for sealed matrix blob")
    parser.add_argument("--matrix-bytes", type=int, default=0, help="Size of matrix blob to generate")
    parser.add_argument("--verify", action="store_true", help="Verify existing seal & matrix instead of writing")
    args = parser.parse_args()

    with open(args.seal_json, "r", encoding="utf-8") as f:
        meta = json.load(f)
    seal_key = bytes.fromhex(meta["seal_key"])
    build_salt = bytes.fromhex(meta["build_salt"])

    mat_digest = b"\x00" * 32
    mat_size = 0
    if args.verify:
        if args.matrix_out:
            mat_digest, mat_size = compute_bundle_matrix_digest(args.matrix_out)
    elif args.matrix_out and args.matrix_bytes > 0:
        mat_size = args.matrix_bytes
        mat_digest = generate_matrix_blob(args.matrix_out, mat_size, seal_key, build_salt)

    with open(args.binary, "rb") as f:
        buf = bytearray(f.read())

    be_magic = struct.unpack_from(">I", buf, 0)[0]
    if be_magic in (FAT_MAGIC, FAT_CIGAM):
        nfat = struct.unpack_from(">I", buf, 4)[0]
        for i in range(nfat):
            cputype, cpusubtype, off, size, _ = struct.unpack_from(">IIIII", buf, 8 + i * 20)
            label = f"slice[{i}](cpu=0x{cputype:x},sub=0x{cpusubtype & 0xff:x})"
            seal_or_verify_slice(buf, off, size, label, meta, mat_digest, mat_size, args.verify)
    else:
        seal_or_verify_slice(buf, 0, len(buf), "thin", meta, mat_digest, mat_size, args.verify)

    if not args.verify:
        with open(args.binary, "wb") as f:
            f.write(buf)


if __name__ == "__main__":
    main()
