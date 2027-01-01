#!/usr/bin/env python3
"""Post-link Mach-O multi-section, signing-invariant LC & bundle matrix sealer/verifier."""
import argparse
import glob
import hashlib
import hmac
import json
import os
import plistlib
import secrets
import struct
import sys

SDK_CORE_SEAL_MAGIC = bytes([
    0x9D, 0x41, 0xE7, 0x2B, 0x84, 0x16, 0xC3, 0x5A,
    0xF1, 0x38, 0x6D, 0xA9, 0x0E, 0x74, 0xBD, 0x23,
])
SDK_CORE_SEAL_ARMED = 0xA7

FAT_MAGIC = 0xCAFEBABE
FAT_CIGAM = 0xBEBAFECA
MH_MAGIC_64 = 0xFEEDFACF
LC_SEGMENT_64 = 0x19
LC_LOAD_DYLINKER = 0x0E
LC_MAIN = 0x80000028
LC_DYLD_CHAINED_FIXUPS = 0x80000034

DYLD_CHAINED_PTR_ARM64E = 1
DYLD_CHAINED_PTR_64 = 2
DYLD_CHAINED_PTR_64_OFFSET = 6
DYLD_CHAINED_PTR_ARM64E_USERLAND = 7
DYLD_CHAINED_PTR_ARM64E_USERLAND24 = 12

DYLIB_AND_RPATH_CMDS = {
    0x0C,              # LC_LOAD_DYLIB
    0x18 | 0x80000000, # LC_LOAD_WEAK_DYLIB
    0x1F | 0x80000000, # LC_REEXPORT_DYLIB
    0x20,              # LC_LAZY_LOAD_DYLIB
    0x23 | 0x80000000, # LC_LOAD_UPWARD_DYLIB
    0x1C | 0x80000000, # LC_RPATH
}

IMMUTABLE_TEXT_SECTIONS = (
    "__text",
    "__tscore",
    "__cstring",
    "__const",
    "__ustring",
    "__objc_methname",
    "__objc_classname",
    "__objc_methtype",
    "__objc_methlist",
)

# Selectors intentionally wrapped by TserverCallbackBridge at runtime: must NEVER be watched.
FORBIDDEN_SWIZZLED_SELECTORS = {
    "application:didFinishLaunchingWithOptions:",
    "application:openURL:options:",
    "application:openURL:sourceApplication:annotation:",
    "application:handleOpenURL:",
    "scene:openURLContexts:",
    "scene:willConnectToSession:options:",
}

# Must stay in sync with MDLicenseManager.mm MDShieldProtectHostMethod registrations.
WATCHED_OBJC_METHODS = [
    ("MDLicenseManager", "ensureConfigured"),
    ("MDLicenseManager", "isAuthorized"),
    ("MDLicenseManager", "refreshMetadataFromSDK"),
    ("MDLicenseManager", "clearAuthorizationState"),
    ("MDLicenseManager", "maskedCurrentKey"),
    ("MDLicenseManager", "remainingDisplayString"),
    ("MDLicenseManager", "startWithAuthorizedHandler:revokedHandler:"),
    ("MainApplicationDelegate", "applicationDidBecomeActive:"),
    ("MainApplicationDelegate", "showMainTabsAnimated:"),
    ("MainApplicationDelegate", "showGateBackdrop"),
    ("MainApplicationDelegate", "buildMainTabController"),
    ("GameViewController", "viewWillAppear:"),
    ("GameViewController", "actionTapped"),
    ("GameViewController", "presentBootLogAndStart"),
    ("GameViewController", "startHUDForRequest:"),
    ("ESP_View", "updateFrame"),
    ("ESP_View", "renderESPWithBuffers:viewWidth:viewHeight:matrixVpWidth:matrixVpHeight:screenCenter:"),
    ("ESPAimViewController", "toggleChangedForKey:isOn:"),
    ("SettingsViewController", "viewWillAppear:"),
    ("SettingsViewController", "stopESP"),
    ("SettingsViewController", "contact"),
    ("LaunchOptionsViewController", "switchChanged:"),
    ("ModMenuViewController", "viewDidLoad"),
    ("ModMenuViewController", "switchChanged:"),
    ("TserverPinning", "URLSession:didReceiveChallenge:completionHandler:"),
    ("TserverAuth", "activateKey:sessionToken:completion:"),
    ("TserverAuth", "bootstrapWithCompletion:"),
    ("TserverAuth", "verifyWithCompletion:"),
    ("TserverCrypto", "verifyResponse:apiSecret:requiredSignatureScope:"),
    ("TserverCrypto", "decryptTransportEnvelopeV3:rawKey:sessionId:direction:method:path:nonce:statusCode:"),
    ("TserverGateUI", "completeValidResult:"),
    ("TserverGateUI", "isValidStatus:"),
    ("TserverFridaGuard", "enforceAndTerminateIfPresent"),
]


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
        chunk_seed = hashlib.sha256(key32 + b":MD-MATRIX-V6:" + salt32).digest()
        while remaining > 0:
            batch = min(remaining, 65536)
            data = hashlib.shake_256(chunk_seed + counter.to_bytes(8, "little")).digest(batch)
            f.write(data)
            remaining -= batch
            counter += 1
    digest, _ = compute_bundle_matrix_digest(out_path)
    return digest


