#!/usr/bin/env python3
"""Prepare a versioned arm64e (0x80000002) copy of a fat static archive for Xcode ld-prime."""
import os
import struct
import sys

FAT_MAGIC = 0xCAFEBABE
CPU_TYPE_ARM64 = 0x0100000C
CPU_SUBTYPE_ARM64E_V1 = 0x80000002
MH_MAGIC_64 = 0xFEEDFACF


def patch_archive(src_path: str, dst_path: str) -> None:
    with open(src_path, "rb") as f:
        data = bytearray(f.read())

    if len(data) < 8:
        raise RuntimeError(f"Archive too small: {src_path}")

    magic, nfat = struct.unpack_from(">II", data, 0)
    if magic != FAT_MAGIC:
        raise RuntimeError(f"Expected fat archive magic in {src_path}, got {hex(magic)}")

    patched_objs = 0
    patched_slices = 0
    for i in range(nfat):
        arch_off = 8 + i * 20
        ct, cst, off, sz, align = struct.unpack_from(">IIIII", data, arch_off)
        if ct != CPU_TYPE_ARM64 or (cst & 0xFF) != 2:
            continue

        if cst != CPU_SUBTYPE_ARM64E_V1:
            struct.pack_into(">I", data, arch_off + 4, CPU_SUBTYPE_ARM64E_V1)
        patched_slices += 1

        slice_end = off + sz
        if data[off:off + 8] != b"!<arch>\n":
            raise RuntimeError(f"Slice {i} is not an ar archive")

        pos = off + 8
        while pos + 60 <= slice_end:
            hdr = bytes(data[pos:pos + 60])
            name = hdr[:16].decode("latin1").strip()
            msize = int(hdr[48:58].decode("latin1").strip())
            body_start = pos + 60
            obj_start = body_start
            if name.startswith("#1/"):
                nlen = int(name[3:])
                obj_start = body_start + nlen

            if obj_start + 12 <= body_start + msize:
                m, octype, ocst = struct.unpack_from("<III", data, obj_start)
                if m == MH_MAGIC_64 and octype == CPU_TYPE_ARM64 and (ocst & 0xFF) == 2:
                    if ocst != CPU_SUBTYPE_ARM64E_V1:
                        struct.pack_into("<I", data, obj_start + 8, CPU_SUBTYPE_ARM64E_V1)
                    patched_objs += 1

            pos = body_start + msize + (msize & 1)

    os.makedirs(os.path.dirname(os.path.abspath(dst_path)), exist_ok=True)
    tmp_path = dst_path + ".tmp"
    with open(tmp_path, "wb") as f:
        f.write(data)
    os.replace(tmp_path, dst_path)
    print(f"[prep_arm64e_lib] slices={patched_slices} objs={patched_objs} -> {dst_path}")


if __name__ == "__main__":
    if len(sys.argv) != 3:
        print("usage: prep_arm64e_lib.py <src.a> <dst.a>", file=sys.stderr)
        sys.exit(2)
    patch_archive(sys.argv[1], sys.argv[2])
