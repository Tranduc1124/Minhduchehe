#!/usr/bin/env python3
"""Generate per-build split-masked HMAC & salt shards for MDShield."""
import hashlib
import json
import os
import secrets
import sys


def split_shard(secret: bytes, bias: int, step: int):
    a = secrets.token_bytes(len(secret))
    b = bytes(secret[i] ^ a[i] ^ ((bias + i * step) & 0xFF) for i in range(len(secret)))
    return a, b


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
    dyn_mask = hashlib.sha256(b"MD-V5-SEAL-MASK:" + seal_key + build_salt).digest()

    sk_a, sk_b = split_shard(seal_key, 0x43, 0x1F)
    bs_a, bs_b = split_shard(build_salt, 0xA7, 0x2D)
    dm_a, dm_b = split_shard(dyn_mask, 0x19, 0x37)

    hdr_path = os.path.join(out_dir, "md_build_seal.h")
    json_path = os.path.join(out_dir, "md_build_seal.json")

    hdr = "\n".join([
        "#pragma once",
        "#include <stdint.h>",
        "#include <stddef.h>",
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
        "        outKey[i]  = (uint8_t)(kMDSealShardA[i] ^ kMDSealShardB[i] ^ ((0x43u + i * 0x1Fu) & 0xFFu));",
        "        outSalt[i] = (uint8_t)(kMDSaltShardA[i] ^ kMDSaltShardB[i] ^ ((0xA7u + i * 0x2Du) & 0xFFu));",
        "        outMask[i] = (uint8_t)(kMDMaskShardA[i] ^ kMDMaskShardB[i] ^ ((0x19u + i * 0x37u) & 0xFFu));",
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
        }, f)


if __name__ == "__main__":
    main()