def parse_slice_and_lc_digest(buf: bytes | bytearray, slice_off: int, build_salt: bytes):
    magic, cputype, cpusubtype, filetype, ncmds, _, _, _ = struct.unpack_from("<IIIIIIII", buf, slice_off)
    if magic != MH_MAGIC_64:
        raise ValueError(f"Unsupported Mach-O magic 0x{magic:08x} at 0x{slice_off:x}")

    cmd_off = slice_off + 32
    text_sections = {}
    segments = {}
    all_sections = {}
    seal_sec_range = None

    # Signer-invariant core execution geometry digest:
    # Hashes only (magic, cputype, filetype), (__PAGEZERO & __TEXT vmaddr/vmsize/maxprot/initprot/nsects),
    # and LC_MAIN.entryoff so third-party IPA signers (ESign, KSign, GBox, Scarlet, Feather, Sideloadly,
    # AltStore, zsign) can freely add LC_RPATH / sideload helper LC_LOAD_DYLIB / re-sign __LINKEDIT
    # without false-positive launch crashes, while __TEXT layout or entryoff tampering still fails closed.
    lc_h = hashlib.sha256()
    lc_h.update(build_salt)
    lc_h.update(struct.pack("<III", magic, cputype, filetype))
    seg_cnt = 0
    meta_cnt = 0
    load_dylib_cnt = 0

    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", buf, cmd_off)
        if cmdsize < 8:
            raise ValueError(f"Malformed load command size {cmdsize}")

        if cmd == LC_SEGMENT_64 and cmdsize >= 72:
            seg_raw = buf[cmd_off + 8 : cmd_off + 24]
            segname = seg_raw.split(b"\x00", 1)[0].decode("ascii", "ignore")
            vmaddr, vmsize, fileoff, filesize = struct.unpack_from("<QQQQ", buf, cmd_off + 24)
            segments[segname] = (vmaddr, vmsize, slice_off + fileoff, filesize)
            nsects = struct.unpack_from("<I", buf, cmd_off + 64)[0]
            sect_off = cmd_off + 72
            for _s in range(nsects):
                secname = buf[sect_off : sect_off + 16].split(b"\x00", 1)[0].decode("ascii", "ignore")
                addr, size, file_off = struct.unpack_from("<QQI", buf, sect_off + 32)
                all_sections[(segname, secname)] = (addr, size, slice_off + file_off)
                if segname == "__TEXT" and secname in IMMUTABLE_TEXT_SECTIONS:
                    text_sections[secname] = (slice_off + file_off, size)
                elif segname == "__DATA" and secname == "__data":
                    seal_sec_range = (slice_off + file_off, size)
                sect_off += 80
            if segname in ("__PAGEZERO", "__TEXT"):
                seg_cnt += 1
                lc_h.update(buf[cmd_off + 8 : cmd_off + 40])
                lc_h.update(buf[cmd_off + 56 : cmd_off + 68])
        elif cmd == LC_MAIN and cmdsize >= 24:
            meta_cnt += 1
            lc_h.update(buf[cmd_off + 8 : cmd_off + 16])
        elif cmd in DYLIB_AND_RPATH_CMDS:
            load_dylib_cnt += 1

        cmd_off += cmdsize

    lc_h.update(struct.pack("<II", seg_cnt, meta_cnt))
    return text_sections, seal_sec_range, lc_h.digest(), seg_cnt, meta_cnt, load_dylib_cnt, segments, all_sections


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


