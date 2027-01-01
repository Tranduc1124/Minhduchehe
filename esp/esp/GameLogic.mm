#import "GameLogic.h"
#import "offset.h"
#import "GameOffsets.h"
#import "Il2CppMatch.h"
#import "../DSMemory.h"
#import "../../app/KernelBoot.h"
#import "../../app/sources/MDShield.h"
#import "../../remote/RemoteCall.h"
#import <Foundation/Foundation.h>
#import <atomic>
#import <math.h>
#import <pthread.h>
#import <string.h>

extern uint64_t Moudule_Base;

#pragma mark - Function Game

static uint64_t ReadMatchGameFromGameFacadeStatics(uint64_t GameFacade_Static) {
    if (!isVaildPtr(GameFacade_Static)) return 0;
    // Prefer CurrentMatchGame; fall back CurrentGame.
    uint64_t matchGame = ReadAddr<uint64_t>(GameFacade_Static + (uint64_t)kCurrentMatchGame);
    if (isVaildPtr(matchGame)) return matchGame;
    matchGame = ReadAddr<uint64_t>(GameFacade_Static + (uint64_t)kCurrentGame);
    if (isVaildPtr(matchGame)) return matchGame;
    return 0;
}

// Il2CppClass.static_fields offset differs by runtime; try common slots.
static uint64_t ReadGameFacadeStatics(uint64_t typeInfo) {
    if (!isVaildPtr(typeInfo)) return 0;
    const uint64_t staticOffs[] = {
        (uint64_t)kTypeInfoStatics, // configured (0xB8)
        0xB8, 0xB0, 0xC0, 0xA8, 0x90, 0x88
    };
    for (size_t i = 0; i < sizeof(staticOffs) / sizeof(staticOffs[0]); i++) {
        uint64_t st = ReadAddr<uint64_t>(typeInfo + staticOffs[i]);
        if (!isVaildPtr(st)) continue;
        // Valid if either CurrentMatchGame or CurrentGame looks like a heap ptr.
        uint64_t mg = ReadAddr<uint64_t>(st + (uint64_t)kCurrentMatchGame);
        uint64_t cg = ReadAddr<uint64_t>(st + (uint64_t)kCurrentGame);
        if (isVaildPtr(mg) || isVaildPtr(cg)) return st;
    }
    return 0;
}

static uint64_t g_facadeCachedBase = 0;
static uint64_t g_facadeCachedOff = 0;
static uint32_t g_facadeProbeTick = 0;

static bool IsGameFacadeTypeInfo(uint64_t typeInfo, bool allowUnreadable) {
    if (!isVaildPtr(typeInfo)) return false;
    uint64_t namePtr = ReadAddr<uint64_t>(typeInfo + 0x10);
    if (!isVaildPtr(namePtr)) return allowUnreadable;
    char cname[32]{};
    if (!ds_read_str(namePtr, cname, sizeof(cname)) || cname[0] == '\0') return allowUnreadable;
    return strcmp(cname, "GameFacade") == 0;
}

uint64_t getMatchGame(uint64_t Moudule_Base) {
    if (!isVaildPtr((uintptr_t)Moudule_Base))
        return 0;

    if (g_facadeCachedBase != Moudule_Base) {
        g_facadeCachedBase = Moudule_Base;
        g_facadeCachedOff = 0;
        g_facadeProbeTick = 0;
    }

    uint64_t primary = (uint64_t)kGameFacadeTypeInfo;
    if (g_facadeCachedOff != 0) {
        uint64_t ti = ReadAddr<uint64_t>(Moudule_Base + g_facadeCachedOff);
        if (isVaildPtr(ti)) {
            uint64_t st = ReadGameFacadeStatics(ti);
            if (isVaildPtr(st)) {
                uint64_t mg = ReadMatchGameFromGameFacadeStatics(st);
                if (isVaildPtr(mg)) return mg;
                return 0;
            }
        }
        g_facadeCachedOff = 0;
    }

    uint64_t fastCandidates[] = {
        primary,
        0xB9FB3C0ULL, // target profile 1.135.1 VN
        0xBA0F5A8ULL, // target profile 1.135.1 Global
    };
    for (size_t i = 0; i < sizeof(fastCandidates) / sizeof(fastCandidates[0]); i++) {
        uint64_t off = fastCandidates[i];
        if (off == 0 || off > 0x20000000ULL) continue;
        bool seen = false;
        for (size_t j = 0; j < i; j++) {
            if (fastCandidates[j] == off) { seen = true; break; }
        }
        if (seen) continue;
        uint64_t typeInfo = ReadAddr<uint64_t>(Moudule_Base + off);
        if (!IsGameFacadeTypeInfo(typeInfo, off == primary)) continue;
        uint64_t statics = ReadGameFacadeStatics(typeInfo);
        if (!isVaildPtr(statics)) continue;
        g_facadeCachedOff = off;
        uint64_t matchGame = ReadMatchGameFromGameFacadeStatics(statics);
        if (isVaildPtr(matchGame)) return matchGame;
        return 0;
    }

    // Fallback scan rate-limited to ~2 Hz in lobby so failed candidate reads do not
    // flood vm_map_remote_page or trip degrade thresholds during match transitions.
    if ((g_facadeProbeTick++ % 30u) != 0u) return 0;

    uint64_t fallbackCandidates[] = {
        primary - 0x1000, primary + 0x1000,
        primary - 0x2000, primary + 0x2000,
        0xBFD8978ULL,
        0xC361EB0ULL,
        0xC3299C8ULL,
        0xC012848ULL,
    };
    for (size_t i = 0; i < sizeof(fallbackCandidates) / sizeof(fallbackCandidates[0]); i++) {
        uint64_t off = fallbackCandidates[i];
        if (off == 0 || off > 0x20000000ULL) continue;
        uint64_t typeInfo = ReadAddr<uint64_t>(Moudule_Base + off);
        if (!IsGameFacadeTypeInfo(typeInfo, false)) continue;
        uint64_t statics = ReadGameFacadeStatics(typeInfo);
        if (!isVaildPtr(statics)) continue;
        g_facadeCachedOff = off;
        uint64_t matchGame = ReadMatchGameFromGameFacadeStatics(statics);
        if (isVaildPtr(matchGame)) return matchGame;
    }

    return 0;
}

uint64_t getMatch(uint64_t matchgame) {
    if (!isVaildPtr((uintptr_t)matchgame)) return 0;
    return ReadAddr<uint64_t>(matchgame + kMatch);
}

uint64_t getLocalPlayer(uint64_t match) {
    if (!isVaildPtr((uintptr_t)match)) return 0;
    return ReadAddr<uint64_t>(match + kMatchLocalPlayer);
}

uint64_t CameraMain(uint64_t matchgame) {
    if (!isVaildPtr((uintptr_t)matchgame)) return 0;
    uint64_t CameraControllerManager = ReadAddr<uint64_t>(matchgame + kCameraControllerManager);
    if (!isVaildPtr((uintptr_t)CameraControllerManager)) return 0;
    return ReadAddr<uint64_t>(CameraControllerManager + kMainCamera);
}

// Atomic bulk read for 16 floats (64 bytes); never tear across 16 scalar
// reads during fast camera rotation.
static bool TipaReadMatrix16(uint64_t addr, float *out) {
    if (!addr || !out) return false;
    if (!_read((long)addr, out, 16 * (int)sizeof(float))) return false;
    for (int i = 0; i < 16; i++) {
        if (!isfinite(out[i])) return false;
    }
    return true;
}

static void TipaMultiply4x4(const float *P, const float *V, float *out) {
    for (int col = 0; col < 4; col++) {
        for (int row = 0; row < 4; row++) {
            float s = 0;
            for (int k = 0; k < 4; k++)
                s += P[k * 4 + row] * V[col * 4 + k];
            out[col * 4 + row] = s;
        }
    }
}

bool GetViewMatrixInto(uint64_t cameraMain, float *out16) {
    if (!out16 || !isVaildPtr((uintptr_t)cameraMain))
        return false;
    uint64_t v1 = ReadAddr<uint64_t>(cameraMain + kCameraInner);
    if (!isVaildPtr((uintptr_t)v1))
        return false;

    float V[16], P[16];
    // V and P are contiguous (0x80 and 0xC0) — read both in one contiguous
    // snapshot whenever adjacent so V and P cannot skew mid-rotation.
    if (kProjMatrixOff == kViewMatrixOff + (uint64_t)sizeof(float) * 16u) {
        float vpRaw[32];
        if (!_read((long)(v1 + kViewMatrixOff), vpRaw, (int)sizeof(vpRaw)))
            return false;
        for (int i = 0; i < 32; i++) {
            if (!isfinite(vpRaw[i])) return false;
        }
        memcpy(V, vpRaw, sizeof(V));
        memcpy(P, vpRaw + 16, sizeof(P));
    } else {
        if (!TipaReadMatrix16(v1 + kViewMatrixOff, V)) return false;
        if (!TipaReadMatrix16(v1 + kProjMatrixOff, P)) return false;
    }
    TipaMultiply4x4(P, V, out16);
    // Reject NaN / Inf / zeroed matrix.
    float sumAbs = 0.f;
    for (int i = 0; i < 16; i++) {
        if (!isfinite(out16[i])) return false;
        sumAbs += fabsf(out16[i]);
    }
    if (sumAbs < 1e-4f)
        return false;
    return true;
}

