#import "CosmeticMod.h"
#import "GameOffsets.h"
#import "ESPPrefs.h"
#import "../DSMemory.h"
#import "../../app/sources/MDShield.h"

#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#include <atomic>
#include <vector>
#include <unordered_map>
#include <algorithm>
#include <string>
#include <string.h>
#include <stdio.h>
#include <stdlib.h>

namespace {

// Wardrobe slot IDs matching UIModelAvatarBase.EWardrobeType (1..14).
constexpr int kMinSlotId = 1;
constexpr int kMaxSlotId = 14;
constexpr int kMaxListItems = 32;
constexpr int kScanBatchSize = 480;

struct OutfitSnapshot {
    uint32_t avatarId = 0;
    uint32_t slots[kMaxSlotId + 1] = {};
    uint32_t rawIds[kMaxListItems] = {};
    int rawCount = 0;

    bool hasAny() const {
        if (avatarId > 1000 || rawCount > 0) return true;
        for (int s = kMinSlotId; s <= kMaxSlotId; ++s) {
            if (slots[s] > 1000) return true;
        }
        return false;
    }

    int itemCount() const {
        int slotCount = 0;
        for (int s = kMinSlotId; s <= kMaxSlotId; ++s) {
            if (slots[s] > 1000) slotCount++;
        }
        return (slotCount > rawCount) ? slotCount : rawCount;
    }
};

enum PendingCmd : int {
    kCmdNone        = 0,
    kCmdCapture     = 1,
    kCmdApply       = 2,
    kCmdRestore     = 3,
    kCmdScanCatalog = 4,
};

struct CatalogRow {
    uint32_t itemId = 0;
    uint32_t setId = 0;
    uint32_t avatarId = 0;
    uint8_t  slot = 0;
    uint8_t  rare = 0;
    std::string name;
};

struct RuntimeResolvedAddrs {
    pid_t    pid = 0;
    uint64_t base = 0;
    bool     scannedTypeInfos = false;
    uint64_t singletonCtxTi = 0;
    uint64_t uiMaleAvatarTi = 0;
    uint64_t locMgrTi = 0;
};

struct CatalogScanSession {
    bool active = false;
    uint64_t moduleBase = 0;
    std::vector<uint64_t> wardrobePtrs;
    size_t cursor = 0;
    std::unordered_map<uint32_t, uint64_t> csItemById;
    std::vector<uint64_t> locTextPtrs;
    std::vector<CatalogRow> rows;
};

std::atomic<bool> g_skinEnable{false};
std::atomic<int>  g_pendingCmd{kCmdNone};
std::atomic<bool> g_appliedAny{false};
std::atomic<bool> g_catalogScanning{false};
std::atomic<uint32_t> g_statusRev{1};

uint64_t g_lastAppliedClothDict = 0;
uint64_t g_lastAppliedAvatarData = 0;
uint64_t g_lastAppliedLocalState = 0;
uint64_t g_lastAppliedMatchAvatarData = 0;
CFTimeInterval g_lastAutoApplyTime = 0.0;
pid_t g_autoScannedPid = 0;
RuntimeResolvedAddrs g_resolved{};
CatalogScanSession g_scan{};

static inline bool isObjPtr(uint64_t p) {
    return p >= 0x100000000ULL && p <= 0x0000007FFFFFFFFFULL && (p & 3ULL) == 0;
}

template <typename T>
static inline bool WriteVal(uint64_t va, const T &v) {
    return ds_write(va, &v, sizeof(T));
}

static bool ReadIl2CppStringUTF8(uint64_t strPtr, std::string &outUtf8) {
    outUtf8.clear();
    if (!isObjPtr(strPtr)) return false;
    int32_t len = (int32_t)ds_read32(strPtr + 0x10);
    if (len <= 0 || len > 120) return false;
    uint16_t buf[128]{};
    if (!ds_read(strPtr + 0x14, buf, (size_t)len * 2)) return false;
    NSString *ns = [[NSString alloc] initWithBytes:buf length:(NSUInteger)len * 2 encoding:NSUTF16LittleEndianStringEncoding];
    if (ns.length == 0) return false;
    const char *utf8 = ns.UTF8String;
    if (!utf8 || utf8[0] == '\0') return false;
    // Strip control chars / tabs / newlines for clean TSV persistence.
    for (const unsigned char *p = (const unsigned char *)utf8; *p; ++p) {
        if (*p == '\t' || *p == '\r' || *p == '\n') outUtf8.push_back(' ');
        else if (*p >= 0x20) outUtf8.push_back((char)*p);
    }
    return !outUtf8.empty();
}

static NSString *CatalogFileName(void) {
    return MD_OBF_STR("com.tranminhduc.ff.skin_catalog.tsv");
}

static NSArray<NSString *> *CatalogCandidatePaths(void) {
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    [paths addObject:[MD_OBF_STR("/var/mobile/Library/Preferences") stringByAppendingPathComponent:CatalogFileName()]];
    NSArray<NSString *> *docs = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
    if (docs.count > 0) {
        [paths addObject:[docs.firstObject stringByAppendingPathComponent:CatalogFileName()]];
    }
    NSArray<NSString *> *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
    if (caches.count > 0) {
        [paths addObject:[caches.firstObject stringByAppendingPathComponent:CatalogFileName()]];
    }
    NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:CatalogFileName()];
    if (tmp.length > 0) [paths addObject:tmp];
    return paths;
}

static NSString *CatalogFindReadablePath(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *bestPath = nil;
    NSDate *bestDate = nil;
    for (NSString *p in CatalogCandidatePaths()) {
        NSDictionary *attrs = [fm attributesOfItemAtPath:p error:nil];
        if (!attrs) continue;
        unsigned long long sz = [attrs fileSize];
        if (sz < 32) continue;
        NSDate *mod = attrs[NSFileModificationDate] ?: [NSDate distantPast];
        if (!bestDate || [mod compare:bestDate] == NSOrderedDescending) {
            bestDate = mod;
            bestPath = p;
        }
    }
    return bestPath;
}

static NSString *CatalogFindWritablePath(void) {
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *p in CatalogCandidatePaths()) {
        NSString *dir = [p stringByDeletingLastPathComponent];
        if (dir.length == 0) continue;
        [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *probe = [p stringByAppendingString:MD_OBF_STR(".probe")];
        if ([MD_OBF_STR("1") writeToFile:probe atomically:YES encoding:NSUTF8StringEncoding error:nil]) {
            [fm removeItemAtPath:probe error:nil];
            return p;
        }
    }
    return CatalogCandidatePaths().lastObject;
}

static NSString *SlotKey(int slotId) {
    return [NSString stringWithFormat:MD_OBF_STR("SkinSlot_%d"), slotId];
}

static NSString *OrigSlotKey(int slotId) {
    return [NSString stringWithFormat:MD_OBF_STR("SkinOrigSlot_%d"), slotId];
}

static const char *SlotLabelEN(int slotId) {
    switch (slotId) {
        case 1:  return "Hat";
        case 2:  return "Hands";
        case 3:  return "Top";
        case 4:  return "Bottom";
        case 5:  return "Shoes";
        case 6:  return "Waist";
        case 7:  return "Eye";
        case 8:  return "Mask";
        case 11: return "Hair";
        case 12: return "Bundle";
        case 13: return "Bag";
        case 14: return "Head+";
        default: return "Item";
    }
}

static const char *SlotLabelVI(int slotId) {
    switch (slotId) {
        case 1:  return "Mũ";
        case 2:  return "Tay";
        case 3:  return "Áo";
        case 4:  return "Quần";
        case 5:  return "Giày";
        case 6:  return "Eo";
        case 7:  return "Kính";
        case 8:  return "Mặt nạ";
        case 11: return "Tóc";
        case 12: return "Bộ";
        case 13: return "Balo";
        case 14: return "Phụ kiện";
        default: return "Món";
    }
}

static void SetStatus(NSString *en, NSString *vi) {
    if (en) AppSettingsSetObject(MD_OBF_STR("SkinStatusEN"), en);
    if (vi) AppSettingsSetObject(MD_OBF_STR("SkinStatusVI"), vi);
    ESPPrefsSync();
    g_statusRev.fetch_add(1, std::memory_order_relaxed);
}