def arm64_prologue_check(buf: bytes | bytearray, foff: int, fn_va: int, text_start: int, text_end: int) -> tuple[bool, str]:
    """Mirror MDShield MDFunctionPrologueOK 8-instruction ARM64 prologue verifier."""
    if foff is None or foff + 16 > len(buf):
        return False, "BAD_VA"
    if fn_va < text_start or fn_va + 16 > text_end:
        return False, "OUT_OF_TEXT"

    def is_ret(w: int) -> bool:
        return ((w & 0xFFFFFC1F) == 0xD65F0000) or w in (0xD65F0BFF, 0xD65F0FFF)

    def is_cond(w: int) -> bool:
        if (w & 0xFF000010) == 0x54000000:
            return (w & 0x0F) < 0x0E
        if (w & 0x7E000000) == 0x34000000:
            return (w & 0x1F) != 31
        if (w & 0x7E000000) == 0x36000000:
            return (w & 0x1F) != 31
        return False

    def is_frame_commit(w: int) -> bool:
        return (
            (w & 0xFF8003FF) == 0xD10003FF
            or (w & 0xFFC003E0) == 0xA98003E0
            or (w & 0xFFC003E0) == 0x6D8003E0
            or (w & 0xFFC07FFF) == 0xA9007BFD
            or (w & 0xFFC003FF) == 0x910003FD
        )

    def match_uncond_ind(w: int):
        if (w & 0xFFFFFC1F) in (0xD61F0000, 0xD61F081F, 0xD61F0C1F):
            return (w >> 5) & 0x1F
        if (w & 0xFFFFFC00) in (0xD71F0800, 0xD71F0C00):
            return (w >> 5) & 0x1F
        return None

    def match_any_ind(w: int):
        r = match_uncond_ind(w)
        if r is not None:
            return r
        if (w & 0xFFFFFC1F) in (0xD63F0000, 0xD63F081F, 0xD63F0C1F):
            return (w >> 5) & 0x1F
        if (w & 0xFFFFFC00) in (0xD73F0800, 0xD73F0C00):
            return (w >> 5) & 0x1F
        return None

    avail = min(32, text_end - fn_va, len(buf) - foff)
    raw_insns = avail // 4
    if raw_insns < 3:
        return False, "TOO_SHORT"
    w = list(struct.unpack_from(f"<{raw_insns}I", buf, foff))

    if is_ret(w[0]):
        return False, "RET_AT_0"
    if is_ret(w[1]) and ((w[0] & 0xFFE0001F) in (0x52800000, 0xD2800000, 0x12800000)):
        return False, "MOV_RET"
    if (w[0] & 0xFC000000) == 0x14000000:
        return False, "B_AT_0"
    if w[0] == 0xD503201F and (is_ret(w[1]) or is_ret(w[2])):
        return False, "NOP_RET"

    def is_mov_imm_w0_x0(op: int) -> bool:
        return (
            (op & 0xFFE0001F) in (0x52800000, 0xD2800000, 0x12800000, 0x92800000)
            or op in (0x2A1F03E0, 0xAA1F03E0)
        )

    eff = raw_insns
    seen_cond_pre = False
    last_bl_idx = -1
    for k in range(raw_insns):
        op = w[k]
        if is_ret(op):
            if not seen_cond_pre and k > 0:
                if (k - 1) > last_bl_idx and is_mov_imm_w0_x0(w[k - 1]):
                    return False, f"CONST_RET_STUB@{k}"
                if (
                    (k - 2) > last_bl_idx
                    and is_mov_imm_w0_x0(w[k - 2])
                    and ((w[k - 1] & 0xFFC07FFF) in (0xA8C07BFD, 0xA9407BFD))
                ):
                    return False, f"CAVE_CONST_RET_STUB@{k}"
            eff = k
            break
        if match_uncond_ind(op) is not None:
            eff = k + 1
            break
        is_b = (op & 0xFC000000) == 0x14000000
        is_bl = (op & 0xFC000000) == 0x94000000
        if is_bl:
            last_bl_idx = k
        if is_b or is_bl:
            imm26 = op & 0x03FFFFFF
            swords = (imm26 - 0x04000000) if (imm26 & 0x02000000) else imm26
            tgt = fn_va + k * 4 + swords * 4
            if tgt < text_start or tgt >= text_end:
                return False, f"BRANCH_OOB@{k}"
            if is_b and (tgt < fn_va or tgt >= fn_va + raw_insns * 4):
                eff = k + 1
                break
        if not seen_cond_pre:
            if (op & 0xFFE0001F) in (0xD4200000, 0xD4400000) or (op & 0xFFFF0000) == 0:
                return False, f"TRAP@{k}"
        if is_cond(op):
            seen_cond_pre = True

    seen_cond = False
    frame_committed = False
    for k in range(eff):
        w0 = w[k]
        if (w0 & 0xFF000000) == 0x58000000:
            treg = w0 & 0x1F
            if treg < 31:
                for step in range(1, min(4, eff - k)):
                    wk = w[k + step]
                    if match_any_ind(wk) == treg:
                        return False, f"LDR_IND@{k}"
                    if (wk & 0xFFE0FFE0) == 0xAA0003E0:
                        rm = (wk >> 16) & 0x1F
                        rd = wk & 0x1F
                        if rm == treg and rd < 31:
                            treg = rd
        if not frame_committed and not seen_cond and (w0 & 0x9F000000) == 0x90000000:
            areg = w0 & 0x1F
            if areg < 31:
                for d1 in range(1, min(3, eff - k)):
                    w1 = w[k + d1]
                    if is_cond(w1) or is_frame_commit(w1):
                        break
                    is_add = (w1 & 0xFFC00000) == 0x91000000 and ((w1 >> 5) & 0x1F) == areg
                    is_ldr = (w1 & 0xFFC00000) == 0xF9400000 and ((w1 >> 5) & 0x1F) == areg
                    if is_add or is_ldr:
                        mreg = w1 & 0x1F
                        if mreg < 31:
                            for d2 in range(1, min(3, eff - k - d1)):
                                w2 = w[k + d1 + d2]
                                if is_cond(w2) or is_frame_commit(w2):
                                    break
                                if match_uncond_ind(w2) == mreg:
                                    return False, f"ADRP_IND@{k}"
        if is_cond(w0):
            seen_cond = True
        if is_frame_commit(w0):
            frame_committed = True
    return True, "OK"