float* GetViewMatrix(uint64_t cameraMain) {
    static float matrix[16];
    if (!GetViewMatrixInto(cameraMain, matrix))
        return nullptr;
    return matrix;
}

bool IsAtLobby(uint64_t Moudule_Base) {
    if (!isVaildPtr((uintptr_t)Moudule_Base)) return true;
    // Use shared resolver (multi-offset + multi static_fields) so lobby detect
    // matches getMatchGame and does not false-lobby when TypeInfo moved slightly.
    uint64_t matchGame = getMatchGame(Moudule_Base);
    return !isVaildPtr(matchGame);
}

uint64_t getTransNode(uint64_t BodyPart) {
    if (!isVaildPtr((uintptr_t)BodyPart)) return 0;
    uint64_t node = ReadAddr<uint64_t>(BodyPart + kBodyPartTransNode);
    if (!isVaildPtr((uintptr_t)node)) return 0;
    return node;
}

// Dump stores ITransformNode* on Player. getPositionExt expects a Transform-like
// object and first reads +kTransformInner (0x10). Try:
//  1) node itself (works if node already has transform layout)
//  2) node->+0x10 (common ITransformNode -> Transform)
// Return the pointer that yields a non-zero world position.
// outPos, when non-null, receives the world position that PROVED the returned node
// was good. Resolving which object holds the matrix costs a full getPositionExt
// walk, and this function did that walk purely as a validity test and threw the
// answer away -- every caller then walked the same chain again to get it back.
// Returning it here halves the number of chain walks per bone.
//
// Equivalence is exact, not approximate. Each branch returns a node only when that
// node's own probe was non-zero, and a branch that falls through to `return inner`
// or `return node` is one whose probe WAS zero -- so a caller's re-walk of the
// result yields zero there too. Callers that passed outPos = nullptr are unaffected.
static uint64_t getBoneTrans(uint64_t player, uintptr_t nodeOffset, Vector3 *outPos) {
    if (outPos) *outPos = Vector3{0, 0, 0};
    if (!isVaildPtr((uintptr_t)player)) return 0;
    uint64_t BodyPart = ReadAddr<uint64_t>(player + nodeOffset);
    if (!isVaildPtr((uintptr_t)BodyPart)) return 0;
    uint64_t node = getTransNode(BodyPart); // BodyPart + kBodyPartTransNode (+0x10)
    if (!isVaildPtr((uintptr_t)node)) return 0;
    if (outPos) *outPos = getPositionExt(node);
    return node;
}

// Exactly `getPositionExt(getHead(player))` / `getPositionExt(getHip(player))`,
// in one chain walk instead of two. The double-walk spelling appeared 21 times in
// esp.mm; each one paid for getBoneTrans' validity walk and then repeated it.
Vector3 getHeadWorld(uint64_t player) {
    Vector3 v{0, 0, 0};
    getBoneTrans(player, kHeadNode, &v);
    return v;
}

Vector3 getNeckWorld(uint64_t player) {
    Vector3 v{0, 0, 0};
    getBoneTrans(player, kNeckNode, &v);
    return v;
}

Vector3 getChestWorld(uint64_t player) {
    Vector3 v{0, 0, 0};
    getBoneTrans(player, kChestNode, &v);
    return v;
}

Vector3 getSpineWorld(uint64_t player) {
    Vector3 v{0, 0, 0};
    getBoneTrans(player, kSpineNode, &v);
    return v;
}

Vector3 getHipWorld(uint64_t player) {
    Vector3 v{0, 0, 0};
    getBoneTrans(player, kHipNode, &v);
    return v;
}

uint64_t getHead(uint64_t player) {
    // FF dump: HeadNode 0x720, next slot 0x728 is HIP (kHipNode).
    // NEVER fall back to +0x8 — that made aim snap head→hip→head (chest jitter while firing).
    return getBoneTrans(player, kHeadNode, nullptr);
}

uint64_t getNeck(uint64_t player) {
    return getBoneTrans(player, kNeckNode, nullptr);
}

uint64_t getChest(uint64_t player) {
    return getBoneTrans(player, kChestNode, nullptr);
}

uint64_t getSpine(uint64_t player) {
    return getBoneTrans(player, kSpineNode, nullptr);
}

uint64_t getHip(uint64_t player) {
    return getBoneTrans(player, kHipNode, nullptr);
}

uint64_t getLeftAnkle(uint64_t player) {
    return getBoneTrans(player, kLeftAnkleNode, nullptr);
}

uint64_t getRightAnkle(uint64_t player) {
    return getBoneTrans(player, kRightAnkleNode, nullptr);
}

uint64_t getRightToeNode(uint64_t player) {
    return getBoneTrans(player, kRightToeNode, nullptr);
}

uint64_t getLeftToeNode(uint64_t player) {
    return getBoneTrans(player, kLeftToeNode, nullptr);
}
uint64_t getLeftShoulder(uint64_t player) {
    return getBoneTrans(player, kLeftShoulderNode, nullptr);
}

uint64_t getLeftElbow(uint64_t player) {
    return getBoneTrans(player, kLeftElbowNode, nullptr);
}

uint64_t getLeftHand(uint64_t player) {
    return getBoneTrans(player, kLeftHandNode, nullptr);
}

uint64_t getRightShoulder(uint64_t player) {
    return getBoneTrans(player, kRightShoulderNode, nullptr);
}

uint64_t getRightElbow(uint64_t player) {
    return getBoneTrans(player, kRightElbowNode, nullptr);
}

uint64_t getRightHand(uint64_t player) {
    return getBoneTrans(player, kRightHandNode, nullptr);
}

bool isLocalTeamMate(uint64_t localPlayer, uint64_t Player) {
    if (!isVaildPtr(localPlayer) || !isVaildPtr(Player)) return false;
    if (localPlayer == Player) return true;
    extern bool isAimIgnoreBot;
    const bool isBot = ReadAddr<uint8_t>(Player + (uint64_t)kIsClientBot) != 0;
    if (isBot && !isAimIgnoreBot) return false;
    COW_GamePlay_PlayerID_o myPlayerID = ReadAddr<COW_GamePlay_PlayerID_o>(localPlayer + kPlayerID);
    COW_GamePlay_PlayerID_o PlayerID = ReadAddr<COW_GamePlay_PlayerID_o>(Player + kPlayerID);
    int myTeamID = myPlayerID.m_TeamID;
    int TeamID = PlayerID.m_TeamID;
    if (myTeamID == 0 || TeamID == 0) return false;
    return myTeamID == TeamID;
}

bool isSamePlayerAsLocal(uint64_t localPlayer, uint64_t player) {
    if (!isVaildPtr(player)) return false;
    if (isVaildPtr(localPlayer)) {
        if (localPlayer == player) return true;
        uint64_t myUid = ReadAddr<uint64_t>(localPlayer + kUserID);
        uint64_t uid = ReadAddr<uint64_t>(player + kUserID);
        if (myUid != 0 && uid != 0 && myUid == uid) return true;
        COW_GamePlay_PlayerID_o myId = ReadAddr<COW_GamePlay_PlayerID_o>(localPlayer + kPlayerID);
        COW_GamePlay_PlayerID_o id = ReadAddr<COW_GamePlay_PlayerID_o>(player + kPlayerID);
        if (myId.m_Value != 0 && myId.m_Value == id.m_Value) return true;
    }
    return false;
}

// PRI DataPool on Player (dump-stable): pool @ 0x70, inner @ +0x10,
// entries base +0x20, stride 0x8, value @ +0x18. varID 0=CurHP, 1=MaxHP.
// Some seasons/build paths put a thin wrapper; try pool ptr alts + value size.
// Same walk, but it reports whether a value was actually READ.
//
// The distinction matters and nothing else in this file provides it. ReadAddr
// initialises to zero and ignores _read's return value, so a failed read and a
// legitimate zero are the same number. For HP that is not academic: the caller
// treats 0 as dead, and the acceptance test below is `i32 >= 0 && i32 <= 2000`,
// which a failed read passes by returning exactly 0.
//
// So a pawn whose HP page could not be mapped looked dead rather than unread, and
// the death filter wrote a two-second tombstone for it. Reads fail far more often
// in a crowded match, which is why this showed up only in one mode.
#include "GamePRI.h"

static bool ReadDataPoolVarOk(uint64_t player, int varID, int *outValue) {
    if (outValue) *outValue = 0;
    uint16_t u16 = 0;
    auto read = [](uint64_t addr, void *buf, size_t len) {
        return _read((long)addr, buf, (int)len);
    };
    auto valid = [](uint64_t addr) { return isVaildPtr((uintptr_t)addr); };
    if (!GamePRI::TryUInt16(player, varID, read, valid, u16)) return false;
    if (varID <= 1 && u16 > 10000) return false;
    if (outValue) *outValue = (int)u16;
    return true;
}

