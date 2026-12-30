#!/usr/bin/env python3
"""Post-link Mach-O & sealed integrity matrix generator for arm64 slices."""
import argparse
import hashlib
import hmac
import os
import secrets
import struct
import sys

FAT_MAGIC = 0xCAFEBABE
FAT_CIGAM = 0xBEBAFECA
MH_MAGIC_64 = 0xFEEDFACF
LC_SEGMENT_64 = 0x19

SEAL_MAGIC = bytes([
    0x9B, 0x4E, 0xA1, 0x2F, 0xC8, 0x73, 0x15, 0xE6,
    0x3A, 0x8D, 0x50, 0xF2, 0x61, 0x09, 0xB4, 0x7C,
])


def generate_matrix_blob(out_path: str, byte_len: int, key32: bytes) -> bytes:
    """Write byte_len incompressible keyed pseudorandom bytes and return SHA-256."""
    h = hashlib.sha256()
    with open(out_path, "wb") as f:
        remaining = byte_len
        counter = 0
        chunk_seed = hashlib.sha256(key32 + b":MD-MATRIX-V3:" + secrets.token_bytes(16)).digest()
        while remaining > 0:
            block_blocks = []
            # Expand in 64KB batches via SHAKE-256 (incompressible high-entropy stream)
            batch = min(remaining, 65536)
            data = hashlib.shake_256(chunk_seed + counter.to_bytes(8, "little")).digest(batch)
            f.write(data)
            h.update(data)
            remaining -= batch
            counter += 1
    return h.digest()


def parse_slice_sections(buf: bytearray, slice_off: int):
    magic = struct.unpack_from("<I", buf, slice_off)[0]
    if magic != MH_MAGIC_64:
        raise ValueError(f"Unsupported Mach-O magic 0x{magic:08x} at 0x{slice_off:x}")
    _, _, _, _, ncmds, _, _, _ = struct.unpack_from("<IIIIIIII", buf, slice_off)

    cmd_off = slice_off + 32
    text_range = None
    cstring_range = None
    const_range = None
    seal_sec_range = None

    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", buf, cmd_off)
        if cmd == LC_SEGMENT_64:
            segname = buf[cmd_off + 8 : cmd_off + 24].split(b"\x00", 1)[0].decode("ascii", "ignore")
            nsects = struct.unpack_from("<I", buf, cmd_off + 64)[0]
            sect_off = cmd_off + 72
            for _s in range(nsects):
                secname = buf[sect_off : sect_off + 16].split(b"\x00", 1)[0].decode("ascii", "ignore")
                _, size, file_off = struct.unpack_from("<QQI", buf, sect_off + 32)
                if segname == "__TEXT" and secname == "__text":
                    text_range = (slice_off + file_off, size)
                elif segname == "__TEXT" and secname == "__cstring":
                    cstring_range = (slice_off + file_off, size)
                elif segname == "__TEXT" and secname == "__const":
                    const_range = (slice_off + file_off, size)
                elif segname == "__DATA" and secname == "__mdseal":
                    seal_sec_range = (slice_off + file_off, size)
                sect_off += 80
        cmd_off += cmdsize

    return text_range, cstring_range, const_range, seal_sec_range


def seal_slice(
    buf: bytearray,
    slice_off: int,
    slice_size: int,
    label: str,
    seal_key: bytes,
    mat_digest: bytes,
    mat_size: int,
):
    text_range, cstring_range, const_range, seal_sec_range = parse_slice_sections(buf, slice_off)
    if text_range is None:
        raise RuntimeError(f"[{label}] Missing __TEXT,__text section")

    h = hashlib.sha256()
    t_off, t_sz = text_range
    h.update(buf[t_off : t_off + t_sz])
    c_sz = 0
    if cstring_range is not None:
        c_off, c_sz = cstring_range
        h.update(buf[c_off : c_off + c_sz])
    k_sz = 0
    if const_range is not None:
        k_off, k_sz = const_range
        h.update(buf[k_off : k_off + k_sz])
    text_digest = h.digest()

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
    auth_hmac = hmac.new(seal_key, text_digest + effective_mat, hashlib.sha256).digest()

    # struct MDBinarySealSlot layout (160 bytes total):
    #   magic[16]       @ 0
    #   sealedFlag[1]   @ 16
    #   flags[1]        @ 17
    #   reserved[6]     @ 18
    #   sealKeyXor[32]  @ 24
    #   textHashXor[32] @ 56
    #   matHashXor[32]  @ 88
    #   hmacTag[32]     @ 120
    #   matrixBytes[8]  @ 152
    buf[pos + 16] = 0xA5
    buf[pos + 17] = 0x01 if has_matrix else 0x00
    buf[pos + 18 : pos + 24] = b"\x00" * 6
    for i in range(32):
        buf[pos + 24 + i] = seal_key[i] ^ ((0x39 + i * 0x25) & 0xFF)
        buf[pos + 56 + i] = text_digest[i] ^ ((0x6B + i * 0x1D) & 0xFF)
        buf[pos + 88 + i] = effective_mat[i] ^ ((0x91 + i * 0x33) & 0xFF)
        buf[pos + 120 + i] = auth_hmac[i]
    struct.pack_into("<Q", buf, pos + 152, mat_size)

    print(
        f"[seal_binary] {label}: __text={t_sz}B __cstring={c_sz}B __const={k_sz}B "
        f"matrix={mat_size}B sha256={text_digest.hex()[:16]}... sealed@0x{pos - slice_off:x}"
    )


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", help="Path to Mach-O executable")
    parser.add_argument("--matrix-out", default="", help="Optional output path for sealed integrity matrix")
    parser.add_argument("--matrix-bytes", type=int, default=0, help="Size of matrix blob in bytes")
    args = parser.parse_args()

    seal_key = secrets.token_bytes(32)
    mat_digest = b"\x00" * 32
    mat_size = 0
    if args.matrix_out and args.matrix_bytes > 0:
        mat_size = args.matrix_bytes
        mat_digest = generate_matrix_blob(args.matrix_out, mat_size, seal_key)

    with open(args.binary, "rb") as f:
        buf = bytearray(f.read())

    be_magic = struct.unpack_from(">I", buf, 0)[0]
    if be_magic in (FAT_MAGIC, FAT_CIGAM):
        nfat = struct.unpack_from(">I", buf, 4)[0]
        for i in range(nfat):
            cputype, cpusubtype, off, size, _ = struct.unpack_from(">IIIII", buf, 8 + i * 20)
            label = f"slice[{i}](cpu=0x{cputype:x},sub=0x{cpusubtype & 0xff:x})"
            seal_slice(buf, off, size, label, seal_key, mat_digest, mat_size)
    else:
        seal_slice(buf, 0, len(buf), "thin", seal_key, mat_digest, mat_size)

    with open(args.binary, "wb") as f:
        f.write(buf)


if __name__ == "__main__":
    main()