def detect_chained_ptr_format(buf: bytes | bytearray, slice_off: int) -> int:
    """Return dyld_chained_ptr format if LC_DYLD_CHAINED_FIXUPS is present, else 0."""
    ncmds = struct.unpack_from("<I", buf, slice_off + 16)[0]
    cmd_off = slice_off + 32
    fixups_dataoff = None
    for _ in range(ncmds):
        cmd, cmdsize = struct.unpack_from("<II", buf, cmd_off)
        if cmd == LC_DYLD_CHAINED_FIXUPS:
            fixups_dataoff = struct.unpack_from("<I", buf, cmd_off + 8)[0]
            break
        cmd_off += cmdsize
    if fixups_dataoff is None:
        return 0
    hdr_off = slice_off + fixups_dataoff
    starts_offset = struct.unpack_from("<I", buf, hdr_off + 4)[0]
    starts_img_off = hdr_off + starts_offset
    seg_count = struct.unpack_from("<I", buf, starts_img_off)[0]
    for i in range(seg_count):
        seg_info_rel = struct.unpack_from("<I", buf, starts_img_off + 4 + i * 4)[0]
        if seg_info_rel != 0:
            seg_info_off = starts_img_off + seg_info_rel
            # dyld_chained_starts_in_segment: size(4), page_size(2), pointer_format(2), ...
            return struct.unpack_from("<H", buf, seg_info_off + 6)[0]
    return DYLD_CHAINED_PTR_64_OFFSET


def decode_macho_ptr(raw: int, t_vm: int, ptr_fmt: int) -> int:
    """Decode on-disk pointer (supports legacy raw VA and dyld4 chained fixup rebases)."""
    if raw == 0:
        return 0
    if ptr_fmt == DYLD_CHAINED_PTR_64_OFFSET:
        if (raw >> 63) & 1:
            return 0  # external bind
        return t_vm + (raw & 0xFFFFFFFFF)
    if ptr_fmt == DYLD_CHAINED_PTR_64:
        if (raw >> 63) & 1:
            return 0
        return raw & 0xFFFFFFFFF
    if ptr_fmt in (DYLD_CHAINED_PTR_ARM64E, DYLD_CHAINED_PTR_ARM64E_USERLAND, DYLD_CHAINED_PTR_ARM64E_USERLAND24):
        is_auth = (raw >> 63) & 1
        is_bind = (raw >> 62) & 1
        if is_bind:
            return 0
        if is_auth:
            return t_vm + (raw & 0xFFFFFFFF)
        target = raw & 0x7FFFFFFFFFF
        if ptr_fmt in (DYLD_CHAINED_PTR_ARM64E_USERLAND, DYLD_CHAINED_PTR_ARM64E_USERLAND24):
            return t_vm + target
        return target
    # Legacy non-chained VA (or fallback if low-offset without __TEXT base)
    va = raw & 0x0000007FFFFFFFFF
    if 0 < va < t_vm:
        return t_vm + va
    return va



def _resolve_obfuscated_watch_pair(cls_name: str, sel_name: str) -> tuple[str, str]:
    map_path = os.path.join(os.path.dirname(os.path.abspath(__file__)), "objc_obf_map.json")
    if not os.path.isfile(map_path):
        return cls_name, sel_name
    with open(map_path, "r", encoding="utf-8") as mf:
        mp = json.load(mf).get("combined", {})
    ocls = mp.get(cls_name, cls_name)
    if ":" not in sel_name:
        osel = mp.get(sel_name, sel_name)
    else:
        parts = sel_name.split(":")
        osel = ":".join(mp.get(p, p) for p in parts[:-1]) + ":"
    return ocls, osel