static int ReadDataPoolVar(uint64_t player, int varID) {
    int v = 0;
    ReadDataPoolVarOk(player, varID, &v);
    return v;
}

// True only when the HP was actually read. False means "could not tell", which is
// NOT the same as 0 -- 0 is a legitimate reading for a dead player.
bool get_CurHPOk(uint64_t player, int *outHp) {
    int cur = 0, maxHp = 0;
    auto read = [](uint64_t addr, void *buf, size_t len) {
        return _read((long)addr, buf, (int)len);
    };
    auto valid = [](uint64_t addr) { return isVaildPtr((uintptr_t)addr); };
    if (GamePRI::SnapshotHP(player, read, valid, cur, maxHp)) {
        if (outHp) *outHp = cur;
        return true;
    }
    return ReadDataPoolVarOk(player, 0, outHp);
}

bool get_MaxHPOk(uint64_t player, int *outHp) {
    int cur = 0, maxHp = 0;
    auto read = [](uint64_t addr, void *buf, size_t len) {
        return _read((long)addr, buf, (int)len);
    };
    auto valid = [](uint64_t addr) { return isVaildPtr((uintptr_t)addr); };
    if (GamePRI::SnapshotHP(player, read, valid, cur, maxHp)) {
        if (outHp) *outHp = maxHp;
        return true;
    }
    return false;
}

int GetDataUInt16(uint64_t player, int varID) {
    return ReadDataPoolVar(player, varID);
}

void SetDataUInt16(uint64_t player, int varID, uint16_t value) {
    if (!isVaildPtr(player)) return;
    uint64_t IPRIDataPool = ReadAddr<uint64_t>(player + (kDataPool ? kDataPool : 0x70));
    if (!isVaildPtr(IPRIDataPool)) return;
    uint64_t v2 = ReadAddr<uint64_t>(IPRIDataPool + (kDataPoolInner ? kDataPoolInner : 0x10));
    if (!isVaildPtr(v2)) return;
    uint64_t v4 = ReadAddr<uint64_t>(v2 + (kDataPoolEntryStride ? kDataPoolEntryStride : 0x8) * (uint64_t)varID
                                     + (kDataPoolEntriesBase ? kDataPoolEntriesBase : 0x20));
    if (!isVaildPtr(v4)) return;
    WriteAddr<uint16_t>(v4 + (kDataPoolValue ? kDataPoolValue : 0x18), value);
}

int get_CurHP(uint64_t Player) {
    return ReadDataPoolVar(Player, 0);
}

int get_MaxHP(uint64_t Player) {
    int maxHp = 0;
    return get_MaxHPOk(Player, &maxHp) ? maxHp : 0;
}

void EnableFastReload(uint64_t localPlayerPawn, bool isEnabled, float speedMult) {
    static bool s_fastReloadWasEnabled = false;
    static uint64_t s_fastReloadLastAttrs = 0;
    if (!isEnabled && !s_fastReloadWasEnabled) return;
    if (!isVaildPtr(localPlayerPawn)) return;
    // PlayerAttributes: FF 0x7E8 (kPlayerAttributes)
    uint64_t attrsOff = kPlayerAttributes ? kPlayerAttributes : 0x7E8;
    uint64_t attrs = ReadAddr<uint64_t>(localPlayerPawn + attrsOff);
    if (!isVaildPtr(attrs)) return;
    uint64_t reloadNoConsumeOff = kAttrsReloadNoConsumeAmmo ? kAttrsReloadNoConsumeAmmo : 0x110;
    uint64_t shootNoReloadOff = kAttrsShootNoReload ? kAttrsShootNoReload : 0x111;
    if (!isEnabled) {
        if (s_fastReloadWasEnabled && attrs == s_fastReloadLastAttrs) {
            WriteAddr<bool>(attrs + reloadNoConsumeOff, false);
            WriteAddr<bool>(attrs + shootNoReloadOff, false);
        }
        s_fastReloadWasEnabled = false;
        s_fastReloadLastAttrs = 0;
        return;
    }
    WriteAddr<bool>(attrs + reloadNoConsumeOff, true); // ReloadNoConsumeAmmoclip
    WriteAddr<bool>(attrs + shootNoReloadOff, true);   // ShootNoReload
    s_fastReloadWasEnabled = true;
    s_fastReloadLastAttrs = attrs;
    (void)speedMult;
}

// EAimAssist dump: AllOn=0, OffOnSighting=1, AllOff=2
enum : int32_t {
    kEAimAssistAllOn = 0,
    kEAimAssistOffOnSighting = 1,
    kEAimAssistAllOff = 2,
};

// Soft-zero ONLY the two dump-confirmed chest-magnet static scales.
// Never spray-write AA object instances or unknown static slots — that caused
// FreeFire SIGSEGV (bad ptr ~0x100000000) after writing m_AimAssist+0x10..0x40.
// Save originals so wall-off restore can put vanilla AA back (without this,
// Aim Behind Wall ON zeroed strength forever → aimbot/assist felt broken after OFF).
static uint64_t g_savedAaStaticsAddr = 0;
static uint64_t g_cachedAaStaticsBase = 0;
static uint32_t g_aaDisableTick = 0;
static float g_savedAaStaticA = 1.0f;
static float g_savedAaStaticB = 1.0f;
static bool g_aaStaticsSaved = false;
static bool g_aaStaticsZeroed = false;

static uint64_t ResolveAimAssistStatics(void) {
    if (Moudule_Base == 0 || Moudule_Base == (uint64_t)-1) return 0;
    if (g_cachedAaStaticsBase == Moudule_Base && isVaildPtr(g_savedAaStaticsAddr)) {
        return g_savedAaStaticsAddr;
    }
    uint64_t typeInfo = ReadAddr<uint64_t>(Moudule_Base + kAimAssistTypeInfo);
    if (!isVaildPtr(typeInfo)) return 0;
    uint64_t namePtr = ReadAddr<uint64_t>(typeInfo + 0x10);
    if (isVaildPtr(namePtr)) {
        char cname[32]{};
        if (ds_read_str(namePtr, cname, sizeof(cname)) && cname[0] != '\0') {
            char expNormal[32]{};
            char expMax[32]{};
            MD_OBF_CSTR("OJEPLDGCFEF", expNormal);
            MD_OBF_CSTR("KBCJOEFJEFJ", expMax);
            if (strcmp(cname, expNormal) != 0 && strcmp(cname, expMax) != 0) {
                return 0;
            }
        }
    }
    uint64_t statics = ReadAddr<uint64_t>(typeInfo + kTypeInfoStatics);
    if (!isVaildPtr(statics)) {
        const uint64_t offs[] = {0xB8, 0xB0, 0xC0, 0xA8};
        for (size_t i = 0; i < 4 && !isVaildPtr(statics); i++) {
            statics = ReadAddr<uint64_t>(typeInfo + offs[i]);
        }
    }
    if (isVaildPtr(statics)) {
        g_cachedAaStaticsBase = Moudule_Base;
        return statics;
    }
    return 0;
}

static void SoftZeroAimAssistStrength(void) {
    uint64_t statics = ResolveAimAssistStatics();
    if (!statics) return;

    float a = ReadAddr<float>(statics + kAaStaticKnolgmjlcef);
    float b = ReadAddr<float>(statics + kAaStaticNfkcllpalej);
    if (!g_aaStaticsSaved || g_savedAaStaticsAddr != statics) {
        g_savedAaStaticsAddr = statics;
        g_savedAaStaticA = (isfinite(a) && a > 0.001f && a < 100.0f) ? a : 1.0f;
        g_savedAaStaticB = (isfinite(b) && b > 0.001f && b < 100.0f) ? b : 1.0f;
        g_aaStaticsSaved = true;
    }

    if (!isfinite(a) || fabsf(a) >= 1e-6f) {
        WriteAddr<float>(statics + kAaStaticKnolgmjlcef, 0.0f);
    }
    if (!isfinite(b) || fabsf(b) >= 1e-6f) {
        WriteAddr<float>(statics + kAaStaticNfkcllpalej, 0.0f);
    }
    g_aaStaticsZeroed = true;
}

static void SoftRestoreAimAssistStrength(void) {
    if (!g_aaStaticsZeroed && !g_aaStaticsSaved) return;
    uint64_t statics = ResolveAimAssistStatics();
    if (!statics) statics = g_savedAaStaticsAddr;
    if (!isVaildPtr(statics)) return;

    float a = g_aaStaticsSaved ? g_savedAaStaticA : 1.0f;
    float b = g_aaStaticsSaved ? g_savedAaStaticB : 1.0f;
    if (!isfinite(a) || a <= 0.001f || a > 100.0f) a = 1.0f;
    if (!isfinite(b) || b <= 0.001f || b > 100.0f) b = 1.0f;
    WriteAddr<float>(statics + kAaStaticKnolgmjlcef, a);
    WriteAddr<float>(statics + kAaStaticNfkcllpalej, b);
    g_aaStaticsZeroed = false;
    g_aaStaticsSaved = false;
    g_savedAaStaticsAddr = 0;
}

