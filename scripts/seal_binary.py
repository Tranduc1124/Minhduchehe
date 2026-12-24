#!/usr/bin/env python3
"""Post-link Mach-O __TEXT integrity sealer for arm64 / arm64e slices."""
import hashlib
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


def parse_slice_sections(buf: bytearray, slice_off: int, slice_size: int):
    magic = struct.unpack_from("<I", buf, slice_off)[0]
    if magic != MH_MAGIC_64:
        raise ValueError(f"Unsupported Mach-O magic 0x{magic:08x} at 0x{slice_off:x}")
    _, _, _, _, ncmds, sizeofcmds, _, _ = struct.unpack_from("<IIIIIIII", buf, slice_off)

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


def seal_slice(buf: bytearray, slice_off: int, slice_size: int, label: str):
    text_range, cstring_range, const_range, seal_sec_range = parse_slice_sections(buf, slice_off, slice_size)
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
    digest = h.digest()

    if seal_sec_range is not None:
        s_off, s_sz = seal_sec_range
        search_start, search_end = s_off, s_off + s_sz
    else:
        search_start, search_end = slice_off, slice_off + slice_size

    pos = buf.find(SEAL_MAGIC, search_start, search_end)
    if pos < 0:
        raise RuntimeError(f"[{label}] Seal marker not found in slice")

    # Layout: magic[16], sealed_flag[1], reserved[7], hash_xor[32]
    buf[pos + 16] = 0xA5
    for i in range(32):
        buf[pos + 24 + i] = digest[i] ^ ((0x6B + i * 0x1D) & 0xFF)

    print(
        f"[seal_binary] {label}: __text={t_sz}B __cstring={c_sz}B __const={k_sz}B "
        f"sha256={digest.hex()[:16]}... sealed@0x{pos - slice_off:x}"
    )


def main():
    if len(sys.argv) != 2:
        print(f"Usage: {sys.argv[0]} <mach-o-binary>", file=sys.stderr)
        sys.exit(2)

    path = sys.argv[1]
    with open(path, "rb") as f:
        buf = bytearray(f.read())

    be_magic = struct.unpack_from(">I", buf, 0)[0]
    if be_magic in (FAT_MAGIC, FAT_CIGAM):
        nfat = struct.unpack_from(">I", buf, 4)[0]
        for i in range(nfat):
            cputype, cpusubtype, off, size, _ = struct.unpack_from(">IIIII", buf, 8 + i * 20)
            label = f"slice[{i}](cpu=0x{cputype:x},sub=0x{cpusubtype & 0xff:x})"
            seal_slice(buf, off, size, label)
    else:
        seal_slice(buf, 0, len(buf), "thin")

    with open(path, "wb") as f:
        f.write(buf)


if __name__ == "__main__":
    main()
