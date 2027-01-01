#!/usr/bin/env python3
"""Generate per-build split-masked HMAC, salt, and runtime token constants for MDShield."""
import hashlib
import json
import os
import secrets
import sys


def split_shard(secret: bytes, bias: int, step: int):
    a = secrets.token_bytes(len(secret))
    b = bytes(secret[i] ^ a[i] ^ ((bias + i * step) & 0xFF) for i in range(len(secret)))
    return a, b


def rand_odd_byte(low: int = 0x11, high: int = 0xFD) -> int:
    while True:
        v = secrets.randbelow(high - low + 1) + low
        if (v & 1) == 1 and v not in (0x00, 0xFF):
            return v


def rand_nonzero_flag() -> int:
    while True:
        v = secrets.randbelow(253) + 1
        if v not in (0x00, 0xA5, 0xFF):
            return v


def rand_u64() -> int:
    while True:
        v = secrets.randbits(64)
        if v != 0 and v != 0xFFFFFFFFFFFFFFFF:
            return v


def fmt_c_array(name: str, data: bytes) -> str:
    items = ", ".join(f"0x{b:02X}u" for b in data)
    return f"static const uint8_t {name}[{len(data)}] = {{ {items} }};"


def main():
    if len(sys.argv) != 2:
        print(f"Usage: {sys.argv[0]} <out-dir>", file=sys.stderr)
        sys.exit(2)

    out_dir = sys.argv[1]
    os.makedirs(out_dir, exist_ok=True)

    seal_key = secrets.token_bytes(32)
    build_salt = secrets.token_bytes(32)
    dyn_mask = hashlib.sha256(b"MD-V6-SEAL-MASK:" + seal_key + build_salt).digest()

    key_bias, key_step = rand_odd_byte(), rand_odd_byte()
    salt_bias, salt_step = rand_odd_byte(), rand_odd_byte()
    mask_bias, mask_step = rand_odd_byte(), rand_odd_byte()

    text_bias, text_step, text_rot = rand_odd_byte(), rand_odd_byte(), secrets.randbelow(31) + 1
    mat_bias, mat_step, mat_rot = rand_odd_byte(), rand_odd_byte(), secrets.randbelow(31) + 1
    lc_bias, lc_step, lc_rot = rand_odd_byte(), rand_odd_byte(), secrets.randbelow(31) + 1

    cap_part_a = rand_u64()
    cap_part_b = rand_u64()
    cap_mask_a = rand_u64()
    cap_mask_b = rand_u64()
    seal_flag = rand_nonzero_flag()
    arm_magic = rand_nonzero_flag()
    seal_magic = secrets.token_bytes(16)
    offsets_flag = rand_nonzero_flag()
    offsets_magic = secrets.token_bytes(16)
    shadow_seed = rand_u64()
    shadow_mask = rand_u64()

    sk_a, sk_b = split_shard(seal_key, key_bias, key_step)
    bs_a, bs_b = split_shard(build_salt, salt_bias, salt_step)
    dm_a, dm_b = split_shard(dyn_mask, mask_bias, mask_step)

    hdr_path = os.path.join(out_dir, "md_build_seal.h")
    json_path = os.path.join(out_dir, "md_build_seal.json")

    hdr = "\n".join([
        "#pragma once",
        "#include <stdint.h>",
        "#include <stddef.h>",
        "",
        f"#define MD_BUILD_CAP_PART_A 0x{cap_part_a:016X}ULL",
        f"#define MD_BUILD_CAP_PART_B 0x{cap_part_b:016X}ULL",
        f"#define MD_BUILD_MASK_A     0x{cap_mask_a:016X}ULL",
        f"#define MD_BUILD_MASK_B     0x{cap_mask_b:016X}ULL",
        f"#define MD_BUILD_SEAL_FLAG  0x{seal_flag:02X}u",
        f"#define MD_BUILD_ARM_MAGIC  0x{arm_magic:02X}u",
        f"#define MD_BUILD_OFFSETS_FLAG 0x{offsets_flag:02X}u",
        f"#define MD_BUILD_SHADOW_VAL 0x{shadow_seed:016X}ULL",
        f"#define MD_BUILD_SHADOW_MSK 0x{shadow_mask:016X}ULL",
        f"#define MD_BUILD_TEXT_ROT   {text_rot}u",
        f"#define MD_BUILD_TEXT_BIAS  0x{text_bias:02X}u",
        f"#define MD_BUILD_TEXT_STEP  0x{text_step:02X}u",
        f"#define MD_BUILD_MAT_ROT    {mat_rot}u",
        f"#define MD_BUILD_MAT_BIAS   0x{mat_bias:02X}u",
        f"#define MD_BUILD_MAT_STEP   0x{mat_step:02X}u",
        f"#define MD_BUILD_LC_ROT     {lc_rot}u",
        f"#define MD_BUILD_LC_BIAS    0x{lc_bias:02X}u",
        f"#define MD_BUILD_LC_STEP    0x{lc_step:02X}u",
        "#define MD_BUILD_SEAL_MAGIC_BYTES { " + ", ".join(f"0x{b:02X}u" for b in seal_magic) + " }",
        "#define MD_BUILD_OFFSETS_MAGIC_BYTES { " + ", ".join(f"0x{b:02X}u" for b in offsets_magic) + " }",
        "",
        fmt_c_array("kMDSealShardA", sk_a),
        fmt_c_array("kMDSealShardB", sk_b),
        fmt_c_array("kMDSaltShardA", bs_a),
        fmt_c_array("kMDSaltShardB", bs_b),
        fmt_c_array("kMDMaskShardA", dm_a),
        fmt_c_array("kMDMaskShardB", dm_b),
        "",
        "__attribute__((always_inline))",
        "static inline void MDReconstructBuildSealMaterial(uint8_t outKey[32], uint8_t outSalt[32], uint8_t outMask[32]) {",
        "    for (size_t i = 0; i < 32; i++) {",
        f"        outKey[i]  = (uint8_t)(kMDSealShardA[i] ^ kMDSealShardB[i] ^ ((0x{key_bias:02X}u + i * 0x{key_step:02X}u) & 0xFFu));",
        f"        outSalt[i] = (uint8_t)(kMDSaltShardA[i] ^ kMDSaltShardB[i] ^ ((0x{salt_bias:02X}u + i * 0x{salt_step:02X}u) & 0xFFu));",
        f"        outMask[i] = (uint8_t)(kMDMaskShardA[i] ^ kMDMaskShardB[i] ^ ((0x{mask_bias:02X}u + i * 0x{mask_step:02X}u) & 0xFFu));",
        "    }",
        "}",
        "",
    ])
    with open(hdr_path, "w", encoding="utf-8") as f:
        f.write(hdr)

    with open(json_path, "w", encoding="utf-8") as f:
        json.dump({
            "seal_key": seal_key.hex(),
            "build_salt": build_salt.hex(),
            "dyn_mask": dyn_mask.hex(),
            "seal_magic": seal_magic.hex(),
            "seal_flag": seal_flag,
            "arm_magic": arm_magic,
            "offsets_magic": offsets_magic.hex(),
            "offsets_flag": offsets_flag,
            "text_rot": text_rot,
            "text_bias": text_bias,
            "text_step": text_step,
            "mat_rot": mat_rot,
            "mat_bias": mat_bias,
            "mat_step": mat_step,
            "lc_rot": lc_rot,
            "lc_bias": lc_bias,
            "lc_step": lc_step,
        }, f)


if __name__ == "__main__":
    main()