// Player.AEMKEONCNGA (EAimAssist enum): AllOn=0, OffOnSighting=1, AllOff=2.
static uint64_t g_aaModeTargetPawn = 0;
static int32_t g_savedEAimAssistMode = kEAimAssistAllOn;
static bool g_eAimAssistModeSaved = false;
static bool g_defaultAADisabled = false;

static inline bool ReadValidatedEAimAssistSlot(uint64_t localPlayerPawn, uint64_t modeOff, int32_t &outMode) {
    if (!isVaildPtr(localPlayerPawn) || modeOff == 0) return false;
    uint64_t qVal = ReadAddr<uint64_t>(localPlayerPawn + modeOff);
    // Reject pointer-like 64-bit values to guarantee we never clobber an object reference.
    if (isVaildPtr(qVal)) return false;
    int32_t mode = (int32_t)(qVal & 0xFFFFFFFFULL);
    if (mode < kEAimAssistAllOn || mode > kEAimAssistAllOff) return false;
    outMode = mode;
    return true;
}

static void ClearWeaponCombatSavedStateLocked(void);

void ResetGameLogicProcessState(void) {
    g_facadeCachedOff = 0;
    g_facadeProbeTick = 0;
    g_savedAaStaticsAddr = 0;
    g_cachedAaStaticsBase = 0;
    g_aaDisableTick = 0;
    g_aaStaticsSaved = false;
    g_aaStaticsZeroed = false;
    g_aaModeTargetPawn = 0;
    g_savedEAimAssistMode = kEAimAssistAllOn;
    g_eAimAssistModeSaved = false;
    g_defaultAADisabled = false;
    ClearWeaponCombatSavedStateLocked();
}

void DisableGameDefaultAimAssist(uint64_t localPlayerPawn, bool disable) {
    const uint64_t modeOff = kEAimAssistMode;
    if (disable) {
        if (g_defaultAADisabled && g_aaStaticsZeroed &&
            g_aaModeTargetPawn == localPlayerPawn &&
            ((++g_aaDisableTick) & 15u) != 0u) {
            return;
        }
        SoftZeroAimAssistStrength();
        int32_t curMode = kEAimAssistAllOn;
        if (ReadValidatedEAimAssistSlot(localPlayerPawn, modeOff, curMode)) {
            if (!g_eAimAssistModeSaved || g_aaModeTargetPawn != localPlayerPawn) {
                g_aaModeTargetPawn = localPlayerPawn;
                g_savedEAimAssistMode = (curMode != kEAimAssistAllOff) ? curMode : kEAimAssistAllOn;
                g_eAimAssistModeSaved = true;
            }
            if (curMode != kEAimAssistAllOff) {
                WriteAddr<int32_t>(localPlayerPawn + modeOff, kEAimAssistAllOff);
            }
        }
        g_defaultAADisabled = true;
        return;
    }

    if (g_defaultAADisabled || g_aaStaticsZeroed || g_aaStaticsSaved) {
        SoftRestoreAimAssistStrength();
    }
    if (g_eAimAssistModeSaved && isVaildPtr(localPlayerPawn) && g_aaModeTargetPawn == localPlayerPawn) {
        int32_t curMode = kEAimAssistAllOn;
        if (ReadValidatedEAimAssistSlot(localPlayerPawn, modeOff, curMode)) {
            int32_t restoreMode = (g_savedEAimAssistMode >= kEAimAssistAllOn && g_savedEAimAssistMode <= kEAimAssistAllOff)
                ? g_savedEAimAssistMode : kEAimAssistAllOn;
            if (curMode != restoreMode) {
                WriteAddr<int32_t>(localPlayerPawn + modeOff, restoreMode);
            }
        }
    }
    g_aaModeTargetPawn = 0;
    g_savedEAimAssistMode = kEAimAssistAllOn;
    g_defaultAADisabled = false;
    g_eAimAssistModeSaved = false;
}