def verify_watched_objc_methods(buf: bytes | bytearray, slice_off: int, segments: dict, all_sections: dict, label: str):
    """Build-time gate ensuring every watched ObjC method exists, is non-swizzled, and passes prologue checks."""
    if "__TEXT" not in segments:
        raise RuntimeError(f"[{label}] Missing __TEXT segment")
    t_vm, t_vs, _, _ = segments["__TEXT"]
    t_start, t_end = t_vm, t_vm + t_vs
    ptr_fmt = detect_chained_ptr_format(buf, slice_off)

    def va_to_foff(va: int):
        va &= 0x0000007FFFFFFFFF
        for segname, (vm, vs, foff, fs) in segments.items():
            if segname == "__PAGEZERO" or fs == 0:
                continue
            if vm <= va < vm + vs:
                return foff + (va - vm)
        return None

    def read_cstr(va: int):
        foff = va_to_foff(va)
        if foff is None:
            return None
        end = buf.find(b"\x00", foff)
        return buf[foff:end].decode("utf-8", "replace") if end >= 0 else None

    def parse_ml(ml_va: int):
        res = {}
        if not ml_va:
            return res
        foff = va_to_foff(ml_va)
        if foff is None:
            return res
        entsize_flags, count = struct.unpack_from("<II", buf, foff)
        is_small = (entsize_flags & 0x80000000) != 0
        entsize = entsize_flags & 0xFFFF
        off = foff + 8
        cur_va = (ml_va & 0x0000007FFFFFFFFF) + 8
        for _ in range(count):
            if is_small:
                nrel, _, irel = struct.unpack_from("<iii", buf, off)
                nfoff = va_to_foff(cur_va + nrel)
                if nfoff is not None:
                    raw_sel = struct.unpack_from("<Q", buf, nfoff)[0]
                    sname = read_cstr(decode_macho_ptr(raw_sel, t_vm, ptr_fmt))
                else:
                    sname = None
                imp = (cur_va + 8) + irel
                if sname:
                    res[sname] = imp
            else:
                raw_n, _, raw_i = struct.unpack_from("<QQQ", buf, off)
                sname = read_cstr(decode_macho_ptr(raw_n, t_vm, ptr_fmt))
                imp = decode_macho_ptr(raw_i, t_vm, ptr_fmt)
                if sname and imp:
                    res[sname] = imp
            off += entsize
            cur_va += entsize
        return res

    objc_classes = {}
    for seg in ("__DATA_CONST", "__DATA"):
        if (seg, "__objc_classlist") in all_sections:
            _, sz, foff = all_sections[(seg, "__objc_classlist")]
            for i in range(sz // 8):
                raw_cva = struct.unpack_from("<Q", buf, foff + i * 8)[0]
                cva = decode_macho_ptr(raw_cva, t_vm, ptr_fmt)
                cfoff = va_to_foff(cva)
                if cfoff is None:
                    continue
                raw_isa, _, _, _, raw_bits = struct.unpack_from("<QQQQQ", buf, cfoff)
                ro_va = decode_macho_ptr(raw_bits, t_vm, ptr_fmt) & ~7
                ro_foff = va_to_foff(ro_va)
                if ro_foff is None:
                    continue
                raw_name = struct.unpack_from("<Q", buf, ro_foff + 24)[0]
                raw_bm = struct.unpack_from("<Q", buf, ro_foff + 32)[0]
                cname = read_cstr(decode_macho_ptr(raw_name, t_vm, ptr_fmt))
                im = parse_ml(decode_macho_ptr(raw_bm, t_vm, ptr_fmt))
                cm = {}
                isa_va = decode_macho_ptr(raw_isa, t_vm, ptr_fmt)
                mfoff = va_to_foff(isa_va)
                if mfoff is not None:
                    m_raw_bits = struct.unpack_from("<Q", buf, mfoff + 32)[0]
                    mro_va = decode_macho_ptr(m_raw_bits, t_vm, ptr_fmt) & ~7
                    mro_foff = va_to_foff(mro_va)
                    if mro_foff is not None:
                        m_raw_bm = struct.unpack_from("<Q", buf, mro_foff + 32)[0]
                        cm = parse_ml(decode_macho_ptr(m_raw_bm, t_vm, ptr_fmt))
                if cname:
                    objc_classes[cname] = (im, cm)

    for raw_cname, raw_sel in WATCHED_OBJC_METHODS:
        if raw_sel in FORBIDDEN_SWIZZLED_SELECTORS:
            raise RuntimeError(f"[{label}] Forbidden callback-bridge selector in watch list: {raw_cname}.{raw_sel}")
        cname, sel = _resolve_obfuscated_watch_pair(raw_cname, raw_sel)
        if sel in FORBIDDEN_SWIZZLED_SELECTORS:
            raise RuntimeError(f"[{label}] Forbidden callback-bridge selector in watch list: {cname}.{sel}")
        if cname not in objc_classes:
            raise RuntimeError(f"[{label}] Missing watched ObjC class: {cname}")
        im, cm = objc_classes[cname]
        imp = im.get(sel) or cm.get(sel)
        if imp is None:
            raise RuntimeError(f"[{label}] Missing watched ObjC selector: {cname}.{sel}")
        foff = va_to_foff(imp)
        ok, reason = arm64_prologue_check(buf, foff, imp, t_start, t_end)
        if not ok:
            raise RuntimeError(f"[{label}] Watched ObjC prologue check FAILED for {cname}.{sel} @ 0x{imp:x}: {reason}")

    print(f"[seal_binary] WATCH_GATE_OK {label}: {len(WATCHED_OBJC_METHODS)}/{len(WATCHED_OBJC_METHODS)} ObjC watches verified (ptr_fmt={ptr_fmt})")


def verify_info_plist(plist_path: str):
    if not os.path.isfile(plist_path):
        raise RuntimeError(f"Missing Info.plist: {plist_path}")
    with open(plist_path, "rb") as f:
        pl = plistlib.load(f)
    disp = pl.get("CFBundleDisplayName", "")
    name = pl.get("CFBundleName", "")
    bid = pl.get("CFBundleIdentifier", "")
    exe = pl.get("CFBundleExecutable", "")
    if not disp or disp != name or len(bid) < 4 or not exe:
        raise RuntimeError(f"Info.plist basic integrity check failed: disp={disp!r} name={name!r} bid={bid!r} exe={exe!r}")
    has_ts_scheme = False
    for item in pl.get("CFBundleURLTypes", []):
        if isinstance(item, dict):
            for s in item.get("CFBundleURLSchemes", []):
                if isinstance(s, str) and s.startswith("tserver."):
                    has_ts_scheme = True
                    break
    if not has_ts_scheme:
        raise RuntimeError("Info.plist missing tserver.* CFBundleURLSchemes entry")
    print(f"[seal_binary] PLIST_GATE_OK: name={disp!r} exe={exe!r} bid={bid!r}")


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
    seal_magic = bytes.fromhex(meta["seal_magic"])

    (
        text_sections,
        seal_sec_range,
        lc_digest,
        seg_cnt,
        meta_cnt,
        dylib_cnt,
        segments,
        all_sections,
    ) = parse_slice_and_lc_digest(buf, slice_off, build_salt)
    if "__text" not in text_sections:
        raise RuntimeError(f"[{label}] Missing __TEXT,__text section")

    text_digest, sizes_log = compute_text_digest(buf, text_sections, build_salt)

    if seal_sec_range is not None:
        s_off, s_sz = seal_sec_range
        search_start, search_end = s_off, s_off + s_sz
    else:
        search_start, search_end = slice_off, slice_off + slice_size

    pos = buf.find(seal_magic, search_start, search_end)
    if pos < 0:
        raise RuntimeError(f"[{label}] Seal marker not found in slice")
    if buf.find(seal_magic, pos + 1, search_end) >= 0:
        raise RuntimeError(f"[{label}] Duplicate seal marker found in __DATA,__data")

    has_matrix = mat_size > 0
    effective_mat = mat_digest if has_matrix else (b"\x00" * 32)
    msg = build_salt + lc_digest + text_digest + effective_mat
    auth_hmac = hmac.new(seal_key, msg, hashlib.sha256).digest()

    exp_text_xor = xor_field(text_digest, dyn_mask, meta["text_rot"], meta["text_bias"], meta["text_step"])
    exp_mat_xor = xor_field(effective_mat, dyn_mask, meta["mat_rot"], meta["mat_bias"], meta["mat_step"])
    exp_lc_xor = xor_field(lc_digest, dyn_mask, meta["lc_rot"], meta["lc_bias"], meta["lc_step"])
    exp_flag = meta["seal_flag"] & 0xFF
    exp_flags_field = (0x01 if has_matrix else 0x00) | 0x02

    def ctr_xor_sha256(key32: bytes, nonce16: bytes, payload: bytes) -> bytes:
        out = bytearray(len(payload))
        blk = 0
        pos_i = 0
        n = len(payload)
        while pos_i < n:
            ks = hashlib.sha256(key32 + nonce16 + struct.pack("<I", blk)).digest()
            take = min(32, n - pos_i)
            for j in range(take):
                out[pos_i + j] = payload[pos_i + j] ^ ks[j]
            pos_i += take
            blk += 1
        return bytes(out)

    # Locate Slot 2: TserverShield external post-link core seal (libAPIClient.a __DATA,__data)
    sdk_pos = buf.find(SDK_CORE_SEAL_MAGIC, search_start, search_end)
    if sdk_pos < 0:
        raise RuntimeError(f"[{label}] TserverShield external core seal marker not found in __DATA,__data")
    if buf.find(SDK_CORE_SEAL_MAGIC, sdk_pos + 1, search_end) >= 0:
        raise RuntimeError(f"[{label}] Duplicate TserverShield external core seal marker in __DATA,__data")
    if "__tscore" not in text_sections:
        raise RuntimeError(f"[{label}] Missing __TEXT,__tscore section for SDK core seal")
    tscore_off, tscore_sz = text_sections["__tscore"]
    text_off, text_sz = text_sections["__text"]
    tscore_bytes = bytes(buf[tscore_off : tscore_off + tscore_sz])
    text_bytes = bytes(buf[text_off : text_off + text_sz])

    # Locate Slot 3: Encrypted GameOffsets slot (GameOffsets.mm __DATA,__data)
    offsets_magic = bytes.fromhex(meta["offsets_magic"])
    offsets_flag = meta["offsets_flag"] & 0xFF
    off_pos = buf.find(offsets_magic, search_start, search_end)
    if off_pos < 0:
        raise RuntimeError(f"[{label}] GameOffsets seal marker not found in __DATA,__data")
    if buf.find(offsets_magic, off_pos + 1, search_end) >= 0:
        raise RuntimeError(f"[{label}] Duplicate GameOffsets seal marker in __DATA,__data")
    struct_bytes = struct.unpack_from("<I", buf, off_pos + 20)[0]
    if struct_bytes < 64 or struct_bytes > 65536 or (struct_bytes % 8) != 0:
        raise RuntimeError(f"[{label}] Invalid GameOffsets structBytes={struct_bytes}")
    slot_count = buf[off_pos + 17]
    if slot_count == 0:
        slot_count = 2
    elif slot_count < 2 or slot_count > 8:
        raise RuntimeError(f"[{label}] Invalid GameOffsets slotCount={slot_count}")
    off_data_start = off_pos + 72
    off_data_len = struct_bytes * slot_count
    off_data_end = off_data_start + off_data_len
    if off_data_end > search_end:
        raise RuntimeError(f"[{label}] GameOffsets slot overflows __DATA,__data")
    offset_key = hmac.new(
        seal_key,
        b"MD-OFFSETS-V7:" + text_digest + lc_digest + effective_mat,
        hashlib.sha256,
    ).digest()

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

        # Verify Slot 2: TserverShield external core seal
        sdk_armed = buf[sdk_pos + 16]
        sdk_flags = buf[sdk_pos + 17]
        sdk_mask = bytes(buf[sdk_pos + 24 : sdk_pos + 56])
        sdk_key_xor = bytes(buf[sdk_pos + 56 : sdk_pos + 88])
        sdk_tscore_mac = bytes(buf[sdk_pos + 88 : sdk_pos + 120])
        sdk_text_mac = bytes(buf[sdk_pos + 120 : sdk_pos + 152])
        sdk_tscore_sz, sdk_text_sz = struct.unpack_from("<QQ", buf, sdk_pos + 152)
        sdk_key = bytes(sdk_mask[i] ^ sdk_key_xor[i] for i in range(32))
        exp_tscore_mac = hmac.new(sdk_key, tscore_bytes, hashlib.sha256).digest()
        exp_text_mac = hmac.new(sdk_key, text_bytes, hashlib.sha256).digest()
        if (
            sdk_armed != SDK_CORE_SEAL_ARMED
            or sdk_flags != 0x03
            or sdk_tscore_sz != tscore_sz
            or sdk_text_sz != text_sz
            or not hmac.compare_digest(sdk_tscore_mac, exp_tscore_mac)
            or not hmac.compare_digest(sdk_text_mac, exp_text_mac)
        ):
            raise RuntimeError(f"[{label}] SDK EXTERNAL CORE SEAL VERIFY FAILED")

        # Verify Slot 3: Encrypted GameOffsets slot
        got_off_flag = buf[off_pos + 16]
        got_nonce = bytes(buf[off_pos + 24 : off_pos + 40])
        got_off_tag = bytes(buf[off_pos + 40 : off_pos + 72])
        got_ct = bytes(buf[off_data_start:off_data_end])
        exp_off_tag = hmac.new(offset_key, got_nonce + got_ct, hashlib.sha256).digest()
        if got_off_flag != offsets_flag or not hmac.compare_digest(got_off_tag, exp_off_tag):
            raise RuntimeError(f"[{label}] GAMEOFFSETS SEAL VERIFY FAILED (flag={got_off_flag:#x}/{offsets_flag:#x})")
        dec_plain = ctr_xor_sha256(offset_key, got_nonce, got_ct)
        for s_idx in range(slot_count):
            s0 = struct.unpack_from("<Q", dec_plain, s_idx * struct_bytes)[0]
            if s0 == 0:
                raise RuntimeError(f"[{label}] Decrypted GameOffsets sanity check failed (slot={s_idx} val={s0:#x})")
        # Ensure zero plaintext GameOffsets struct copy leaked anywhere in the final binary
        if buf.find(dec_plain[:64], slice_off, slice_off + slice_size) >= 0:
            raise RuntimeError(f"[{label}] Plaintext GameOffsets copy detected inside binary!")

        verify_watched_objc_methods(buf, slice_off, segments, all_sections, label)
        print(
            f"[seal_binary] VERIFY_OK {label}: segs={seg_cnt} meta={meta_cnt} dylibs={dylib_cnt} "
            f"sections={len(sizes_log)} mat={mat_size}B lc={lc_digest.hex()[:12]} "
            f"sdk_core=OK offsets={struct_bytes}Bx{slot_count}_ENCRYPTED_OK"
        )
        return

    # Write Slot 1: MDShield seal
    buf[pos + 16] = exp_flag
    buf[pos + 17] = exp_flags_field
    buf[pos + 18 : pos + 24] = b"\x00" * 6
    buf[pos + 24 : pos + 56] = exp_text_xor
    buf[pos + 56 : pos + 88] = exp_mat_xor
    buf[pos + 88 : pos + 120] = exp_lc_xor
    buf[pos + 120 : pos + 152] = auth_hmac
    struct.pack_into("<Q", buf, pos + 152, mat_size)

    # Write Slot 2: TserverShield external post-link core seal
    sdk_mask = secrets.token_bytes(32)
    sdk_key = secrets.token_bytes(32)
    sdk_key_xor = bytes(sdk_mask[i] ^ sdk_key[i] for i in range(32))
    sdk_tscore_mac = hmac.new(sdk_key, tscore_bytes, hashlib.sha256).digest()
    sdk_text_mac = hmac.new(sdk_key, text_bytes, hashlib.sha256).digest()
    buf[sdk_pos + 16] = SDK_CORE_SEAL_ARMED
    buf[sdk_pos + 17] = 0x03
    buf[sdk_pos + 18 : sdk_pos + 24] = b"\x00" * 6
    buf[sdk_pos + 24 : sdk_pos + 56] = sdk_mask
    buf[sdk_pos + 56 : sdk_pos + 88] = sdk_key_xor
    buf[sdk_pos + 88 : sdk_pos + 120] = sdk_tscore_mac
    buf[sdk_pos + 120 : sdk_pos + 152] = sdk_text_mac
    struct.pack_into("<QQ", buf, sdk_pos + 152, tscore_sz, text_sz)

    # Write Slot 3: Encrypt GameOffsets tables in-place bound to (text_digest, lc_digest, effective_mat)
    if buf[off_pos + 16] != 0:
        raise RuntimeError(f"[{label}] GameOffsets slot already sealed (flag={buf[off_pos + 16]:#x})")
    off_nonce = secrets.token_bytes(16)
    off_plain = bytes(buf[off_data_start:off_data_end])
    off_ct = ctr_xor_sha256(offset_key, off_nonce, off_plain)
    off_tag = hmac.new(offset_key, off_nonce + off_ct, hashlib.sha256).digest()
    buf[off_pos + 16] = offsets_flag
    buf[off_pos + 18 : off_pos + 20] = b"\x00\x00"
    buf[off_pos + 24 : off_pos + 40] = off_nonce
    buf[off_pos + 40 : off_pos + 72] = off_tag
    buf[off_data_start:off_data_end] = off_ct

    print(
        f"[seal_binary] {label}: {' '.join(sizes_log[:3])} (+{max(0, len(sizes_log) - 3)} sects) "
        f"segs={seg_cnt} libs={dylib_cnt} matrix={mat_size}B sha256={text_digest.hex()[:16]}... "
        f"sealed@0x{pos - slice_off:x} sdk_seal@0x{sdk_pos - slice_off:x} offsets_enc@0x{off_pos - slice_off:x}({struct_bytes}Bx{slot_count})"
    )


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("binary", help="Path to Mach-O executable")
    parser.add_argument("--seal-json", required=True, help="Path to build-time md_build_seal.json")
    parser.add_argument("--matrix-out", default="", help="Output or verified path for sealed matrix blob")
    parser.add_argument("--matrix-bytes", type=int, default=0, help="Size of matrix blob to generate")
    parser.add_argument("--info-plist", default="", help="Optional Info.plist to validate during --verify")
    parser.add_argument("--verify", action="store_true", help="Verify existing seal, watches & matrix")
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
        if args.info_plist:
            verify_info_plist(args.info_plist)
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