static OutfitSnapshot LoadSnapshotFromPrefs(bool original) {
    OutfitSnapshot out;
    NSString *avKey = original ? MD_OBF_STR("SkinOrigAvatarID") : MD_OBF_STR("SkinAvatarID");
    NSString *rawKey = original ? MD_OBF_STR("SkinOrigRawList") : MD_OBF_STR("SkinRawList");

    out.avatarId = (uint32_t)ESPPrefsFloat(avKey, 0.0f);
    for (int s = kMinSlotId; s <= kMaxSlotId; ++s) {
        NSString *k = original ? OrigSlotKey(s) : SlotKey(s);
        out.slots[s] = (uint32_t)ESPPrefsFloat(k, 0.0f);
    }

    id rawObj = AppSettingsObjectForKey(rawKey);
    if ([rawObj isKindOfClass:[NSString class]]) {
        NSArray<NSString *> *parts = [(NSString *)rawObj componentsSeparatedByCharactersInSet:
                                      [NSCharacterSet characterSetWithCharactersInString:@",; \t\r\n"]];
        for (NSString *tok in parts) {
            if (out.rawCount >= kMaxListItems) break;
            NSString *t = [tok stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (t.length == 0) continue;
            unsigned long v = strtoul(t.UTF8String, nullptr, 10);
            if (v > 1000 && v <= 0xFFFFFFFFUL) {
                uint32_t idVal = (uint32_t)v;
                bool dup = false;
                for (int i = 0; i < out.rawCount; ++i) {
                    if (out.rawIds[i] == idVal) { dup = true; break; }
                }
                if (!dup) out.rawIds[out.rawCount++] = idVal;
            }
        }
    }
    return out;
}

static NSString *BuildSummaryText(const OutfitSnapshot &snap, bool vi) {
    if (!snap.hasAny()) {
        return vi ? MD_OBF_STR("Chưa chọn đồ. Tải bảng ID game rồi bấm Áp dụng.")
                  : MD_OBF_STR("No outfit selected. Fetch game ID table and tap Apply.");
    }
    NSMutableArray<NSString *> *chunks = [NSMutableArray array];
    if (snap.avatarId > 1000) {
        [chunks addObject:[NSString stringWithFormat:@"%s:%u", vi ? "NV" : "Char", snap.avatarId]];
    }
    static const int kOrder[] = { 12, 11, 1, 14, 8, 7, 3, 4, 5, 13, 2, 6 };
    for (size_t i = 0; i < sizeof(kOrder) / sizeof(kOrder[0]); ++i) {
        int s = kOrder[i];
        if (snap.slots[s] > 1000) {
            [chunks addObject:[NSString stringWithFormat:@"%s:%u",
                               vi ? SlotLabelVI(s) : SlotLabelEN(s), snap.slots[s]]];
        }
    }
    if (chunks.count == 0 && snap.rawCount > 0) {
        NSMutableArray<NSString *> *raws = [NSMutableArray array];
        int lim = (snap.rawCount < 6) ? snap.rawCount : 6;
        for (int i = 0; i < lim; ++i) {
            [raws addObject:[NSString stringWithFormat:@"%u", snap.rawIds[i]]];
        }
        if (snap.rawCount > lim) {
            [raws addObject:[NSString stringWithFormat:@"+%d", snap.rawCount - lim]];
        }
        return [NSString stringWithFormat:@"IDs (%d): %@", snap.rawCount, [raws componentsJoinedByString:@", "]];
    }
    return [chunks componentsJoinedByString:@"  •  "];
}

static void SaveSnapshotToPrefs(const OutfitSnapshot &snap, bool original) {
    NSString *avKey = original ? MD_OBF_STR("SkinOrigAvatarID") : MD_OBF_STR("SkinAvatarID");
    NSString *rawKey = original ? MD_OBF_STR("SkinOrigRawList") : MD_OBF_STR("SkinRawList");

    ESPPrefsSetFloat(avKey, (float)snap.avatarId);
    for (int s = kMinSlotId; s <= kMaxSlotId; ++s) {
        ESPPrefsSetFloat(original ? OrigSlotKey(s) : SlotKey(s), (float)snap.slots[s]);
    }

    NSMutableArray<NSString *> *rawStrings = [NSMutableArray arrayWithCapacity:(NSUInteger)snap.rawCount];
    for (int i = 0; i < snap.rawCount; ++i) {
        [rawStrings addObject:[NSString stringWithFormat:@"%u", snap.rawIds[i]]];
    }
    for (int s = kMinSlotId; s <= kMaxSlotId; ++s) {
        uint32_t sid = snap.slots[s];
        if (sid <= 1000) continue;
        bool present = false;
        for (int i = 0; i < snap.rawCount; ++i) {
            if (snap.rawIds[i] == sid) { present = true; break; }
        }
        if (!present && (int)rawStrings.count < kMaxListItems) {
            [rawStrings addObject:[NSString stringWithFormat:@"%u", sid]];
        }
    }
    AppSettingsSetObject(rawKey, [rawStrings componentsJoinedByString:@","]);

    if (!original) {
        AppSettingsSetObject(MD_OBF_STR("SkinSummaryEN"), BuildSummaryText(snap, false));
        AppSettingsSetObject(MD_OBF_STR("SkinSummaryVI"), BuildSummaryText(snap, true));
    }
    ESPPrefsSync();
    g_statusRev.fetch_add(1, std::memory_order_relaxed);
}

static void AddUniqueRaw(OutfitSnapshot &snap, uint32_t itemId) {
    if (itemId <= 1000 || snap.rawCount >= kMaxListItems) return;
    for (int i = 0; i < snap.rawCount; ++i) {
        if (snap.rawIds[i] == itemId) return;
    }
    snap.rawIds[snap.rawCount++] = itemId;
}

static void EnsureRuntimeTypeInfos(uint64_t moduleBase) {
    pid_t pid = ds_pid();
    if (g_resolved.pid == pid && g_resolved.base == moduleBase && g_resolved.scannedTypeInfos) {
        return;
    }
    g_resolved = RuntimeResolvedAddrs{};
    g_resolved.pid = pid;
    g_resolved.base = moduleBase;

    if (kSingletonModuleAppContextTypeInfo) {
        uint64_t p = ds_readptr(moduleBase + kSingletonModuleAppContextTypeInfo);
        if (isObjPtr(p)) g_resolved.singletonCtxTi = p;
    }
    if (kUIMaleAvatarTypeInfo) {
        uint64_t p = ds_readptr(moduleBase + kUIMaleAvatarTypeInfo);
        if (isObjPtr(p)) g_resolved.uiMaleAvatarTi = p;
    }
    if (kLocManagerTypeInfo) {
        uint64_t p = ds_readptr(moduleBase + kLocManagerTypeInfo);
        if (isObjPtr(p)) g_resolved.locMgrTi = p;
    }

    // Fallback scan around GameFacadeTypeInfo for Global / unmapped builds.
    if ((!g_resolved.singletonCtxTi || !g_resolved.uiMaleAvatarTi || !g_resolved.locMgrTi) &&
        kGameFacadeTypeInfo > 0x24000ULL && moduleBase) {
        const uint64_t anchor = moduleBase + kGameFacadeTypeInfo;
        const uint64_t winStart = anchor - 0x24000ULL;
        const uint64_t winEnd   = anchor + 0x24000ULL;
        uint64_t buf[1024]{};
        for (uint64_t addr = winStart; addr < winEnd; addr += sizeof(buf)) {
            if (!ds_read(addr, buf, sizeof(buf))) continue;
            for (size_t i = 0; i < sizeof(buf) / sizeof(buf[0]); ++i) {
                uint64_t cand = buf[i] & 0x0000007FFFFFFFFFULL;
                if (!isObjPtr(cand)) continue;
                uint64_t namePtr = ds_readptr(cand + 0x10);
                if (!isObjPtr(namePtr)) continue;
                char cname[40]{};
                if (!ds_read_str(namePtr, cname, sizeof(cname))) continue;
                if (!g_resolved.singletonCtxTi && strcmp(cname, "SingletonModuleAppContext") == 0) {
                    g_resolved.singletonCtxTi = cand;
                } else if (!g_resolved.uiMaleAvatarTi && strcmp(cname, "UIMaleAvatar") == 0) {
                    g_resolved.uiMaleAvatarTi = cand;
                } else if (!g_resolved.locMgrTi && strcmp(cname, "LocManager") == 0) {
                    g_resolved.locMgrTi = cand;
                }
                if (g_resolved.singletonCtxTi && g_resolved.uiMaleAvatarTi && g_resolved.locMgrTi) break;
            }
            if (g_resolved.singletonCtxTi && g_resolved.uiMaleAvatarTi && g_resolved.locMgrTi) break;
        }
    }
    g_resolved.scannedTypeInfos = true;
}

static uint64_t FindSingletonModuleByName(uint64_t moduleBase, const char *className) {
    if (!moduleBase || !className) return 0;
    EnsureRuntimeTypeInfos(moduleBase);
    uint64_t ctxTi = g_resolved.singletonCtxTi;
    if (!isObjPtr(ctxTi)) return 0;
    uint64_t statics = ds_readptr(ctxTi + kTypeInfoStatics);
    if (!isObjPtr(statics)) return 0;
    uint64_t modulesList = ds_readptr(statics);
    if (!isObjPtr(modulesList)) return 0;
    uint64_t items = ds_readptr(modulesList + 0x10);
    int32_t size = (int32_t)ds_read32(modulesList + 0x18);
    if (!isObjPtr(items) || size <= 0 || size > 512) return 0;
    int32_t cap = (int32_t)ds_read32(items + 0x18);
    if (cap <= 0 || cap > 512) return 0;
    int32_t n = (size < cap) ? size : cap;

    std::vector<uint64_t> ptrs((size_t)n, 0);
    if (!ds_read(items + 0x20, ptrs.data(), (size_t)n * 8ULL)) return 0;
    for (int32_t i = 0; i < n; ++i) {
        uint64_t mod = ptrs[i] & 0x0000007FFFFFFFFFULL;
        if (!isObjPtr(mod)) continue;
        if (GameOffsetsCheckObjectClass(mod, className)) return mod;
    }
    return 0;
}

static uint64_t ReadLocManagerInstance(uint64_t moduleBase) {
    if (!moduleBase) return 0;
    if (kLocManagerGetInstanceMethod) {
        uint64_t mi = ds_readptr(moduleBase + kLocManagerGetInstanceMethod);
        if (isObjPtr(mi)) {
            uint64_t klass = ds_readptr(mi + 0x20); // MethodInfo->klass (TSingleton<LocManager>)
            if (isObjPtr(klass)) {
                uint64_t st = ds_readptr(klass + kTypeInfoStatics);
                if (isObjPtr(st)) {
                    uint64_t inst = ds_readptr(st);
                    if (isObjPtr(inst) && GameOffsetsCheckObjectClass(inst, "LocManager")) return inst;
                }
            }
        }
    }
    EnsureRuntimeTypeInfos(moduleBase);
    if (isObjPtr(g_resolved.locMgrTi)) {
        uint64_t parent = ds_readptr(g_resolved.locMgrTi + 0x58); // Il2CppClass_1.parent = TSingleton<LocManager>
        if (isObjPtr(parent)) {
            uint64_t st = ds_readptr(parent + kTypeInfoStatics);
            if (isObjPtr(st)) {
                uint64_t inst = ds_readptr(st);
                if (isObjPtr(inst) && GameOffsetsCheckObjectClass(inst, "LocManager")) return inst;
            }
        }
    }
    return 0;
}

static uint64_t ReadLocalLobbyAvatar(uint64_t moduleBase) {
    EnsureRuntimeTypeInfos(moduleBase);
    uint64_t ti = g_resolved.uiMaleAvatarTi;
    if (!isObjPtr(ti)) return 0;
    uint64_t statics = ds_readptr(ti + kTypeInfoStatics);
    if (!isObjPtr(statics)) return 0;
    uint64_t localAv = ds_readptr(statics + kUIMaleAvatarLocalAvatar);
    return isObjPtr(localAv) ? localAv : 0;
}

static uint64_t ReadUIModelAvatar(uint64_t moduleBase) {
    uint64_t mgr = FindSingletonModuleByName(moduleBase, "UIModelManager");
    if (!isObjPtr(mgr) && kUIModelMgrSingletonTypeInfo) {
        uint64_t miOrTi = ds_readptr(moduleBase + kUIModelMgrSingletonTypeInfo);
        if (isObjPtr(miOrTi)) {
            uint64_t klass = ds_readptr(miOrTi + 0x20);
            uint64_t st = isObjPtr(klass) ? ds_readptr(klass + kTypeInfoStatics) : 0;
            if (!isObjPtr(st)) st = ds_readptr(miOrTi + kTypeInfoStatics);
            if (isObjPtr(st)) mgr = ds_readptr(st);
        }
    }
    if (!isObjPtr(mgr)) return 0;

    uint64_t listsOff = GameOffsetsFindFieldOffset(mgr, "m_ModelLists");
    if (!listsOff) listsOff = kUIModelMgrModelLists;
    if (!listsOff) return 0;

    uint64_t modelList = ds_readptr(mgr + listsOff);
    if (!isObjPtr(modelList)) return 0;

    uint64_t itemsArr = ds_readptr(modelList + 0x10);
    int32_t size = (int32_t)ds_read32(modelList + 0x18);
    if (!isObjPtr(itemsArr) || size <= 0 || size > 256) return 0;

    int32_t cap = (int32_t)ds_read32(itemsArr + 0x18);
    if (cap <= 0 || cap > 256) return 0;
    int32_t n = (size < cap) ? size : cap;

    for (int32_t i = 0; i < n; ++i) {
        uint64_t model = ds_readptr(itemsArr + 0x20 + (uint64_t)i * 8ULL);
        if (!isObjPtr(model)) continue;
        if (GameOffsetsCheckObjectClass(model, "UIModelAvatar")) {
            return model;
        }
    }
    return 0;
}

static uint64_t ReadModelCurrentAvatarData(uint64_t uiModelAvatar) {
    if (!isObjPtr(uiModelAvatar)) return 0;
    uint64_t off = GameOffsetsFindFieldOffset(uiModelAvatar, "m_CurrentAvatar");
    if (!off) off = kUIModelAvatarCurrent;
    uint64_t data = ds_readptr(uiModelAvatar + off);
    return isObjPtr(data) ? data : 0;
}

static void ReadListUInt32(uint64_t listPtr, OutfitSnapshot &snap) {
    if (!isObjPtr(listPtr)) return;
    uint64_t items = ds_readptr(listPtr + 0x10);
    int32_t size = (int32_t)ds_read32(listPtr + 0x18);
    if (!isObjPtr(items) || size <= 0 || size > 64) return;
    int32_t cap = (int32_t)ds_read32(items + 0x18);
    if (cap <= 0 || cap > 128) return;
    int32_t n = (size < cap) ? size : cap;
    for (int32_t i = 0; i < n; ++i) {
        uint32_t itemId = ds_read32(items + 0x20 + (uint64_t)i * 4ULL);
        AddUniqueRaw(snap, itemId);
    }
}

static void ReadClothDictIntUInt(uint64_t dictPtr, OutfitSnapshot &snap) {
    if (!isObjPtr(dictPtr)) return;
    uint64_t entries = ds_readptr(dictPtr + 0x18);
    int32_t count = (int32_t)ds_read32(dictPtr + 0x20);
    if (!isObjPtr(entries) || count <= 0 || count > 128) return;
    int32_t cap = (int32_t)ds_read32(entries + 0x18);
    if (cap <= 0 || cap > 256) return;
    int32_t n = (count < cap) ? count : cap;
    for (int32_t i = 0; i < n; ++i) {
        uint64_t ent = entries + 0x20 + (uint64_t)i * 16ULL;
        int32_t hc = (int32_t)ds_read32(ent + 0x0);
        if (hc < 0) continue;
        int32_t key = (int32_t)ds_read32(ent + 0x8);
        uint32_t val = ds_read32(ent + 0xC);
        if (key >= kMinSlotId && key <= kMaxSlotId && val > 1000) {
            if (snap.slots[key] == 0) snap.slots[key] = val;
            AddUniqueRaw(snap, val);
        }
    }
}

static bool CaptureCurrentOutfit(uint64_t moduleBase, uint64_t localPawn, bool inMatch, OutfitSnapshot &out) {
    out = OutfitSnapshot{};

    uint64_t localAv = ReadLocalLobbyAvatar(moduleBase);
    if (isObjPtr(localAv)) {
        uint64_t intOff = GameOffsetsFindFieldOffset(localAv, "m_InternalState");
        if (!intOff) intOff = kUIStatedInternalState;
        uint64_t curOff = GameOffsetsFindFieldOffset(localAv, "m_CurrentState");
        if (!curOff) curOff = kUIStatedCurrentState;

        uint64_t internalState = ds_readptr(localAv + intOff);
        if (isObjPtr(internalState)) {
            uint64_t slotOff = GameOffsetsFindFieldOffset(internalState, "SlotClothes");
            if (!slotOff) slotOff = kUIStatedSlotClothes;
            uint64_t slotDict = ds_readptr(internalState + slotOff);
            if (isObjPtr(slotDict)) {
                uint64_t entries = ds_readptr(slotDict + 0x18);
                int32_t count = (int32_t)ds_read32(slotDict + 0x20);
                int32_t cap = isObjPtr(entries) ? (int32_t)ds_read32(entries + 0x18) : 0;
                if (isObjPtr(entries) && count > 0 && cap > 0 && count <= 128 && cap <= 256) {
                    int32_t n = (count < cap) ? count : cap;
                    for (int32_t i = 0; i < n; ++i) {
                        uint64_t ent = entries + 0x20 + (uint64_t)i * 24ULL;
                        int32_t hc = (int32_t)ds_read32(ent + 0x0);
                        if (hc < 0) continue;
                        uint64_t wardrobe = ds_readptr(ent + 0x10);
                        if (!isObjPtr(wardrobe)) continue;
                        uint32_t itemId = ds_read32(wardrobe + kWardrobeItemId);
                        uint8_t wType = ds_read8(wardrobe + kWardrobeItemType);
                        if (wType >= kMinSlotId && wType <= kMaxSlotId && itemId > 1000) {
                            out.slots[wType] = itemId;
                            AddUniqueRaw(out, itemId);
                        }
                    }
                }
            }
        }

        uint64_t curState = ds_readptr(localAv + curOff);
        if (isObjPtr(curState)) {
            uint32_t aid = ds_read32(curState + kUIAvatarStateAvatarId);
            if (aid > 1000) out.avatarId = aid;
            ReadListUInt32(ds_readptr(curState + kUIAvatarStateClothes), out);
        }
    }

    uint64_t uiModelAvatar = ReadUIModelAvatar(moduleBase);
    uint64_t avData = ReadModelCurrentAvatarData(uiModelAvatar);
    if (isObjPtr(avData)) {
        if (out.avatarId <= 1000) {
            uint32_t aid = ds_read32(avData + kUIModelAvatarDataId);
            if (aid > 1000) out.avatarId = aid;
        }
        uint64_t clothDict = ds_readptr(avData + kUIModelAvatarDataClothDict);
        ReadClothDictIntUInt(clothDict, out);
    }

    if (!out.hasAny() && inMatch && isObjPtr(localPawn) && kAvatarManager && kAvatarMgrPAvatarData) {
        uint64_t avMgr = ds_readptr(localPawn + kAvatarManager);
        if (isObjPtr(avMgr)) {
            uint64_t pData = ds_readptr(avMgr + kAvatarMgrPAvatarData);
            if (isObjPtr(pData)) {
                uint32_t aid = ds_read32(pData + kPAvatarDataAvatarId);
                if (aid > 1000) out.avatarId = aid;
                ReadListUInt32(ds_readptr(pData + kPAvatarDataClothes), out);
            }
        }
    }

    return out.hasAny();
}

static bool WriteOrInsertClothDictSlot(uint64_t dictPtr, int32_t key, uint32_t value) {
    if (!isObjPtr(dictPtr) || key < kMinSlotId || key > kMaxSlotId || value <= 1000) return false;
    uint64_t buckets = ds_readptr(dictPtr + 0x10);
    uint64_t entries = ds_readptr(dictPtr + 0x18);
    int32_t count = (int32_t)ds_read32(dictPtr + 0x20);
    int32_t version = (int32_t)ds_read32(dictPtr + 0x24);
    int32_t freeList = (int32_t)ds_read32(dictPtr + 0x28);
    int32_t freeCount = (int32_t)ds_read32(dictPtr + 0x2C);

    if (!isObjPtr(entries)) return false;
    int32_t entriesCap = (int32_t)ds_read32(entries + 0x18);
    if (entriesCap <= 0 || entriesCap > 256 || count < 0 || count > entriesCap) return false;

    for (int32_t i = 0; i < count; ++i) {
        uint64_t ent = entries + 0x20 + (uint64_t)i * 16ULL;
        int32_t hc = (int32_t)ds_read32(ent + 0x0);
        if (hc < 0) continue;
        int32_t k = (int32_t)ds_read32(ent + 0x8);
        if (k == key) {
            uint32_t curVal = ds_read32(ent + 0xC);
            if (curVal != value) {
                WriteVal<uint32_t>(ent + 0xC, value);
                WriteVal<int32_t>(dictPtr + 0x24, version + 1);
            }
            return true;
        }
    }

    if (!isObjPtr(buckets)) return false;
    int32_t bucketLen = (int32_t)ds_read32(buckets + 0x18);
    if (bucketLen <= 0 || bucketLen > 512) return false;

    int32_t idx = -1;
    if (freeCount > 0 && freeList >= 0 && freeList < count) {
        idx = freeList;
        int32_t nextFree = (int32_t)ds_read32(entries + 0x20 + (uint64_t)idx * 16ULL + 0x4);
        WriteVal<int32_t>(dictPtr + 0x28, nextFree);
        WriteVal<int32_t>(dictPtr + 0x2C, freeCount - 1);
    } else if (count < entriesCap) {
        idx = count;
        WriteVal<int32_t>(dictPtr + 0x20, count + 1);
    } else {
        return false;
    }

    int32_t hashCode = key & 0x7FFFFFFF;
    int32_t targetBucket = hashCode % bucketLen;
    uint64_t bucketElemAddr = buckets + 0x20 + (uint64_t)targetBucket * 4ULL;
    int32_t oldBucket = (int32_t)ds_read32(bucketElemAddr);
    int32_t nextIdx = oldBucket - 1;
    if (nextIdx < -1 || nextIdx >= entriesCap) nextIdx = -1;

    uint64_t ent = entries + 0x20 + (uint64_t)idx * 16ULL;
    WriteVal<int32_t>(ent + 0x0, hashCode);
    WriteVal<int32_t>(ent + 0x4, nextIdx);
    WriteVal<int32_t>(ent + 0x8, key);
    WriteVal<uint32_t>(ent + 0xC, value);
    WriteVal<int32_t>(bucketElemAddr, idx + 1);
    WriteVal<int32_t>(dictPtr + 0x24, version + 1);
    return true;
}

static bool WriteListUInt32(uint64_t listPtr, const uint32_t *ids, int idCount) {
    if (!isObjPtr(listPtr) || !ids || idCount <= 0) return false;
    uint64_t items = ds_readptr(listPtr + 0x10);
    int32_t curSize = (int32_t)ds_read32(listPtr + 0x18);
    int32_t version = (int32_t)ds_read32(listPtr + 0x1C);
    if (!isObjPtr(items)) return false;
    int32_t cap = (int32_t)ds_read32(items + 0x18);
    if (cap <= 0 || cap > 128) return false;

    int32_t n = (idCount < cap) ? idCount : cap;
    bool changed = (curSize != n);
    for (int32_t i = 0; i < n; ++i) {
        uint64_t elemAddr = items + 0x20 + (uint64_t)i * 4ULL;
        uint32_t oldVal = ds_read32(elemAddr);
        if (oldVal != ids[i]) {
            WriteVal<uint32_t>(elemAddr, ids[i]);
            changed = true;
        }
    }
    if (curSize != n) {
        WriteVal<int32_t>(listPtr + 0x18, n);
    }
    if (changed) {
        WriteVal<int32_t>(listPtr + 0x1C, version + 1);
    }
    return true;
}

static int ApplyOutfit(uint64_t moduleBase, uint64_t localPawn, bool inMatch,
                       const OutfitSnapshot &snap, bool isRestore, bool markRebuild) {
    int written = 0;

    uint32_t flatIds[kMaxListItems] = {};
    int flatCount = 0;
    auto pushFlat = [&](uint32_t idVal) {
        if (idVal <= 1000 || flatCount >= kMaxListItems) return;
        for (int i = 0; i < flatCount; ++i) {
            if (flatIds[i] == idVal) return;
        }
        flatIds[flatCount++] = idVal;
    };
    for (int s = kMinSlotId; s <= kMaxSlotId; ++s) pushFlat(snap.slots[s]);
    for (int i = 0; i < snap.rawCount; ++i) pushFlat(snap.rawIds[i]);

    uint64_t uiModelAvatar = ReadUIModelAvatar(moduleBase);
    uint64_t avData = ReadModelCurrentAvatarData(uiModelAvatar);
    if (isObjPtr(avData)) {
        if (!isRestore) {
            OutfitSnapshot orig = LoadSnapshotFromPrefs(true);
            if (!orig.hasAny()) {
                OutfitSnapshot capturedOrig;
                if (CaptureCurrentOutfit(moduleBase, localPawn, inMatch, capturedOrig)) {
                    SaveSnapshotToPrefs(capturedOrig, true);
                }
            }
        }
        if (snap.avatarId > 1000) {
            WriteVal<uint32_t>(avData + kUIModelAvatarDataId, snap.avatarId);
        }
        uint64_t clothDict = ds_readptr(avData + kUIModelAvatarDataClothDict);
        if (isObjPtr(clothDict)) {
            int dictWrites = 0;
            for (int s = kMinSlotId; s <= kMaxSlotId; ++s) {
                if (snap.slots[s] > 1000) {
                    if (WriteOrInsertClothDictSlot(clothDict, s, snap.slots[s])) {
                        dictWrites++;
                    }
                }
            }
            if (dictWrites > 0) written += dictWrites;
            g_lastAppliedClothDict = clothDict;
        }
        if (markRebuild) {
            WriteVal<uint8_t>(avData + kUIModelAvatarDataDirty, 1);
        }
        g_lastAppliedAvatarData = avData;
    }

    uint64_t localAv = ReadLocalLobbyAvatar(moduleBase);
    if (isObjPtr(localAv) && flatCount > 0) {
        uint64_t curOff = GameOffsetsFindFieldOffset(localAv, "m_CurrentState");
        if (!curOff) curOff = kUIStatedCurrentState;
        uint64_t curState = ds_readptr(localAv + curOff);
        if (isObjPtr(curState)) {
            if (snap.avatarId > 1000) {
                WriteVal<uint32_t>(curState + kUIAvatarStateAvatarId, snap.avatarId);
            }
            uint64_t listPtr = ds_readptr(curState + kUIAvatarStateClothes);
            if (WriteListUInt32(listPtr, flatIds, flatCount)) {
                if (written == 0) written = flatCount;
            }
            g_lastAppliedLocalState = curState;
        }
        if (markRebuild) {
            WriteVal<uint8_t>(localAv + kUIAvatarPendingBuild, 1);
            WriteVal<uint8_t>(localAv + kUIAvatarResetOnEnable, 1);
        }
    }

    if (inMatch && isObjPtr(localPawn) && kAvatarManager && kAvatarMgrPAvatarData && flatCount > 0) {
        uint64_t avMgr = ds_readptr(localPawn + kAvatarManager);
        if (isObjPtr(avMgr)) {
            uint64_t pData = ds_readptr(avMgr + kAvatarMgrPAvatarData);
            if (isObjPtr(pData)) {
                if (snap.avatarId > 1000) {
                    WriteVal<uint32_t>(pData + kPAvatarDataAvatarId, snap.avatarId);
                }
                uint64_t listPtr = ds_readptr(pData + kPAvatarDataClothes);
                if (WriteListUInt32(listPtr, flatIds, flatCount)) {
                    if (written == 0) written = flatCount;
                }
                g_lastAppliedMatchAvatarData = pData;
            }
        }
    }

    return written;
}

static bool ReadDictUintObjectEntries(uint64_t dictPtr, std::vector<std::pair<uint32_t, uint64_t>> &outPairs, int32_t maxLimit) {
    outPairs.clear();
    if (!isObjPtr(dictPtr)) return false;
    uint64_t entries = ds_readptr(dictPtr + 0x18);
    int32_t count = (int32_t)ds_read32(dictPtr + 0x20);
    if (!isObjPtr(entries) || count <= 0 || count > maxLimit) return false;
    int32_t cap = (int32_t)ds_read32(entries + 0x18);
    if (cap <= 0 || cap < count || cap > maxLimit * 2) return false;

    struct RawDictEntry {
        int32_t hashCode;
        int32_t next;
        uint32_t key;
        uint32_t pad;
        uint64_t value;
    };
    static_assert(sizeof(RawDictEntry) == 24, "Dictionary<uint, class> entry size");

    outPairs.reserve((size_t)count);
    const size_t kChunk = 512;
    std::vector<RawDictEntry> chunk(kChunk);
    for (int32_t off = 0; off < count; off += (int32_t)kChunk) {
        size_t take = (size_t)std::min<int32_t>((int32_t)kChunk, count - off);
        if (!ds_read(entries + 0x20 + (uint64_t)off * 24ULL, chunk.data(), take * 24ULL)) {
            continue;
        }
        for (size_t i = 0; i < take; ++i) {
            if (chunk[i].hashCode < 0) continue;
            uint64_t val = chunk[i].value & 0x0000007FFFFFFFFFULL;
            if (chunk[i].key > 1000 && isObjPtr(val)) {
                outPairs.emplace_back(chunk[i].key, val);
            }
        }
    }
    return !outPairs.empty();
}

static bool BeginCatalogScan(uint64_t moduleBase) {
    g_scan = CatalogScanSession{};
    g_scan.moduleBase = moduleBase;

    uint64_t wardrobeMgr = FindSingletonModuleByName(moduleBase, "AvatarWardrobeDataManager");
    if (!isObjPtr(wardrobeMgr)) return false;

    uint64_t dictOff = GameOffsetsFindFieldOffset(wardrobeMgr, "m_dictIdToWardrobeData");
    if (!dictOff) dictOff = kWardrobeManagerDictOff;
    uint64_t wardrobeDict = ds_readptr(wardrobeMgr + dictOff);

    std::vector<std::pair<uint32_t, uint64_t>> wardrobePairs;
    if (!ReadDictUintObjectEntries(wardrobeDict, wardrobePairs, 25000)) {
        return false;
    }

    // Sort object pointers by address so chunked DSMemory page reads hit contiguous 16KB pages.
    g_scan.wardrobePtrs.reserve(wardrobePairs.size());
    for (const auto &kv : wardrobePairs) {
        g_scan.wardrobePtrs.push_back(kv.second);
    }
    std::sort(g_scan.wardrobePtrs.begin(), g_scan.wardrobePtrs.end());

    // Optional CSSharedItemDataManager (provides nameId & rarity).
    uint64_t csMgr = FindSingletonModuleByName(moduleBase, "CSSharedItemDataManager");
    if (isObjPtr(csMgr)) {
        uint64_t csDictOff = GameOffsetsFindFieldOffset(csMgr, "m_dictIdToCSItemData");
        if (!csDictOff) csDictOff = kCSItemDictOff;
        uint64_t csDict = ds_readptr(csMgr + csDictOff);
        std::vector<std::pair<uint32_t, uint64_t>> csPairs;
        if (ReadDictUintObjectEntries(csDict, csPairs, 45000)) {
            g_scan.csItemById.reserve(csPairs.size());
            for (const auto &kv : csPairs) {
                g_scan.csItemById[kv.first] = kv.second;
            }
        }
    }

    // Optional LocManager translation string table.
    uint64_t locMgr = ReadLocManagerInstance(moduleBase);
    if (isObjPtr(locMgr)) {
        uint64_t transList = ds_readptr(locMgr + (kLocManagerTranslationsOff ? kLocManagerTranslationsOff : 0x50));
        if (isObjPtr(transList)) {
            uint64_t items = ds_readptr(transList + 0x10);
            int32_t size = (int32_t)ds_read32(transList + 0x18);
            int32_t cap = isObjPtr(items) ? (int32_t)ds_read32(items + 0x18) : 0;
            if (isObjPtr(items) && size > 0 && size <= 350000 && cap >= size) {
                g_scan.locTextPtrs.resize((size_t)size, 0);
                const size_t kPtrChunk = 1024;
                for (int32_t off = 0; off < size; off += (int32_t)kPtrChunk) {
                    size_t take = (size_t)std::min<int32_t>((int32_t)kPtrChunk, size - off);
                    ds_read(items + 0x20 + (uint64_t)off * 8ULL, g_scan.locTextPtrs.data() + off, take * 8ULL);
                }
            }
        }
    }

    g_scan.rows.reserve(g_scan.wardrobePtrs.size());
    g_scan.active = true;
    g_catalogScanning.store(true, std::memory_order_relaxed);
    return true;
}

static void FlushScannedCatalogToDisk(void) {
    // Dedupe by itemId and keep clean sort order (Rarity desc, Set first, ItemID asc).
    std::sort(g_scan.rows.begin(), g_scan.rows.end(), [](const CatalogRow &a, const CatalogRow &b) {
        if (a.itemId != b.itemId) return a.itemId < b.itemId;
        return a.slot < b.slot;
    });
    g_scan.rows.erase(std::unique(g_scan.rows.begin(), g_scan.rows.end(), [](const CatalogRow &a, const CatalogRow &b) {
        return a.itemId == b.itemId;
    }), g_scan.rows.end());

    std::sort(g_scan.rows.begin(), g_scan.rows.end(), [](const CatalogRow &a, const CatalogRow &b) {
        const bool aSet = (a.slot == 12);
        const bool bSet = (b.slot == 12);
        if (aSet != bSet) return aSet > bSet;
        if (a.rare != b.rare) return a.rare > b.rare;
        const bool aNamed = !a.name.empty();
        const bool bNamed = !b.name.empty();
        if (aNamed != bNamed) return aNamed > bNamed;
        return a.itemId < b.itemId;
    });

    NSMutableString *tsv = [NSMutableString stringWithCapacity:g_scan.rows.size() * 48];
    for (const CatalogRow &r : g_scan.rows) {
        if (r.name.empty()) {
            [tsv appendFormat:@"%u\t%u\t%u\t%u\t%u\t\n", r.itemId, (unsigned)r.slot, r.setId, r.avatarId, (unsigned)r.rare];
        } else {
            [tsv appendFormat:@"%u\t%u\t%u\t%u\t%u\t%s\n", r.itemId, (unsigned)r.slot, r.setId, r.avatarId, (unsigned)r.rare, r.name.c_str()];
        }
    }

    NSString *dstPath = CatalogFindWritablePath();
    NSString *tmpPath = [dstPath stringByAppendingString:MD_OBF_STR(".tmp")];
    if ([tsv writeToFile:tmpPath atomically:YES encoding:NSUTF8StringEncoding error:nil]) {
        [[NSFileManager defaultManager] removeItemAtPath:dstPath error:nil];
        if (![[NSFileManager defaultManager] moveItemAtPath:tmpPath toPath:dstPath error:nil]) {
            [tsv writeToFile:dstPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
        }
    } else {
        [tsv writeToFile:dstPath atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }

    size_t count = g_scan.rows.size();
    SetStatus(
        [NSString stringWithFormat:MD_OBF_STR("Loaded %zu game skin IDs! Browse & tap Apply."), count],
        [NSString stringWithFormat:MD_OBF_STR("Đã tải %zu ID skin từ game! Chọn món rồi nhấn Áp dụng."), count]
    );
}

static void StepCatalogScan(void) {
    if (!g_scan.active) return;

    const size_t total = g_scan.wardrobePtrs.size();
    size_t end = std::min(total, g_scan.cursor + (size_t)kScanBatchSize);

    const uint64_t avOff = kWardrobeAvatarIdOff ? kWardrobeAvatarIdOff : 0x28;
    const uint64_t setOff = kWardrobeSetIdOff ? kWardrobeSetIdOff : 0x2C;
    const uint64_t idOff = kWardrobeItemId ? kWardrobeItemId : 0x30;
    const uint64_t tpOff = kWardrobeItemType ? kWardrobeItemType : 0x34;
    const uint64_t nmOff = kCSItemNameIdOff ? kCSItemNameIdOff : 0x14;
    const uint64_t rrOff = kCSItemRareOff ? kCSItemRareOff : 0x20;

    uint8_t objBuf[0x40]{};
    uint8_t csBuf[0x28]{};
    for (size_t i = g_scan.cursor; i < end; ++i) {
        uint64_t ptr = g_scan.wardrobePtrs[i];
        if (!isObjPtr(ptr)) continue;
        if (!ds_read(ptr, objBuf, sizeof(objBuf))) continue;

        uint32_t itemId = *(const uint32_t *)(objBuf + idOff);
        uint8_t slot = objBuf[tpOff];
        if (itemId <= 1000 || slot < kMinSlotId || slot > kMaxSlotId) continue;

        CatalogRow row;
        row.itemId = itemId;
        row.avatarId = *(const uint32_t *)(objBuf + avOff);
        row.setId = *(const uint32_t *)(objBuf + setOff);
        row.slot = slot;

        auto csIt = g_scan.csItemById.find(itemId);
        if (csIt != g_scan.csItemById.end()) {
            uint64_t csPtr = csIt->second;
            if (isObjPtr(csPtr) && ds_read(csPtr, csBuf, sizeof(csBuf))) {
                uint32_t nameId = *(const uint32_t *)(csBuf + nmOff);
                row.rare = csBuf[rrOff];
                uint32_t idx = nameId & 0x00FFFFFFu;
                if (idx >= 3 && idx < g_scan.locTextPtrs.size()) {
                    uint64_t strPtr = g_scan.locTextPtrs[idx] & 0x0000007FFFFFFFFFULL;
                    if (isObjPtr(strPtr)) {
                        ReadIl2CppStringUTF8(strPtr, row.name);
                    }
                }
            }
        }
        g_scan.rows.push_back(std::move(row));
    }

    g_scan.cursor = end;
    if (g_scan.cursor >= total) {
        FlushScannedCatalogToDisk();
        g_scan = CatalogScanSession{};
        g_catalogScanning.store(false, std::memory_order_relaxed);
    } else if ((g_scan.cursor / (size_t)kScanBatchSize) % 3 == 0) {
        int pct = (int)((g_scan.cursor * 100) / std::max<size_t>(1, total));
        SetStatus(
            [NSString stringWithFormat:MD_OBF_STR("Loading game ID table... %d%% (%zu/%zu)"), pct, g_scan.cursor, total],
            [NSString stringWithFormat:MD_OBF_STR("Đang lấy bảng ID game... %d%% (%zu/%zu)"), pct, g_scan.cursor, total]
        );
    }
}

} // namespace

void CosmeticSyncFromPrefs(void) {
    bool en = ESPPrefsBool(MD_OBF_STR("SkinModEnable"), NO);
    g_skinEnable.store(en, std::memory_order_relaxed);
}

bool CosmeticModNeedsFrame(void) {
    return g_skinEnable.load(std::memory_order_relaxed) ||
           g_appliedAny.load(std::memory_order_relaxed) ||
           g_catalogScanning.load(std::memory_order_relaxed) ||
           (g_pendingCmd.load(std::memory_order_relaxed) != kCmdNone) ||
           (g_autoScannedPid == 0 && ds_attached());
}

void CosmeticModResetProcessState(void) {
    g_lastAppliedClothDict = 0;
    g_lastAppliedAvatarData = 0;
    g_lastAppliedLocalState = 0;
    g_lastAppliedMatchAvatarData = 0;
    g_lastAutoApplyTime = 0.0;
    g_appliedAny.store(false, std::memory_order_relaxed);
    g_scan = CatalogScanSession{};
    g_catalogScanning.store(false, std::memory_order_relaxed);
    g_autoScannedPid = 0;
    g_resolved = RuntimeResolvedAddrs{};
}

void CosmeticRequestCapture(void) {
    g_pendingCmd.store(kCmdCapture, std::memory_order_release);
}

void CosmeticRequestApply(void) {
    ESPPrefsSetBool(MD_OBF_STR("SkinModEnable"), YES);
    ESPPrefsSync();
    g_skinEnable.store(true, std::memory_order_relaxed);
    g_pendingCmd.store(kCmdApply, std::memory_order_release);
}

void CosmeticRequestRestore(void) {
    ESPPrefsSetBool(MD_OBF_STR("SkinModEnable"), NO);
    ESPPrefsSync();
    g_skinEnable.store(false, std::memory_order_relaxed);
    g_pendingCmd.store(kCmdRestore, std::memory_order_release);
}

void CosmeticRequestScanCatalog(void) {
    g_pendingCmd.store(kCmdScanCatalog, std::memory_order_release);
}

void CosmeticModTick(uint64_t moduleBase, uint64_t localPawn, bool inMatch) {
    int cmd = g_pendingCmd.exchange(kCmdNone, std::memory_order_acq_rel);
    const bool enabled = g_skinEnable.load(std::memory_order_relaxed);

    // Continue active chunked catalog scan while in Lobby/idle without starving ESP.
    if (g_scan.active) {
        StepCatalogScan();
    }

    // Auto-populate full catalog once per attach when no cached table exists yet.
    if (moduleBase != 0 && ds_attached() && !inMatch && !g_scan.active && cmd == kCmdNone) {
        pid_t curPid = ds_pid();
        if (curPid > 0 && curPid != g_autoScannedPid) {
            g_autoScannedPid = curPid;
            if (CosmeticCatalogTotalCount() < 50) {
                cmd = kCmdScanCatalog;
            }
        }
    }

    if (cmd == kCmdNone && !enabled && !g_appliedAny.load(std::memory_order_relaxed)) {
        return;
    }

    if (moduleBase == 0 || !ds_attached()) {
        if (cmd != kCmdNone) {
            SetStatus(MD_OBF_STR("Waiting for target game process..."),
                      MD_OBF_STR("Đang chờ kết nối vào game..."));
        }
        return;
    }

    if (cmd == kCmdScanCatalog) {
        if (!BeginCatalogScan(moduleBase)) {
            g_catalogScanning.store(false, std::memory_order_relaxed);
            SetStatus(
                MD_OBF_STR("Catalog not ready yet — wait 2s in Lobby then retry."),
                MD_OBF_STR("Bảng ID game chưa khởi tạo xong — đứng ở Sảnh 2s rồi thử lại.")
            );
        } else {
            StepCatalogScan();
        }
        return;
    }

    if (cmd == kCmdCapture) {
        OutfitSnapshot snap;
        if (CaptureCurrentOutfit(moduleBase, localPawn, inMatch, snap)) {
            SaveSnapshotToPrefs(snap, false);
            int cnt = snap.itemCount();
            SetStatus(
                [NSString stringWithFormat:MD_OBF_STR("Captured %d items! Tap Apply to equip."), cnt],
                [NSString stringWithFormat:MD_OBF_STR("Đã lấy %d món! Bấm Áp dụng để mặc."), cnt]
            );
        } else {
            SetStatus(
                MD_OBF_STR("No outfit found yet. Enter Lobby/Vault/Shop first."),
                MD_OBF_STR("Chưa đọc được trang phục. Hãy vào Sảnh/Tủ đồ/Shop trước.")
            );
        }
        return;
    }

    if (cmd == kCmdRestore) {
        OutfitSnapshot orig = LoadSnapshotFromPrefs(true);
        if (orig.hasAny()) {
            ApplyOutfit(moduleBase, localPawn, inMatch, orig, true, true);
        }
        g_appliedAny.store(false, std::memory_order_relaxed);
        g_lastAppliedClothDict = 0;
        g_lastAppliedAvatarData = 0;
        g_lastAppliedLocalState = 0;
        g_lastAppliedMatchAvatarData = 0;
        SetStatus(
            MD_OBF_STR("Restored original outfit (re-open Profile/Vault to refresh)."),
            MD_OBF_STR("Đã khôi phục đồ gốc (mở/đóng Hồ sơ hoặc Tủ đồ để làm mới).")
        );
        return;
    }

    if (cmd == kCmdApply) {
        OutfitSnapshot target = LoadSnapshotFromPrefs(false);
        if (!target.hasAny()) {
            SetStatus(
                MD_OBF_STR("Pick an item from the game table or capture an outfit first."),
                MD_OBF_STR("Chưa chọn món nào. Hãy chọn từ bảng ID game hoặc lấy đồ đang mặc.")
            );
            return;
        }
        int wrote = ApplyOutfit(moduleBase, localPawn, inMatch, target, false, true);
        if (wrote > 0) {
            g_appliedAny.store(true, std::memory_order_relaxed);
            g_lastAutoApplyTime = CACurrentMediaTime();
            SetStatus(
                [NSString stringWithFormat:MD_OBF_STR("Applied %d items! Re-open Vault/Profile or move character."), wrote],
                [NSString stringWithFormat:MD_OBF_STR("Đã áp dụng %d món! Mở/đóng Tủ đồ/Hồ sơ để hiện."), wrote]
            );
        } else {
            SetStatus(
                MD_OBF_STR("Apply queued — enter Lobby/Vault or spawn in match."),
                MD_OBF_STR("Chưa ghi được — hãy đứng ở Sảnh/Tủ đồ hoặc vào trận.")
            );
        }
        return;
    }

    if (enabled) {
        CFTimeInterval now = CACurrentMediaTime();
        if (now - g_lastAutoApplyTime < 0.75) return;
        g_lastAutoApplyTime = now;

        OutfitSnapshot target = LoadSnapshotFromPrefs(false);
        if (!target.hasAny()) return;

        bool need = false;
        uint64_t uiModelAvatar = ReadUIModelAvatar(moduleBase);
        uint64_t avData = ReadModelCurrentAvatarData(uiModelAvatar);
        if (isObjPtr(avData)) {
            uint64_t cd = ds_readptr(avData + kUIModelAvatarDataClothDict);
            if (avData != g_lastAppliedAvatarData || cd != g_lastAppliedClothDict) need = true;
        }
        if (inMatch && isObjPtr(localPawn) && kAvatarManager && kAvatarMgrPAvatarData) {
            uint64_t avMgr = ds_readptr(localPawn + kAvatarManager);
            uint64_t pData = isObjPtr(avMgr) ? ds_readptr(avMgr + kAvatarMgrPAvatarData) : 0;
            if (isObjPtr(pData) && pData != g_lastAppliedMatchAvatarData) need = true;
        }
        if (need) {
            if (ApplyOutfit(moduleBase, localPawn, inMatch, target, false, false) > 0) {
                g_appliedAny.store(true, std::memory_order_relaxed);
            }
        }
    } else if (g_appliedAny.load(std::memory_order_relaxed)) {
        OutfitSnapshot orig = LoadSnapshotFromPrefs(true);
        if (orig.hasAny()) {
            ApplyOutfit(moduleBase, localPawn, inMatch, orig, true, true);
        }
        g_appliedAny.store(false, std::memory_order_relaxed);
        g_lastAppliedClothDict = 0;
        g_lastAppliedAvatarData = 0;
        g_lastAppliedLocalState = 0;
        g_lastAppliedMatchAvatarData = 0;
    }
}

bool CosmeticImportIdsFromText(NSString *rawText, NSString **outMsgEN, NSString **outMsgVI) {
    if (![rawText isKindOfClass:[NSString class]] || rawText.length == 0) {
        if (outMsgEN) *outMsgEN = MD_OBF_STR("Clipboard is empty.");
        if (outMsgVI) *outMsgVI = MD_OBF_STR("Clipboard đang trống.");
        return false;
    }

    OutfitSnapshot snap{};
    NSArray<NSString *> *tokens = [rawText componentsSeparatedByCharactersInSet:
                                   [NSCharacterSet characterSetWithCharactersInString:@",;\n\r\t "]];
    int parsedCount = 0;
    for (NSString *tok in tokens) {
        NSString *t = [tok stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (t.length == 0) continue;

        NSRange eq = [t rangeOfString:@"="];
        if (eq.location == NSNotFound) eq = [t rangeOfString:@":"];
        if (eq.location != NSNotFound && eq.location > 0) {
            NSString *kPart = [[t substringToIndex:eq.location] lowercaseString];
            NSString *vPart = [t substringFromIndex:eq.location + 1];
            unsigned long val = strtoul(vPart.UTF8String, nullptr, 10);
            if (val <= 1000 || val > 0xFFFFFFFFUL) continue;
            uint32_t itemId = (uint32_t)val;

            int slot = (int)strtol(kPart.UTF8String, nullptr, 10);
            if (slot == 0) {
                if ([kPart containsString:@"char"] || [kPart isEqualToString:@"nv"] || [kPart containsString:@"avatar"]) {
                    snap.avatarId = itemId;
                    parsedCount++;
                    continue;
                } else if ([kPart containsString:@"hat"] || [kPart containsString:@"head"] || [kPart containsString:@"mu"]) slot = 1;
                else if ([kPart containsString:@"hand"] || [kPart containsString:@"tay"]) slot = 2;
                else if ([kPart containsString:@"top"] || [kPart containsString:@"chest"] || [kPart containsString:@"ao"]) slot = 3;
                else if ([kPart containsString:@"bot"] || [kPart containsString:@"leg"] || [kPart containsString:@"quan"]) slot = 4;
                else if ([kPart containsString:@"shoe"] || [kPart containsString:@"feet"] || [kPart containsString:@"giay"]) slot = 5;
                else if ([kPart containsString:@"mask"] || [kPart containsString:@"face"] || [kPart containsString:@"mat"]) slot = 8;
                else if ([kPart containsString:@"hair"] || [kPart containsString:@"toc"]) slot = 11;
                else if ([kPart containsString:@"set"] || [kPart containsString:@"bundle"] || [kPart containsString:@"bo"]) slot = 12;
                else if ([kPart containsString:@"bag"] || [kPart containsString:@"balo"]) slot = 13;
            }
            if (slot >= kMinSlotId && slot <= kMaxSlotId) {
                snap.slots[slot] = itemId;
                AddUniqueRaw(snap, itemId);
                parsedCount++;
            }
        } else {
            unsigned long val = strtoul(t.UTF8String, nullptr, 10);
            if (val > 10000 && val <= 0xFFFFFFFFUL) {
                AddUniqueRaw(snap, (uint32_t)val);
                parsedCount++;
            }
        }
    }

    if (parsedCount == 0 || !snap.hasAny()) {
        if (outMsgEN) *outMsgEN = MD_OBF_STR("No valid item IDs found (e.g. 203000123 or 3=203000123).");
        if (outMsgVI) *outMsgVI = MD_OBF_STR("Không tìm thấy ID hợp lệ (VD: 203000123 hoặc 3=203000123).");
        return false;
    }

    SaveSnapshotToPrefs(snap, false);
    NSString *en = [NSString stringWithFormat:MD_OBF_STR("Imported %d IDs. Tap Apply to equip."), parsedCount];
    NSString *vi = [NSString stringWithFormat:MD_OBF_STR("Đã nhập %d ID. Bấm Áp dụng để mặc."), parsedCount];
    SetStatus(en, vi);
    if (outMsgEN) *outMsgEN = en;
    if (outMsgVI) *outMsgVI = vi;
    return true;
}

bool CosmeticImportFromPasteboard(void) {
    __block NSString *clip = nil;
    if ([NSThread isMainThread]) {
        clip = [UIPasteboard generalPasteboard].string;
    } else {
        dispatch_sync(dispatch_get_main_queue(), ^{
            clip = [UIPasteboard generalPasteboard].string;
        });
    }
    NSString *en = nil;
    NSString *vi = nil;
    bool ok = CosmeticImportIdsFromText(clip, &en, &vi);
    if (!ok) {
        SetStatus(en, vi);
    }
    return ok;
}

NSString *CosmeticCopyStatusText(bool vi) {
    id obj = AppSettingsObjectForKey(vi ? MD_OBF_STR("SkinStatusVI") : MD_OBF_STR("SkinStatusEN"));
    if ([obj isKindOfClass:[NSString class]] && [(NSString *)obj length] > 0) {
        return (NSString *)obj;
    }
    NSInteger n = CosmeticCatalogTotalCount();
    if (n > 0) {
        return vi
            ? [NSString stringWithFormat:MD_OBF_STR("Đã có %ld ID skin game • Chọn bên dưới và bấm Áp dụng"), (long)n]
            : [NSString stringWithFormat:MD_OBF_STR("%ld game skin IDs ready • Pick an item and tap Apply"), (long)n];
    }
    return vi ? MD_OBF_STR("Sẵn sàng • Bấm Lấy bảng ID Game để tải toàn bộ skin")
              : MD_OBF_STR("Ready • Tap Fetch Game ID Table to load all skins");
}

NSString *CosmeticCopySummaryText(bool vi) {
    id obj = AppSettingsObjectForKey(vi ? MD_OBF_STR("SkinSummaryVI") : MD_OBF_STR("SkinSummaryEN"));
    if ([obj isKindOfClass:[NSString class]] && [(NSString *)obj length] > 0) {
        return (NSString *)obj;
    }
    OutfitSnapshot snap = LoadSnapshotFromPrefs(false);
    return BuildSummaryText(snap, vi);
}

uint32_t CosmeticStatusRevision(void) {
    return g_statusRev.load(std::memory_order_relaxed);
}

NSString *CosmeticSlotDisplayName(NSInteger slotId, BOOL vi) {
    const char *s = vi ? SlotLabelVI((int)slotId) : SlotLabelEN((int)slotId);
    return [NSString stringWithUTF8String:s];
}

static NSArray<NSDictionary *> *g_cachedCatalog = nil;
static NSString *g_cachedCatalogPath = nil;
static NSDate *g_cachedCatalogMtime = nil;

static NSArray<NSDictionary *> *LoadAllCatalogEntriesCached(void) {
    NSString *path = CatalogFindReadablePath();
    if (path.length == 0) return @[];
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:path error:nil];
    NSDate *mtime = attrs[NSFileModificationDate];
    if (g_cachedCatalog && [g_cachedCatalogPath isEqualToString:path] &&
        mtime && g_cachedCatalogMtime && [mtime isEqualToDate:g_cachedCatalogMtime]) {
        return g_cachedCatalog;
    }

    NSString *content = [NSString stringWithContentsOfFile:path encoding:NSUTF8StringEncoding error:nil];
    if (content.length == 0) return @[];

    NSArray<NSString *> *lines = [content componentsSeparatedByCharactersInSet:[NSCharacterSet newlineCharacterSet]];
    NSMutableArray<NSDictionary *> *arr = [NSMutableArray arrayWithCapacity:lines.count];
    for (NSString *line in lines) {
        if (line.length == 0) continue;
        NSArray<NSString *> *cols = [line componentsSeparatedByString:@"\t"];
        if (cols.count < 5) continue;
        uint32_t itemId = (uint32_t)strtoul(cols[0].UTF8String, nullptr, 10);
        NSInteger slot  = (NSInteger)strtol(cols[1].UTF8String, nullptr, 10);
        uint32_t setId  = (uint32_t)strtoul(cols[2].UTF8String, nullptr, 10);
        uint32_t avId   = (uint32_t)strtoul(cols[3].UTF8String, nullptr, 10);
        NSInteger rare  = (NSInteger)strtol(cols[4].UTF8String, nullptr, 10);
        NSString *nm    = (cols.count >= 6) ? cols[5] : @"";
        if (itemId <= 1000 || slot < kMinSlotId || slot > kMaxSlotId) continue;

        [arr addObject:@{
            @"itemId":   @(itemId),
            @"slot":     @(slot),
            @"setId":    @(setId),
            @"avatarId": @(avId),
            @"rare":     @(rare),
            @"name":     nm ?: @"",
        }];
    }
    g_cachedCatalog = arr;
    g_cachedCatalogPath = path;
    g_cachedCatalogMtime = mtime;
    return g_cachedCatalog;
}

NSInteger CosmeticCatalogTotalCount(void) {
    return (NSInteger)LoadAllCatalogEntriesCached().count;
}

BOOL CosmeticCatalogIsScanning(void) {
    return g_catalogScanning.load(std::memory_order_relaxed) ? YES : NO;
}

NSArray<NSDictionary *> *CosmeticLoadCatalogItems(NSInteger categoryFilter, NSString *searchQuery, BOOL vi) {
    (void)vi;
    NSArray<NSDictionary *> *all = LoadAllCatalogEntriesCached();
    if (all.count == 0) return @[];

    NSString *q = [searchQuery stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    BOOL hasQ = (q.length > 0);
    if (categoryFilter == 0 && !hasQ) {
        return all;
    }

    NSMutableArray<NSDictionary *> *filtered = [NSMutableArray array];
    for (NSDictionary *d in all) {
        NSInteger slot = [d[@"slot"] integerValue];
        if (categoryFilter != 0) {
            if (categoryFilter == 1) {
                if (slot != 1 && slot != 14) continue;
            } else if (categoryFilter == 8) {
                if (slot != 7 && slot != 8) continue;
            } else if (categoryFilter == 13) {
                if (slot != 2 && slot != 6 && slot != 13) continue;
            } else if (slot != categoryFilter) {
                continue;
            }
        }
        if (hasQ) {
            NSString *idStr = [d[@"itemId"] stringValue];
            NSString *nm = d[@"name"];
            BOOL hit = ([idStr rangeOfString:q options:NSCaseInsensitiveSearch].location != NSNotFound) ||
                       (nm.length > 0 && [nm rangeOfString:q options:NSCaseInsensitiveSearch].location != NSNotFound);
            if (!hit) continue;
        }
        [filtered addObject:d];
    }
    return filtered;
}

void CosmeticApplyCatalogItem(NSDictionary *itemDict, BOOL clearOtherSlotsForSet) {
    if (![itemDict isKindOfClass:[NSDictionary class]]) return;
    uint32_t itemId = [itemDict[@"itemId"] unsignedIntValue];
    int slot = [itemDict[@"slot"] intValue];
    uint32_t setId = [itemDict[@"setId"] unsignedIntValue];
    uint32_t avId = [itemDict[@"avatarId"] unsignedIntValue];
    if (itemId <= 1000 || slot < kMinSlotId || slot > kMaxSlotId) return;

    OutfitSnapshot snap = LoadSnapshotFromPrefs(false);
    if (avId > 1000) snap.avatarId = avId;

    if (slot == 12 || (setId > 1000 && clearOtherSlotsForSet)) {
        if (clearOtherSlotsForSet) {
            memset(snap.slots, 0, sizeof(snap.slots));
            snap.rawCount = 0;
        }
        snap.slots[slot] = itemId;
        AddUniqueRaw(snap, itemId);

        // Expand all matching pieces in the same setID from the catalog.
        uint32_t targetSet = (setId > 1000) ? setId : itemId;
        NSArray<NSDictionary *> *all = LoadAllCatalogEntriesCached();
        for (NSDictionary *entry in all) {
            uint32_t eSet = [entry[@"setId"] unsignedIntValue];
            if (eSet != targetSet) continue;
            int eSlot = [entry[@"slot"] intValue];
            uint32_t eId = [entry[@"itemId"] unsignedIntValue];
            if (eSlot >= kMinSlotId && eSlot <= kMaxSlotId && eId > 1000) {
                if (snap.slots[eSlot] == 0) snap.slots[eSlot] = eId;
                AddUniqueRaw(snap, eId);
            }
        }
    } else {
        snap.slots[slot] = itemId;
        // Rebuild rawIds cleanly from active slots so list never fills with stale replacements.
        snap.rawCount = 0;
        for (int s = kMinSlotId; s <= kMaxSlotId; ++s) {
            if (snap.slots[s] > 1000) AddUniqueRaw(snap, snap.slots[s]);
        }
    }

    SaveSnapshotToPrefs(snap, false);
    CosmeticRequestApply();
}