// --- Reversible weapon & combat state controls (verified against 1.135.1) ---
namespace {

enum ModFeatureTag : uint8_t {
    kTagDispersion  = 0,
    kTagDualWeapon  = 1,
    kTagFastSwitch  = 2,
    kTagFastMedkit  = 3,
    kTagCount       = 4,
};

constexpr size_t kMaxSavedBools   = 512;
constexpr size_t kMaxSavedFloats  = 768;
constexpr size_t kMaxSavedInts    = 64;
constexpr size_t kMaxSavedCurves  = 96;
constexpr size_t kMaxCurveElems   = 64;
constexpr size_t kMaxTrackedItems = 8;

struct SavedBoolSlot  { uint8_t tag; uint64_t addr; uint8_t origVal; };
struct SavedFloatSlot { uint8_t tag; uint64_t addr; float origVal; };
struct SavedIntSlot   { uint8_t tag; uint64_t addr; int32_t origVal; };
struct SavedCurveSlot {
    uint8_t tag;
    uint64_t arrPtr;
    uint64_t arrKlass;
    uint32_t len;
    float origVals[kMaxCurveElems];
};

static pthread_mutex_t g_stateMtx = PTHREAD_MUTEX_INITIALIZER;
static SavedBoolSlot  g_savedBools[kMaxSavedBools];
static size_t         g_savedBoolCount = 0;
static SavedFloatSlot g_savedFloats[kMaxSavedFloats];
static size_t         g_savedFloatCount = 0;
static SavedIntSlot   g_savedInts[kMaxSavedInts];
static size_t         g_savedIntCount = 0;
static SavedCurveSlot g_savedCurves[kMaxSavedCurves];
static size_t         g_savedCurveCount = 0;

static uint64_t g_lastMatchByTag[kTagCount] = {0};
static bool     g_tagActive[kTagCount] = {false};
static uint64_t g_lastDispActiveWeapon = 0;
static uint64_t g_lastDispAttrs = 0;
static uint32_t g_dispThrottleTick = 0;
static uint64_t g_lastCombatActiveWeapon = 0;
static uint32_t g_combatThrottleTick = 0;
static uint64_t g_lastMedkitActiveWeapon = 0;
static uint32_t g_medkitThrottleTick = 0;
static std::atomic<uint32_t> g_activeModMask{0};

static void RefreshActiveMaskLocked(void) {
    uint32_t mask = 0;
    for (size_t t = 0; t < kTagCount; t++) {
        if (g_tagActive[t]) mask |= (1u << t);
    }
    for (size_t i = 0; i < g_savedBoolCount; i++)  mask |= (1u << g_savedBools[i].tag);
    for (size_t i = 0; i < g_savedFloatCount; i++) mask |= (1u << g_savedFloats[i].tag);
    for (size_t i = 0; i < g_savedIntCount; i++)   mask |= (1u << g_savedInts[i].tag);
    for (size_t i = 0; i < g_savedCurveCount; i++) mask |= (1u << g_savedCurves[i].tag);
    g_activeModMask.store(mask, std::memory_order_relaxed);
}

static void StateSaveAndSetBool(uint8_t tag, uint64_t addr, uint8_t val) {
    if (!isVaildPtr(addr)) return;
    uint8_t cur = ReadAddr<uint8_t>(addr);
    if (cur == val) return;
    for (size_t i = 0; i < g_savedBoolCount; i++) {
        if (g_savedBools[i].tag == tag && g_savedBools[i].addr == addr) {
            WriteAddr<uint8_t>(addr, val);
            return;
        }
    }
    if (g_savedBoolCount < kMaxSavedBools) {
        g_savedBools[g_savedBoolCount++] = {tag, addr, cur};
        WriteAddr<uint8_t>(addr, val);
    }
}

static void StateSaveAndSetFloat(uint8_t tag, uint64_t addr, float val) {
    if (!isVaildPtr(addr)) return;
    float cur = ReadAddr<float>(addr);
    if (!isfinite(cur) || fabsf(cur - val) < 1e-6f) return;
    for (size_t i = 0; i < g_savedFloatCount; i++) {
        if (g_savedFloats[i].tag == tag && g_savedFloats[i].addr == addr) {
            WriteAddr<float>(addr, val);
            return;
        }
    }
    if (g_savedFloatCount < kMaxSavedFloats) {
        g_savedFloats[g_savedFloatCount++] = {tag, addr, cur};
        WriteAddr<float>(addr, val);
    }
}

static void StateSaveAndSetFloatInRange(uint8_t tag, uint64_t addr, float val, float minCur, float maxCur) {
    if (!isVaildPtr(addr)) return;
    float cur = ReadAddr<float>(addr);
    if (!isfinite(cur) || fabsf(cur - val) < 1e-6f) return;
    bool alreadySaved = false;
    for (size_t i = 0; i < g_savedFloatCount; i++) {
        if (g_savedFloats[i].tag == tag && g_savedFloats[i].addr == addr) {
            alreadySaved = true;
            break;
        }
    }
    if (!alreadySaved && (cur < minCur || cur > maxCur)) return;
    StateSaveAndSetFloat(tag, addr, val);
}

static void StateSaveAndSetIntInRange(uint8_t tag, uint64_t addr, int32_t val, int32_t minCur, int32_t maxCur) {
    if (!isVaildPtr(addr)) return;
    int32_t cur = ReadAddr<int32_t>(addr);
    if (cur == val) return;
    for (size_t i = 0; i < g_savedIntCount; i++) {
        if (g_savedInts[i].tag == tag && g_savedInts[i].addr == addr) {
            WriteAddr<int32_t>(addr, val);
            return;
        }
    }
    if (cur < minCur || cur > maxCur) return;
    if (g_savedIntCount < kMaxSavedInts) {
        g_savedInts[g_savedIntCount++] = {tag, addr, cur};
        WriteAddr<int32_t>(addr, val);
    }
}

static void StateSaveAndZeroCurve(uint8_t tag, uint64_t arrFieldAddr) {
    if (!isVaildPtr(arrFieldAddr)) return;
    uint64_t arrPtr = ReadAddr<uint64_t>(arrFieldAddr);
    if (!isVaildPtr(arrPtr)) return;
    uint64_t maxLenOff = kIl2CppArrayMaxLength ? (uint64_t)kIl2CppArrayMaxLength : 0x18ULL;
    uint64_t itemsOff  = kIl2CppArrayItems ? (uint64_t)kIl2CppArrayItems : 0x20ULL;
    uint32_t rawLen = ReadAddr<uint32_t>(arrPtr + maxLenOff);
    if (rawLen == 0 || rawLen > 2048) return;
    uint32_t len = rawLen > (uint32_t)kMaxCurveElems ? (uint32_t)kMaxCurveElems : rawLen;

    size_t idx = g_savedCurveCount;
    bool existing = false;
    for (size_t i = 0; i < g_savedCurveCount; i++) {
        if (g_savedCurves[i].tag == tag && g_savedCurves[i].arrPtr == arrPtr) {
            idx = i;
            existing = true;
            break;
        }
    }
    if (!existing) {
        if (g_savedCurveCount >= kMaxSavedCurves) return;
        uint64_t arrKlass = ReadAddr<uint64_t>(arrPtr);
        if (!isVaildPtr(arrKlass)) return;
        float buf[kMaxCurveElems];
        if (!_read((long)(arrPtr + itemsOff), buf, (int)(len * sizeof(float)))) return;
        for (uint32_t i = 0; i < len; i++) {
            if (!isfinite(buf[i])) return;
        }
        g_savedCurves[idx].tag = tag;
        g_savedCurves[idx].arrPtr = arrPtr;
        g_savedCurves[idx].arrKlass = arrKlass;
        g_savedCurves[idx].len = len;
        memcpy(g_savedCurves[idx].origVals, buf, len * sizeof(float));
        g_savedCurveCount++;
    }
    for (uint32_t i = 0; i < g_savedCurves[idx].len; i++) {
        uint64_t elemAddr = arrPtr + itemsOff + (uint64_t)i * sizeof(float);
        float cur = ReadAddr<float>(elemAddr);
        if (isfinite(cur) && cur != 0.0f) {
            WriteAddr<float>(elemAddr, 0.0f);
        }
    }
}

template <typename SlotT>
static void CompactTagSlots(SlotT *slots, size_t *count, uint8_t tag) {
    size_t w = 0;
    for (size_t r = 0; r < *count; r++) {
        if (slots[r].tag != tag) {
            if (w != r) slots[w] = slots[r];
            w++;
        }
    }
    *count = w;
}

static void StateClearTagLocked(uint8_t tag) {
    CompactTagSlots(g_savedBools, &g_savedBoolCount, tag);
    CompactTagSlots(g_savedFloats, &g_savedFloatCount, tag);
    CompactTagSlots(g_savedInts, &g_savedIntCount, tag);
    CompactTagSlots(g_savedCurves, &g_savedCurveCount, tag);
    g_tagActive[tag] = false;
    g_lastMatchByTag[tag] = 0;
    if (tag == kTagDispersion) {
        g_lastDispActiveWeapon = 0;
        g_lastDispAttrs = 0;
        g_dispThrottleTick = 0;
    } else if (tag == kTagFastSwitch || tag == kTagDualWeapon) {
        if (!g_tagActive[kTagDualWeapon] && !g_tagActive[kTagFastSwitch]) {
            g_lastCombatActiveWeapon = 0;
            g_combatThrottleTick = 0;
        }
    } else if (tag == kTagFastMedkit) {
        g_lastMedkitActiveWeapon = 0;
        g_medkitThrottleTick = 0;
    }
    RefreshActiveMaskLocked();
}

static void StateRestoreTagLocked(uint8_t tag) {
    uint64_t maxLenOff = kIl2CppArrayMaxLength ? (uint64_t)kIl2CppArrayMaxLength : 0x18ULL;
    uint64_t itemsOff  = kIl2CppArrayItems ? (uint64_t)kIl2CppArrayItems : 0x20ULL;
    for (size_t i = 0; i < g_savedBoolCount; i++) {
        if (g_savedBools[i].tag == tag && isVaildPtr(g_savedBools[i].addr)) {
            WriteAddr<uint8_t>(g_savedBools[i].addr, g_savedBools[i].origVal);
        }
    }
    for (size_t i = 0; i < g_savedFloatCount; i++) {
        if (g_savedFloats[i].tag == tag && isVaildPtr(g_savedFloats[i].addr)) {
            WriteAddr<float>(g_savedFloats[i].addr, g_savedFloats[i].origVal);
        }
    }
    for (size_t i = 0; i < g_savedIntCount; i++) {
        if (g_savedInts[i].tag == tag && isVaildPtr(g_savedInts[i].addr)) {
            WriteAddr<int32_t>(g_savedInts[i].addr, g_savedInts[i].origVal);
        }
    }
    for (size_t i = 0; i < g_savedCurveCount; i++) {
        if (g_savedCurves[i].tag != tag) continue;
        uint64_t arrPtr = g_savedCurves[i].arrPtr;
        if (!isVaildPtr(arrPtr)) continue;
        if (g_savedCurves[i].arrKlass != 0 && ReadAddr<uint64_t>(arrPtr) != g_savedCurves[i].arrKlass) continue;
        if (ReadAddr<uint32_t>(arrPtr + maxLenOff) < g_savedCurves[i].len) continue;
        for (uint32_t j = 0; j < g_savedCurves[i].len; j++) {
            WriteAddr<float>(arrPtr + itemsOff + (uint64_t)j * sizeof(float),
                             g_savedCurves[i].origVals[j]);
        }
    }
    StateClearTagLocked(tag);
}

static bool IsOwnedWeapon(uint64_t weapon, uint64_t localPlayerPawn) {
    if (!isVaildPtr(weapon) || !isVaildPtr(localPlayerPawn)) return false;
    if (kWeaponOwner == 0) return false;
    return ReadAddr<uint64_t>(weapon + (uint64_t)kWeaponOwner) == localPlayerPawn;
}

static void ZeroGunFeelProfile(uint64_t profile) {
    if (!isVaildPtr(profile)) return;
    if (!GameOffsetsCheckObjectClass(profile, "WeaponGunFeelProfileData")) return;

    static const uint64_t kCurveOffs[] = {
        0x10, 0x38, 0x40, 0x48, 0x50, 0x58, 0x60, 0x68, 0x70, 0x78, 0x80,
    };
    for (size_t i = 0; i < sizeof(kCurveOffs) / sizeof(kCurveOffs[0]); i++) {
        StateSaveAndZeroCurve(kTagDispersion, profile + kCurveOffs[i]);
    }

    static const uint64_t kFloatOffs[] = {
        0x88, 0x8C, 0x90, 0xB8, 0xBC, 0xE0, 0xE4,
        0x110, 0x114, 0x118, 0x11C,
        0x124, 0x128, 0x12C, 0x130, 0x134, 0x138, 0x13C, 0x140, 0x144, 0x148,
        0x150, 0x154, 0x158, 0x15C, 0x160, 0x164, 0x168, 0x16C, 0x170,
        0x174, 0x178, 0x17C, 0x180, 0x184, 0x188, 0x18C, 0x190, 0x194, 0x198, 0x19C,
        0x1A8, 0x1B0, 0x1B4, 0x1B8, 0x1BC, 0x1C0, 0x1C4, 0x1C8, 0x1CC,
        0x1D0, 0x1D4, 0x1D8, 0x1DC, 0x1E0, 0x1E4, 0x1E8, 0x1EC, 0x1F0, 0x1F4, 0x1F8,
        0x200, 0x208, 0x20C, 0x210,
    };
    for (size_t i = 0; i < sizeof(kFloatOffs) / sizeof(kFloatOffs[0]); i++) {
        StateSaveAndSetFloat(kTagDispersion, profile + kFloatOffs[i], 0.0f);
    }

    static const uint64_t kBoolOffs[] = {
        0x214, 0x215, 0x216, 0x217, 0x218, 0x21A, 0x21C,
    };
    for (size_t i = 0; i < sizeof(kBoolOffs) / sizeof(kBoolOffs[0]); i++) {
        StateSaveAndSetBool(kTagDispersion, profile + kBoolOffs[i], 0);
    }
}

static uint64_t ReadValidatedRepItem(uint64_t weapon) {
    if (kWeaponRepItem == 0 || kRepFireInterval == 0) return 0;
    uint64_t rep = ReadAddr<uint64_t>(weapon + (uint64_t)kWeaponRepItem);
    if (!isVaildPtr(rep)) return 0;
    float fi = ReadAddr<float>(rep + (uint64_t)kRepFireInterval);
    if (!isfinite(fi) || fi < 0.01f || fi > 5.0f) return 0;
    return rep;
}

static void ZeroWeaponDispersionFields(uint64_t weapon, uint64_t localPlayerPawn) {
    if (!IsOwnedWeapon(weapon, localPlayerPawn)) return;

    const uint64_t csvData = (kWeaponCsvData != 0)
        ? ReadAddr<uint64_t>(weapon + (uint64_t)kWeaponCsvData) : 0;
    const uint64_t profile = (kWeaponGunFeelProfile != 0)
        ? ReadAddr<uint64_t>(weapon + (uint64_t)kWeaponGunFeelProfile) : 0;
    if (kWeaponCsvData != 0 && (isVaildPtr(csvData) || isVaildPtr(profile))) {
        StateSaveAndSetFloatInRange(kTagDispersion, weapon + 0x110ULL, 0.0f, 0.0001f, 50.0f); // ScatterMax
        StateSaveAndSetFloatInRange(kTagDispersion, weapon + 0x124ULL, 0.0f, 0.0001f, 50.0f); // ScatterSpeed
        StateSaveAndSetFloatInRange(kTagDispersion, weapon + 0x128ULL, 0.0f, 0.0001f, 50.0f); // ScatterSpeedCrouch
        StateSaveAndSetFloatInRange(kTagDispersion, weapon + 0x12CULL, 0.0f, 0.0001f, 50.0f); // MinScatter
        StateSaveAndSetFloatInRange(kTagDispersion, weapon + 0x13CULL, 0.0f, 0.0001f, 50.0f); // ScatterMove
    }

    if (isVaildPtr(profile)) {
        ZeroGunFeelProfile(profile);
    }
    if (kWeaponGunFeelCtrl != 0) {
        const uint64_t gunFeelCtrl = ReadAddr<uint64_t>(weapon + (uint64_t)kWeaponGunFeelCtrl);
        if (isVaildPtr(gunFeelCtrl)) {
            ZeroGunFeelProfile(ReadAddr<uint64_t>(gunFeelCtrl + 0x18ULL));
            ZeroGunFeelProfile(ReadAddr<uint64_t>(gunFeelCtrl + 0x20ULL));
        }
    }

    const uint64_t rep = ReadValidatedRepItem(weapon);
    if (rep != 0) {
        if (kRepScatterMax)   StateSaveAndSetFloatInRange(kTagDispersion, rep + (uint64_t)kRepScatterMax,   0.0f, 0.0001f, 50.0f);
        if (kRepScatterSpeed) StateSaveAndSetFloatInRange(kTagDispersion, rep + (uint64_t)kRepScatterSpeed, 0.0f, 0.0001f, 50.0f);
        if (kRepScatterMove)  StateSaveAndSetFloatInRange(kTagDispersion, rep + (uint64_t)kRepScatterMove,  0.0f, 0.0001f, 50.0f);
    }
}

static void ZeroScaleObject(uint64_t scaleObj) {
    if (!isVaildPtr(scaleObj)) return;
    if (!isVaildPtr(ReadAddr<uint64_t>(scaleObj))) return;
    if (!isVaildPtr(ReadAddr<uint64_t>(scaleObj + 0x10ULL))) return;
    const uint64_t accOffs[] = {
        (uint64_t)kScaleAccumA, (uint64_t)kScaleAccumB, (uint64_t)kScaleAccumC,
        (uint64_t)kScaleAccumD, (uint64_t)kScaleAccumE,
    };
    for (size_t i = 0; i < sizeof(accOffs) / sizeof(accOffs[0]); i++) {
        if (accOffs[i]) StateSaveAndSetFloatInRange(kTagDispersion, scaleObj + accOffs[i], 0.0f, -10.0f, 100.0f);
    }
}

static void CollectLocalWeapons(uint64_t localPlayerPawn, uint64_t *outWeapons, size_t *outCount) {
    *outCount = 0;
    if (!isVaildPtr(localPlayerPawn)) return;
    auto pushUnique = [&](uint64_t w) {
        if (!isVaildPtr(w)) return;
        for (size_t i = 0; i < *outCount; i++) {
            if (outWeapons[i] == w) return;
        }
        if (*outCount < kMaxTrackedItems) {
            outWeapons[(*outCount)++] = w;
        }
    };

    if (kActiveWeapon != 0) {
        pushUnique(ReadAddr<uint64_t>(localPlayerPawn + (uint64_t)kActiveWeapon));
    }
    if (kRuntimeWeapon != 0) {
        pushUnique(ReadAddr<uint64_t>(localPlayerPawn + (uint64_t)kRuntimeWeapon));
    }
    if (kWeaponHolder != 0) {
        uint64_t holder = ReadAddr<uint64_t>(localPlayerPawn + (uint64_t)kWeaponHolder);
        if (isVaildPtr(holder)) {
            if (kHolderActiveWeapon != 0) {
                pushUnique(ReadAddr<uint64_t>(holder + (uint64_t)kHolderActiveWeapon));
            }
            if (kHolderWeaponArray != 0) {
                uint64_t arr = ReadAddr<uint64_t>(holder + (uint64_t)kHolderWeaponArray);
                if (isVaildPtr(arr)) {
                    uint64_t maxLenOff = kIl2CppArrayMaxLength ? (uint64_t)kIl2CppArrayMaxLength : 0x18ULL;
                    uint64_t itemsOff  = kIl2CppArrayItems ? (uint64_t)kIl2CppArrayItems : 0x20ULL;
                    uint32_t len = ReadAddr<uint32_t>(arr + maxLenOff);
                    if (len > 0 && len <= 12) {
                        for (uint32_t i = 0; i < len; i++) {
                            pushUnique(ReadAddr<uint64_t>(arr + itemsOff + (uint64_t)i * 8ULL));
                        }
                    }
                }
            }
        }
    }
}

static void HandleTagDisableOrMatchChange(uint8_t tag, uint64_t matchGame) {
    if (matchGame == 0 || (g_lastMatchByTag[tag] != 0 && matchGame != g_lastMatchByTag[tag])) {
        StateClearTagLocked(tag);
    } else {
        StateRestoreTagLocked(tag);
    }
}

} // namespace

