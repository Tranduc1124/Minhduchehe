#import "GameLogic.h"
#import "offset.h"
#import "GameOffsets.h"
#import "Il2CppMatch.h"
#import "../DSMemory.h"
#import "../../app/KernelBoot.h"
#import "../../app/sources/MDShield.h"
#import "../../remote/RemoteCall.h"
#import <Foundation/Foundation.h>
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