static void ClearWeaponCombatSavedStateLocked(void) {
    pthread_mutex_lock(&g_stateMtx);
    g_savedBoolCount = 0;
    g_savedFloatCount = 0;
    g_savedIntCount = 0;
    g_savedCurveCount = 0;
    for (size_t t = 0; t < kTagCount; t++) {
        g_tagActive[t] = false;
        g_lastMatchByTag[t] = 0;
    }
    g_lastDispActiveWeapon = 0;
    g_lastDispAttrs = 0;
    g_dispThrottleTick = 0;
    g_lastCombatActiveWeapon = 0;
    g_combatThrottleTick = 0;
    g_lastMedkitActiveWeapon = 0;
    g_medkitThrottleTick = 0;
    g_activeModMask.store(0, std::memory_order_relaxed);
    pthread_mutex_unlock(&g_stateMtx);
}

bool WeaponCombatModsNeedFrame(void) {
    return g_activeModMask.load(std::memory_order_relaxed) != 0;
}

void ApplyWeaponDispersionControl(uint64_t matchGame, uint64_t localPlayerPawn, bool enable) {
    pthread_mutex_lock(&g_stateMtx);
    if (!enable) {
        if (g_tagActive[kTagDispersion] || (g_activeModMask.load(std::memory_order_relaxed) & (1u << kTagDispersion))) {
            HandleTagDisableOrMatchChange(kTagDispersion, matchGame);
        }
        pthread_mutex_unlock(&g_stateMtx);
        return;
    }

    if (g_lastMatchByTag[kTagDispersion] != 0 && matchGame != 0 && matchGame != g_lastMatchByTag[kTagDispersion]) {
        StateClearTagLocked(kTagDispersion);
    }
    if (!isVaildPtr(localPlayerPawn)) {
        pthread_mutex_unlock(&g_stateMtx);
        return;
    }

    const uint64_t activeWeapon = kActiveWeapon ? ReadAddr<uint64_t>(localPlayerPawn + (uint64_t)kActiveWeapon) : 0;
    const uint64_t attrs = kPlayerAttributes ? ReadAddr<uint64_t>(localPlayerPawn + (uint64_t)kPlayerAttributes) : 0;
    if (g_tagActive[kTagDispersion] &&
        matchGame == g_lastMatchByTag[kTagDispersion] &&
        activeWeapon == g_lastDispActiveWeapon &&
        attrs == g_lastDispAttrs &&
        ((++g_dispThrottleTick) % 30u) != 0u) {
        pthread_mutex_unlock(&g_stateMtx);
        return;
    }

    g_lastMatchByTag[kTagDispersion] = matchGame;
    g_lastDispActiveWeapon = activeWeapon;
    g_lastDispAttrs = attrs;

    uint64_t weapons[kMaxTrackedItems];
    size_t weaponCount = 0;
    CollectLocalWeapons(localPlayerPawn, weapons, &weaponCount);
    for (size_t i = 0; i < weaponCount; i++) {
        ZeroWeaponDispersionFields(weapons[i], localPlayerPawn);
    }

    if (isVaildPtr(attrs) && kAttrsBuffWeaponScatterScale != 0) {
        StateSaveAndSetFloatInRange(kTagDispersion, attrs + 0x19CULL, -1.0f, -2.0f, 10.0f);
        StateSaveAndSetFloatInRange(kTagDispersion, attrs + 0x1A0ULL,  0.0f, -2.0f, 10.0f);
        if (kAttrsBuffWeaponScatterScale)    ZeroScaleObject(ReadAddr<uint64_t>(attrs + (uint64_t)kAttrsBuffWeaponScatterScale));
        if (kAttrsBuffEcaWeaponScatterScale) ZeroScaleObject(ReadAddr<uint64_t>(attrs + (uint64_t)kAttrsBuffEcaWeaponScatterScale));
        if (kAttrsBuffEcaScatterMaxScale)    ZeroScaleObject(ReadAddr<uint64_t>(attrs + (uint64_t)kAttrsBuffEcaScatterMaxScale));
    }

    if (isVaildPtr(matchGame) && kMatchGameModeSetting != 0) {
        uint64_t gms = ReadAddr<uint64_t>(matchGame + (uint64_t)kMatchGameModeSetting);
        if (isVaildPtr(gms)) {
            if (kFppRecoil)              StateSaveAndSetBool (kTagDispersion, gms + (uint64_t)kFppRecoil, 0);
            if (kFppRecoilYCycleTime)    StateSaveAndSetFloat(kTagDispersion, gms + (uint64_t)kFppRecoilYCycleTime, 0.0f);
            if (kFppRecoilZCycleTime)    StateSaveAndSetFloat(kTagDispersion, gms + (uint64_t)kFppRecoilZCycleTime, 0.0f);
            if (kFppRecoilYFactor)       StateSaveAndSetFloat(kTagDispersion, gms + (uint64_t)kFppRecoilYFactor, 0.0f);
            if (kFppRecoilZFactor)       StateSaveAndSetFloat(kTagDispersion, gms + (uint64_t)kFppRecoilZFactor, 0.0f);
            if (kFppRecoilBackwardX)     StateSaveAndSetFloat(kTagDispersion, gms + (uint64_t)kFppRecoilBackwardX, 0.0f);
            if (kFppRecoilBackwardZ)     StateSaveAndSetFloat(kTagDispersion, gms + (uint64_t)kFppRecoilBackwardZ, 0.0f);
            if (kFppRecoilBackwardSpeed) StateSaveAndSetFloat(kTagDispersion, gms + (uint64_t)kFppRecoilBackwardSpeed, 0.0f);
        }
    }

    g_tagActive[kTagDispersion] = true;
    RefreshActiveMaskLocked();
    pthread_mutex_unlock(&g_stateMtx);
}

void ApplyCombatStateMods(uint64_t matchGame, uint64_t localPlayerPawn,
                          bool dualWeapon, bool fastSwitch, bool fastMedkit) {
    pthread_mutex_lock(&g_stateMtx);

    auto handleOff = [&](uint8_t tag, bool wantOn) {
        if (wantOn) return;
        if (g_tagActive[tag] || (g_activeModMask.load(std::memory_order_relaxed) & (1u << tag))) {
            HandleTagDisableOrMatchChange(tag, matchGame);
        }
    };
    handleOff(kTagDualWeapon, dualWeapon);
    handleOff(kTagFastSwitch, fastSwitch);
    handleOff(kTagFastMedkit, fastMedkit);

    if (!dualWeapon && !fastSwitch && !fastMedkit) {
        pthread_mutex_unlock(&g_stateMtx);
        return;
    }

    if (matchGame != 0) {
        const uint8_t combatTags[] = {kTagDualWeapon, kTagFastSwitch, kTagFastMedkit};
        for (uint8_t tag : combatTags) {
            if (g_lastMatchByTag[tag] != 0 && matchGame != g_lastMatchByTag[tag]) {
                StateClearTagLocked(tag);
            }
        }
    }

    if (!isVaildPtr(localPlayerPawn)) {
        pthread_mutex_unlock(&g_stateMtx);
        return;
    }

    const uint64_t activeWeapon = kActiveWeapon ? ReadAddr<uint64_t>(localPlayerPawn + (uint64_t)kActiveWeapon) : 0;
    const bool needWeaponWalk =
        (dualWeapon && !g_tagActive[kTagDualWeapon]) ||
        (fastSwitch && !g_tagActive[kTagFastSwitch]) ||
        ((dualWeapon || fastSwitch) &&
         (activeWeapon != g_lastCombatActiveWeapon || ((++g_combatThrottleTick) % 16u) == 0u));

    // Check swap cooldown every frame when Fast Weapon Switch is active (1 read).
    if (fastSwitch && kPlayerSwapWeaponTime != 0) {
        g_lastMatchByTag[kTagFastSwitch] = matchGame;
        StateSaveAndSetFloatInRange(kTagFastSwitch, localPlayerPawn + (uint64_t)kPlayerSwapWeaponTime,
                                    0.0f, 0.0001f, 1.0e7f);
        g_tagActive[kTagFastSwitch] = true;
    }

    if (needWeaponWalk) {
        g_lastCombatActiveWeapon = activeWeapon;
        uint64_t weapons[kMaxTrackedItems];
        size_t weaponCount = 0;
        CollectLocalWeapons(localPlayerPawn, weapons, &weaponCount);
        for (size_t i = 0; i < weaponCount; i++) {
            uint64_t w = weapons[i];
            if (!IsOwnedWeapon(w, localPlayerPawn)) continue;
            const uint64_t csvData = (kWeaponCsvData != 0)
                ? ReadAddr<uint64_t>(w + (uint64_t)kWeaponCsvData) : 0;
            const uint64_t profile = (kWeaponGunFeelProfile != 0)
                ? ReadAddr<uint64_t>(w + (uint64_t)kWeaponGunFeelProfile) : 0;
            const bool weaponStructValid = (kWeaponCsvData != 0) && (isVaildPtr(csvData) || isVaildPtr(profile));
            const uint64_t rep = ReadValidatedRepItem(w);

            if (dualWeapon) {
                g_lastMatchByTag[kTagDualWeapon] = matchGame;
                if (weaponStructValid && kWeaponCombineType != 0) {
                    StateSaveAndSetIntInRange(kTagDualWeapon, w + (uint64_t)kWeaponCombineType, 1, 0, 2);
                }
                if (rep != 0 && kRepCombineType != 0) {
                    StateSaveAndSetIntInRange(kTagDualWeapon, rep + (uint64_t)kRepCombineType, 1, 0, 2);
                }
                g_tagActive[kTagDualWeapon] = true;
            }

            if (fastSwitch) {
                g_lastMatchByTag[kTagFastSwitch] = matchGame;
                if (weaponStructValid) {
                    if (kWeaponPreSwitchTime != 0)
                        StateSaveAndSetFloatInRange(kTagFastSwitch, w + (uint64_t)kWeaponPreSwitchTime, 0.0f, 0.0001f, 10.0f);
                    if (kWeaponPostSwitchTime != 0)
                        StateSaveAndSetFloatInRange(kTagFastSwitch, w + (uint64_t)kWeaponPostSwitchTime, 0.0f, 0.0001f, 10.0f);
                    if (kWeaponSwitchTime != 0)
                        StateSaveAndSetFloatInRange(kTagFastSwitch, w + (uint64_t)kWeaponSwitchTime, 0.0f, 0.0001f, 10.0f);
                }
                if (rep != 0) {
                    if (kSwitchWeaponTime != 0)
                        StateSaveAndSetFloatInRange(kTagFastSwitch, rep + (uint64_t)kSwitchWeaponTime, 0.0f, 0.0001f, 10.0f);
                    if (kPreSwitchWeaponTime != 0)
                        StateSaveAndSetFloatInRange(kTagFastSwitch, rep + (uint64_t)kPreSwitchWeaponTime, 0.0f, 0.0001f, 10.0f);
                    if (kPostSwitchWeaponTime != 0)
                        StateSaveAndSetFloatInRange(kTagFastSwitch, rep + (uint64_t)kPostSwitchWeaponTime, 0.0f, 0.0001f, 10.0f);
                }
                g_tagActive[kTagFastSwitch] = true;
            }
        }
    }

    if (fastMedkit) {
        g_lastMatchByTag[kTagFastMedkit] = matchGame;
        auto isFlagOne = [&](uint64_t off) -> bool {
            return off != 0 && ReadAddr<uint8_t>(localPlayerPawn + off) == 1;
        };
        const int32_t prepType = (kPlayerPrepTimerType != 0)
            ? ReadAddr<int32_t>(localPlayerPawn + (uint64_t)kPlayerPrepTimerType) : 0;
        const int32_t netPrepType = (kPlayerNetPrepType != 0)
            ? ReadAddr<int32_t>(localPlayerPawn + (uint64_t)kPlayerNetPrepType) : 0;
        const bool playerCuring =
            isFlagOne((uint64_t)kPlayerIsCuring) ||
            isFlagOne((uint64_t)kPlayerIsPreparing) ||
            isFlagOne((uint64_t)kPlayerIsEating) ||
            isFlagOne((uint64_t)kPlayerIsRepairing) ||
            (prepType > 0 && prepType < 32) ||
            (netPrepType > 0 && netPrepType < 32);

        bool uiPrepActive = false;
        uint64_t prepCtrlAddr = 0;
        int32_t prepCtxType = 0;
        uint8_t prepFinished = 0;
        if (isVaildPtr(matchGame) && kBaseGameUIScene != 0 && kPrepTimerTotalTime != 0) {
            uint64_t uiScene = ReadAddr<uint64_t>(matchGame + (uint64_t)kBaseGameUIScene);
            if (isVaildPtr(uiScene)) {
                if (kUIInGameScenePrepareCtrl != 0) {
                    uint64_t ctrl = ReadAddr<uint64_t>(uiScene + (uint64_t)kUIInGameScenePrepareCtrl);
                    if (isVaildPtr(ctrl) && GameOffsetsCheckObjectClass(ctrl, "UIHudPreparationTimerController")) {
                        prepCtrlAddr = ctrl;
                        prepCtxType = kPrepTimerContextType
                            ? ReadAddr<int32_t>(ctrl + (uint64_t)kPrepTimerContextType) : 0;
                        prepFinished = kPrepTimerIsFinished
                            ? ReadAddr<uint8_t>(ctrl + (uint64_t)kPrepTimerIsFinished) : 0;
                        if (prepCtxType > 0 && prepCtxType < 32 && prepFinished == 0) {
                            uiPrepActive = true;
                        }
                        if (uiPrepActive || playerCuring) {
                            float tot = ReadAddr<float>(ctrl + (uint64_t)kPrepTimerTotalTime);
                            if (isfinite(tot) && tot > 0.75f && tot < 30.0f) {
                                WriteAddr<float>(ctrl + (uint64_t)kPrepTimerTotalTime, 0.75f);
                            }
                            if (kPrepTimerStage1Time != 0) {
                                float s1 = ReadAddr<float>(ctrl + (uint64_t)kPrepTimerStage1Time);
                                if (isfinite(s1) && s1 > 0.25f && s1 < 30.0f) {
                                    WriteAddr<float>(ctrl + (uint64_t)kPrepTimerStage1Time, 0.25f);
                                }
                            }
                        }
                    }
                }
                if (kUIInGameSceneQuickUseMedkit != 0 && (uiPrepActive || playerCuring)) {
                    uint64_t qCtrl = ReadAddr<uint64_t>(uiScene + (uint64_t)kUIInGameSceneQuickUseMedkit);
                    if (isVaildPtr(qCtrl) && GameOffsetsCheckObjectClass(qCtrl, "UIHudQuickUseMedkitController")) {
                        float tot = ReadAddr<float>(qCtrl + (uint64_t)kPrepTimerTotalTime);
                        if (isfinite(tot) && tot > 0.75f && tot < 30.0f) {
                            WriteAddr<float>(qCtrl + (uint64_t)kPrepTimerTotalTime, 0.75f);
                        }
                    }
                }
            }
        }

        const bool anyCuring = playerCuring || uiPrepActive;
        if (anyCuring && kPlayerNetPrepDuration != 0) {
            float dur = ReadAddr<float>(localPlayerPawn + (uint64_t)kPlayerNetPrepDuration);
            if (isfinite(dur) && dur > 0.75f && dur < 30.0f) {
                WriteAddr<float>(localPlayerPawn + (uint64_t)kPlayerNetPrepDuration, 0.75f);
            }
        }

        if (anyCuring) {
            static uint32_t s_medDiagTick = 0;
            if ((s_medDiagTick++ % 60u) == 0u) {
                float netDur = kPlayerNetPrepDuration ? ReadAddr<float>(localPlayerPawn + (uint64_t)kPlayerNetPrepDuration) : -1.0f;
                float uiTot = prepCtrlAddr && kPrepTimerTotalTime ? ReadAddr<float>(prepCtrlAddr + (uint64_t)kPrepTimerTotalTime) : -1.0f;
                float uiSpd = prepCtrlAddr && kPrepTimerProgressSpeed ? ReadAddr<float>(prepCtrlAddr + (uint64_t)kPrepTimerProgressSpeed) : -1.0f;
                uint64_t attrs = kPlayerAttributes ? ReadAddr<uint64_t>(localPlayerPawn + (uint64_t)kPlayerAttributes) : 0;
                float aD4 = isVaildPtr(attrs) ? ReadAddr<float>(attrs + 0xD4ULL) : -1.0f;
                float aD8 = isVaildPtr(attrs) ? ReadAddr<float>(attrs + 0xD8ULL) : -1.0f;
                float a104 = isVaildPtr(attrs) ? ReadAddr<float>(attrs + 0x104ULL) : -1.0f;
                NSLog(@"[MEDKIT-DIAG] pt=%d npt=%d ctx=%d fin=%u dur=%.3f uiTot=%.3f uiSpd=%.3f aD4=%.3f aD8=%.3f a104=%.3f",
                      prepType, netPrepType, prepCtxType, (unsigned)prepFinished,
                      netDur, uiTot, uiSpd, aD4, aD8, a104);
            }
        }

        const bool needMedWeaponWalk =
            (kWeaponConsumableCsv != 0 || kWeaponFirstAidRepItem != 0 || kWeaponRepairRepItem != 0) &&
            (anyCuring || !g_tagActive[kTagFastMedkit] ||
             activeWeapon != g_lastMedkitActiveWeapon || ((++g_medkitThrottleTick) % 16u) == 0u);
        if (needMedWeaponWalk) {
            g_lastMedkitActiveWeapon = activeWeapon;
            uint64_t medWeapons[kMaxTrackedItems];
            size_t medWeaponCount = 0;
            CollectLocalWeapons(localPlayerPawn, medWeapons, &medWeaponCount);
            for (size_t i = 0; i < medWeaponCount; i++) {
                uint64_t w = medWeapons[i];
                if (!IsOwnedWeapon(w, localPlayerPawn)) continue;
                if (kWeaponConsumableCsv != 0 && GameOffsetsCheckObjectClass(w, "DABIMLKLHHE")) {
                    uint64_t csv = ReadAddr<uint64_t>(w + (uint64_t)kWeaponConsumableCsv);
                    if (isVaildPtr(csv) && GameOffsetsCheckObjectClass(csv, "GFDOGFLJPKO")) {
                        if (kWeaponConsumableCsvFloatA != 0) {
                            StateSaveAndSetFloatInRange(kTagFastMedkit, csv + (uint64_t)kWeaponConsumableCsvFloatA,
                                                        0.75f, 0.80f, 15.0f);
                        }
                        if (kWeaponConsumableCsvFloatB != 0) {
                            StateSaveAndSetFloatInRange(kTagFastMedkit, csv + (uint64_t)kWeaponConsumableCsvFloatB,
                                                        0.75f, 0.80f, 15.0f);
                        }
                        if (kWeaponConsumableCsvFloatC != 0) {
                            StateSaveAndSetFloatInRange(kTagFastMedkit, csv + (uint64_t)kWeaponConsumableCsvFloatC,
                                                        0.75f, 0.80f, 15.0f);
                        }
                    }
                }
                if (kWeaponFirstAidRepItem != 0) {
                    uint64_t aid = ReadAddr<uint64_t>(w + (uint64_t)kWeaponFirstAidRepItem);
                    if (isVaildPtr(aid) && GameOffsetsCheckObjectClass(aid, "UGCFirstAidKitRepItem")) {
                        if (kUGCFirstAidDuration != 0) {
                            StateSaveAndSetIntInRange(kTagFastMedkit, aid + (uint64_t)kUGCFirstAidDuration,
                                                      750, 800, 30000);
                        }
                        if (kUGCFirstAidPretime != 0) {
                            StateSaveAndSetIntInRange(kTagFastMedkit, aid + (uint64_t)kUGCFirstAidPretime,
                                                      0, 1, 10000);
                        }
                    }
                }
                if (kWeaponRepairRepItem != 0) {
                    uint64_t repKit = ReadAddr<uint64_t>(w + (uint64_t)kWeaponRepairRepItem);
                    if (isVaildPtr(repKit) && GameOffsetsCheckObjectClass(repKit, "UGCRepairArmorKitRepItem") &&
                        kUGCRepairPreTime != 0) {
                        StateSaveAndSetFloatInRange(kTagFastMedkit, repKit + (uint64_t)kUGCRepairPreTime,
                                                    0.0f, 0.001f, 30.0f);
                    }
                }
            }
        }
        g_tagActive[kTagFastMedkit] = true;
    }

    RefreshActiveMaskLocked();
    pthread_mutex_unlock(&g_stateMtx);
}
