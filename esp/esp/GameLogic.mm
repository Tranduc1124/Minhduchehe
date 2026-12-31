#import "GameLogic.h"
#import "offset.h"
#import "GameOffsets.h"
#import "Il2CppMatch.h"
#import "../DSMemory.h"
#import "../../app/KernelBoot.h"
#import "../../remote/RemoteCall.h"
#import <Foundation/Foundation.h>
#import <math.h>
#import <pthread.h>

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

uint64_t getMatchGame(uint64_t Moudule_Base) {
    if (!isVaildPtr((uintptr_t)Moudule_Base))
        return 0;

    // Primary TypeInfo from offset table + nearby + known dumps.
    // MAX current (offsetmax.h 2026-08): 0xC361EB0 — old 0xC3299C8 kept as fallback.
    uint64_t primary = (uint64_t)kGameFacadeTypeInfo;
    uint64_t candidates[] = {
        primary,
        primary - 0x1000, primary + 0x1000,
        primary - 0x2000, primary + 0x2000,
        0xBFD8978ULL, // known FFTH dump
        0xC361EB0ULL, // current MAX GameFacade_TypeInfo
        0xC3299C8ULL, // older MAX dump
        0xC012848ULL, // FFTH table default
    };
    for (size_t i = 0; i < sizeof(candidates) / sizeof(candidates[0]); i++) {
        uint64_t off = candidates[i];
        if (off == 0 || off > 0x20000000ULL) continue;
        uint64_t typeInfo = ReadAddr<uint64_t>(Moudule_Base + off);
        if (!isVaildPtr(typeInfo)) continue;
        uint64_t statics = ReadGameFacadeStatics(typeInfo);
        if (!isVaildPtr(statics)) continue;
        uint64_t matchGame = ReadMatchGameFromGameFacadeStatics(statics);
        if (isVaildPtr(matchGame)) return matchGame;
    }

    // Il2CppResolveMatchGame needs a FreeFire RemoteCall session. While the
    // SpringBoard overlay owns the global RemoteCall, calling it would dlsym
    // into SB (useless) and add IPC load. Skip here; TypeInfo candidates above
    // cover FF + current MAX.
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
static float g_savedAaStaticA = 1.0f;
static float g_savedAaStaticB = 1.0f;
static bool g_aaStaticsSaved = false;
static bool g_aaStaticsZeroed = false;

static uint64_t ResolveAimAssistStatics(void) {
    if (Moudule_Base == 0 || Moudule_Base == (uint64_t)-1) return 0;
    uint64_t typeInfo = ReadAddr<uint64_t>(Moudule_Base + kAimAssistTypeInfo);
    if (!isVaildPtr(typeInfo)) return 0;
    uint64_t statics = ReadAddr<uint64_t>(typeInfo + kTypeInfoStatics);
    if (!isVaildPtr(statics)) {
        const uint64_t offs[] = {0xB8, 0xB0, 0xC0, 0xA8};
        for (size_t i = 0; i < 4 && !isVaildPtr(statics); i++) {
            statics = ReadAddr<uint64_t>(typeInfo + offs[i]);
        }
    }
    return isVaildPtr(statics) ? statics : 0;
}

static void SoftZeroAimAssistStrength(void) {
    uint64_t statics = ResolveAimAssistStatics();
    if (!statics) return;

    float a = ReadAddr<float>(statics + kAaStaticKnolgmjlcef);
    float b = ReadAddr<float>(statics + kAaStaticNfkcllpalej);
    // Save first non-zero values we see in a disable session.
    if (!g_aaStaticsSaved) {
        if (a > 0.001f && a < 100.0f) g_savedAaStaticA = a;
        if (b > 0.001f && b < 100.0f) g_savedAaStaticB = b;
        // Fallback if already zeroed by a previous session without restore.
        if (g_savedAaStaticA <= 0.001f) g_savedAaStaticA = 1.0f;
        if (g_savedAaStaticB <= 0.001f) g_savedAaStaticB = 1.0f;
        g_aaStaticsSaved = true;
    }

    WriteAddr<float>(statics + kAaStaticKnolgmjlcef, 0.0f);
    WriteAddr<float>(statics + kAaStaticNfkcllpalej, 0.0f);
    g_aaStaticsZeroed = true;
}

static void SoftRestoreAimAssistStrength(void) {
    if (!g_aaStaticsZeroed && !g_aaStaticsSaved) return;
    uint64_t statics = ResolveAimAssistStatics();
    if (!statics) return;

    float a = g_aaStaticsSaved ? g_savedAaStaticA : 1.0f;
    float b = g_aaStaticsSaved ? g_savedAaStaticB : 1.0f;
    if (a <= 0.001f || a > 100.0f) a = 1.0f;
    if (b <= 0.001f || b > 100.0f) b = 1.0f;
    WriteAddr<float>(statics + kAaStaticKnolgmjlcef, a);
    WriteAddr<float>(statics + kAaStaticNfkcllpalej, b);
    g_aaStaticsZeroed = false;
    g_aaStaticsSaved = false;
}

// Player.FGEAKHHPKCC (EAimAssist) dump: AllOn=0, OffOnSighting=1, AllOff=2.
// Writing the enum kills default chest magnet without stomping m_AimAssist object layout
// (object float spray crashed at 0x100000000). Keep pointers non-null.
static int32_t g_savedEAimAssistMode = kEAimAssistAllOn;
static bool g_eAimAssistModeSaved = false;
static bool g_defaultAADisabled = false;

// Stored saved state for safe reversible No-Recoil / Straight-Bullet patching.
struct SavedFloatArrayEntry {
    uint64_t arrPtr;
    int32_t  count;
    float    origVals[64];
    bool     active;
};
struct SavedGunFeelEntry {
    uint64_t ptr;
    uint8_t  origBools[6];
    float    origFloats[42];
    float    origExtraFloats[6];
    bool     active;
};
struct SavedGunFeelSlotEntry {
    uint64_t ctrlPtr;
    uint64_t slotOff; // 0xF8 (Hip) or 0x1A8 (ADS)
    float    origRecoilFloats[18]; // +0x10..+0x54
    float    origSpreadFloats[8];  // +0x88..+0xA4
    bool     zeroedRecoil[18];
    bool     zeroedSpread[8];
    bool     active;
};
struct SavedRepScatterEntry {
    uint64_t ptr;
    float    origFloats[4];
    bool     active;
};
struct SavedFloat3BlockEntry {
    uint64_t baseAddr; // ptr + structOff
    float    origFloats[3];
    bool     active;
};
struct SavedScaleAccumEntry {
    uint64_t ptr;
    bool     isSimple; // LGHPMAKCEDJ (+0x10) vs OFHFFOHOAFE (+0x18..+0x28)
    float    origFloats[5];
    bool     active;
};
struct SavedGmsRecoilEntry {
    uint64_t ptr;
    uint8_t  origFppRecoil;
    uint8_t  origFppVibrate;
    float    origFloats[6];
    bool     active;
};

static SavedFloatArrayEntry   s_arrSaved[128]{};
static SavedGunFeelEntry      s_gfSaved[32]{};
static SavedGunFeelSlotEntry  s_gfSlotSaved[64]{};
static SavedRepScatterEntry   s_repSaved[32]{};
static SavedFloat3BlockEntry  s_legacyStatsSaved[64]{};
static SavedScaleAccumEntry   s_scaleSaved[16]{};
static SavedGmsRecoilEntry    s_gmsSaved{};
static bool                   s_noRecoilApplied = false;
static int                    s_weaponLayoutN = 0;
static pthread_mutex_t        s_noRecoilMtx = PTHREAD_MUTEX_INITIALIZER;

static void ClearNoRecoilSavedStateLocked(void) {
    memset(s_arrSaved, 0, sizeof(s_arrSaved));
    memset(s_gfSaved, 0, sizeof(s_gfSaved));
    memset(s_gfSlotSaved, 0, sizeof(s_gfSlotSaved));
    memset(s_repSaved, 0, sizeof(s_repSaved));
    memset(s_legacyStatsSaved, 0, sizeof(s_legacyStatsSaved));
    memset(s_scaleSaved, 0, sizeof(s_scaleSaved));
    memset(&s_gmsSaved, 0, sizeof(s_gmsSaved));
    s_noRecoilApplied = false;
    s_weaponLayoutN = 0;
}

static void ClearNoRecoilSavedState(void) {
    pthread_mutex_lock(&s_noRecoilMtx);
    ClearNoRecoilSavedStateLocked();
    pthread_mutex_unlock(&s_noRecoilMtx);
}

void ResetGameLogicProcessState(void) {
    g_aaStaticsSaved = false;
    g_aaStaticsZeroed = false;
    g_eAimAssistModeSaved = false;
    g_defaultAADisabled = false;
    ClearNoRecoilSavedState();
}

void DisableGameDefaultAimAssist(uint64_t localPlayerPawn, bool disable) {
    if (!isVaildPtr(localPlayerPawn)) return;

    // CRITICAL (FF 1.134.1): Never write int32_t to localPlayerPawn + kEAimAssistMode (0x660).
    // 0x660 was a 1.132.1 Player offset; in 1.134.1 Player fields shifted, so writing int32_t(2)
    // to localPlayerPawn + 0x660 corrupts the low 32 bits of a Player field/pointer and crashes
    // FreeFire during match teardown or match entry. Only soft-zero the AimAssist statics.
    if (disable) {
        SoftZeroAimAssistStrength();
        g_defaultAADisabled = true;
        return;
    }

    // Restore when custom aimbot/assist is fully off.
    if (g_defaultAADisabled || g_aaStaticsZeroed || g_aaStaticsSaved) {
        SoftRestoreAimAssistStrength();
    }
    g_defaultAADisabled = false;
    g_eAimAssistModeSaved = false;
}

namespace {
struct GunFeelLayout {
    bool initialized;
    uint64_t klass;
    uint64_t boolOffs[6];
    uint64_t floatOffs[42];
};
static GunFeelLayout s_gfLayout = {
    false, 0,
    { 0x214, 0x215, 0x216, 0x217, 0x21A, 0x21C },
    {
        0x88, 0x8C, 0x90, 0xB8, 0xBC, 0xE4, 0x114, 0x118, 0x124,
        0x12C, 0x130, 0x138, 0x13C, 0x140, 0x144,
        0x158, 0x15C, 0x160, 0x168, 0x16C, 0x170,
        0x174, 0x178, 0x17C, 0x180, 0x188, 0x18C, 0x190,
        0x194, 0x198, 0x19C, 0x1A8,
        0x1B0, 0x1B4, 0x1B8, 0x1BC, 0x1C0, 0x1C8, 0x1CC,
        0x1D0, 0x1D4, 0x1D8
    }
};
// Extra recoil floats on WeaponGunFeelProfileData beyond the 42-slot primary table:
static const uint64_t kGunFeelExtraRecoilFloats[5] = { 0x1DC, 0x1E0, 0x1E8, 0x1EC, 0x1F0 };
static const uint64_t kGunFeelVisualYawOff = 0x210;

static const char *const kGunFeelBoolNames[6] = {
    "enableRecoil", "enableVisualRecoil", "enableFireMoveCurve",
    "enableLegacyCameraShake", "enableSpread", "enableAdsSettle"
};
static const char *const kGunFeelFloatNames[42] = {
    "visualPitchScale", "visualFollowRealRecoil", "hipRecoilPitchNoise",
    "crouchRecoilScale", "hipRecoilPitchMax", "hipRecoilYawScale",
    "adsSettleSpreadEnd", "adsSettleSpreadStart", "hipRecoilPitchMin",
    "adsSpreadClampMax", "adsSpreadClampMin", "adsSpreadStepPerSecond",
    "adsSpreadStepPerShot", "adsSpreadLimit", "adsSpreadStart",
    "hipSpreadClampMax", "hipSpreadClampMin", "hipSpreadStepPerSecond",
    "hipSpreadStepPerShot", "hipSpreadLimit", "hipSpreadStart",
    "adsRecoilStableYawNoise", "adsRecoilStablePitchNoise", "adsRecoilMaxYawOffset",
    "adsRecoilMaxPitchOffset", "adsRecoilTrendYawStep", "adsRecoilYawNoise",
    "adsRecoilPitchNoise", "hipRecoilYawMin", "adsRecoilYawMin",
    "adsRecoilPitchMax", "adsRecoilPitchScale", "hipRecoilStableYawNoise",
    "hipRecoilYawMax", "hipRecoilStablePitchNoise", "hipRecoilMaxYawOffset",
    "hipRecoilMaxPitchOffset", "hipRecoilYawNoise", "hipRecoilTrendYawStep",
    "fireMoveStackLimit", "fireMoveStackStep", "adsRecoilYawScale"
};

static void EnsureGunFeelLayout(uint64_t gfObj) {
    uint64_t k = ReadAddr<uint64_t>(gfObj);
    if (!isVaildPtr(k)) return;
    if (s_gfLayout.initialized && s_gfLayout.klass == k) return;
    for (int i = 0; i < 6; i++) {
        uint64_t f = GameOffsetsFindFieldOffset(gfObj, kGunFeelBoolNames[i]);
        if (f != 0) s_gfLayout.boolOffs[i] = f;
    }
    for (int i = 0; i < 42; i++) {
        uint64_t f = GameOffsetsFindFieldOffset(gfObj, kGunFeelFloatNames[i]);
        if (f != 0) s_gfLayout.floatOffs[i] = f;
    }
    s_gfLayout.klass = k;
    s_gfLayout.initialized = true;
}

static void PatchFloatArrayZero(uint64_t arrPtr) {
    if (!isVaildPtr(arrPtr)) return;
    int32_t len = ReadAddr<int32_t>(arrPtr + (kIl2CppArrayMaxLength ? kIl2CppArrayMaxLength : 0x18ULL));
    if (len <= 0 || len > 64) return;
    uint64_t itemsBase = arrPtr + (kIl2CppArrayItems ? kIl2CppArrayItems : 0x20ULL);

    int slot = -1;
    for (int i = 0; i < 128; i++) {
        if (s_arrSaved[i].active && s_arrSaved[i].arrPtr == arrPtr) { slot = i; break; }
        if (slot < 0 && !s_arrSaved[i].active) slot = i;
    }
    if (slot < 0) return;
    SavedFloatArrayEntry &e = s_arrSaved[slot];
    if (!e.active || e.arrPtr != arrPtr) {
        e.arrPtr = arrPtr;
        e.count = len;
        for (int32_t i = 0; i < len; i++) {
            e.origVals[i] = ReadAddr<float>(itemsBase + (uint64_t)i * 4ULL);
        }
        e.active = true;
    }
    int32_t n = (e.count < len) ? e.count : len;
    for (int32_t i = 0; i < n; i++) {
        float cur = ReadAddr<float>(itemsBase + (uint64_t)i * 4ULL);
        if (isfinite(cur) && fabsf(cur) > 1e-5f && fabsf(cur) < 1000.0f) {
            WriteAddr<float>(itemsBase + (uint64_t)i * 4ULL, 0.0f);
        }
    }
}

// Curves on WeaponGunFeelProfileData: adsRecoilPitch(0x10), adsRecoilYaw(0x40),
// hipShotSpread(0x50), adsShotSpread(0x60), hipRecoilPitch(0x68), hipRecoilYaw(0x80)
static const uint64_t kGunFeelCurveOffs[6] = { 0x10, 0x40, 0x50, 0x60, 0x68, 0x80 };

static void PatchGunFeelProfile(uint64_t gfObj, float *outOrigHipRecoverTime = nullptr, float *outOrigAdsRecoverTime = nullptr) {
    if (!GameOffsetsCheckObjectClass(gfObj, "WeaponGunFeelProfileData")) return;
    EnsureGunFeelLayout(gfObj);

    if (outOrigAdsRecoverTime) *outOrigAdsRecoverTime = -1.0f;
    if (outOrigHipRecoverTime) *outOrigHipRecoverTime = -1.0f;

    int slot = -1;
    for (int i = 0; i < 32; i++) {
        if (s_gfSaved[i].active && s_gfSaved[i].ptr == gfObj) { slot = i; break; }
        if (slot < 0 && !s_gfSaved[i].active) slot = i;
    }
    if (slot < 0) return;
    SavedGunFeelEntry &e = s_gfSaved[slot];
    if (!e.active || e.ptr != gfObj) {
        e.ptr = gfObj;
        for (int i = 0; i < 6; i++) e.origBools[i] = ReadAddr<uint8_t>(gfObj + s_gfLayout.boolOffs[i]);
        for (int i = 0; i < 42; i++) e.origFloats[i] = ReadAddr<float>(gfObj + s_gfLayout.floatOffs[i]);
        for (int i = 0; i < 5; i++) e.origExtraFloats[i] = ReadAddr<float>(gfObj + kGunFeelExtraRecoilFloats[i]);
        e.origExtraFloats[5] = ReadAddr<float>(gfObj + kGunFeelVisualYawOff);
        e.active = true;
    }
    if (outOrigAdsRecoverTime) *outOrigAdsRecoverTime = ReadAddr<float>(gfObj + 0x11CULL);
    if (outOrigHipRecoverTime) *outOrigHipRecoverTime = ReadAddr<float>(gfObj + 0x150ULL);

    for (int i = 0; i < 6; i++) {
        if (ReadAddr<uint8_t>(gfObj + s_gfLayout.boolOffs[i]) != 0) {
            WriteAddr<uint8_t>(gfObj + s_gfLayout.boolOffs[i], 0);
        }
    }
    for (int i = 0; i < 42; i++) {
        float cur = ReadAddr<float>(gfObj + s_gfLayout.floatOffs[i]);
        if (!isfinite(cur) || fabsf(cur) > 1e-5f) {
            WriteAddr<float>(gfObj + s_gfLayout.floatOffs[i], 0.0f);
        }
    }
    for (int i = 0; i < 5; i++) {
        float cur = ReadAddr<float>(gfObj + kGunFeelExtraRecoilFloats[i]);
        if (isfinite(cur) && fabsf(cur) > 1e-5f && fabsf(cur) < 500.0f) {
            WriteAddr<float>(gfObj + kGunFeelExtraRecoilFloats[i], 0.0f);
        }
    }
    float vy = ReadAddr<float>(gfObj + kGunFeelVisualYawOff);
    if (isfinite(vy) && fabsf(vy) > 1e-5f && fabsf(vy) < 500.0f) {
        WriteAddr<float>(gfObj + kGunFeelVisualYawOff, 0.0f);
    }
    for (int i = 0; i < 6; i++) {
        PatchFloatArrayZero(ReadAddr<uint64_t>(gfObj + kGunFeelCurveOffs[i]));
    }
}

static void PatchGunFeelControllerSlot(uint64_t gfCtrl, uint64_t slotOff, float preserveRecoverTime) {
    const uint64_t base = gfCtrl + slotOff;
    // Curves inside MHCJPPCFDGM.GHPBNCHELGE: RecoilPitch(0x00), RecoilYaw(0x08), ShotSpread(0x78)
    PatchFloatArrayZero(ReadAddr<uint64_t>(base + 0x00ULL));
    PatchFloatArrayZero(ReadAddr<uint64_t>(base + 0x08ULL));
    PatchFloatArrayZero(ReadAddr<uint64_t>(base + 0x78ULL));

    int slot = -1;
    for (int i = 0; i < 64; i++) {
        if (s_gfSlotSaved[i].active && s_gfSlotSaved[i].ctrlPtr == gfCtrl && s_gfSlotSaved[i].slotOff == slotOff) {
            slot = i;
            break;
        }
        if (slot < 0 && !s_gfSlotSaved[i].active) slot = i;
    }
    if (slot < 0) return;
    SavedGunFeelSlotEntry &e = s_gfSlotSaved[slot];
    if (!e.active || e.ctrlPtr != gfCtrl || e.slotOff != slotOff) {
        e.ctrlPtr = gfCtrl;
        e.slotOff = slotOff;
        for (int i = 0; i < 18; i++) {
            float v = ReadAddr<float>(base + 0x10ULL + (uint64_t)i * 4ULL);
            e.origRecoilFloats[i] = v;
            e.zeroedRecoil[i] = (isfinite(v) && fabsf(v) > 1e-5f && fabsf(v) < 500.0f);
        }
        for (int i = 0; i < 8; i++) {
            float v = ReadAddr<float>(base + 0x88ULL + (uint64_t)i * 4ULL);
            e.origSpreadFloats[i] = v;
            const bool isRecoverMatch = (preserveRecoverTime > 1e-4f && fabsf(v - preserveRecoverTime) < 1e-4f);
            e.zeroedSpread[i] = (!isRecoverMatch && isfinite(v) && fabsf(v) > 1e-5f && fabsf(v) < 500.0f);
        }
        e.active = true;
    }
    for (int i = 0; i < 18; i++) {
        if (!e.zeroedRecoil[i]) continue;
        float cur = ReadAddr<float>(base + 0x10ULL + (uint64_t)i * 4ULL);
        if (isfinite(cur) && fabsf(cur) > 1e-5f) {
            WriteAddr<float>(base + 0x10ULL + (uint64_t)i * 4ULL, 0.0f);
        }
    }
    for (int i = 0; i < 8; i++) {
        if (!e.zeroedSpread[i]) continue;
        float cur = ReadAddr<float>(base + 0x88ULL + (uint64_t)i * 4ULL);
        if (isfinite(cur) && fabsf(cur) > 1e-5f) {
            WriteAddr<float>(base + 0x88ULL + (uint64_t)i * 4ULL, 0.0f);
        }
    }
}

static void PatchGunFeelController(uint64_t gfCtrl) {
    if (!GameOffsetsCheckObjectClass(gfCtrl, "MHCJPPCFDGM")) return;
    // HGIMJIOODHC (+0x18) and OADDLIGNDEM (+0x20)
    float hipRecA = -1.0f, adsRecA = -1.0f;
    float hipRecB = -1.0f, adsRecB = -1.0f;
    uint64_t gfA = ReadAddr<uint64_t>(gfCtrl + 0x18ULL);
    uint64_t gfB = ReadAddr<uint64_t>(gfCtrl + 0x20ULL);
    if (isVaildPtr(gfA)) PatchGunFeelProfile(gfA, &hipRecA, &adsRecA);
    if (isVaildPtr(gfB)) PatchGunFeelProfile(gfB, &hipRecB, &adsRecB);
    // Copied hip (0xF8) & ADS (0x1A8) GHPBNCHELGE blocks
    PatchGunFeelControllerSlot(gfCtrl, 0xF8ULL, (hipRecA > 0.0f) ? hipRecA : hipRecB);
    PatchGunFeelControllerSlot(gfCtrl, 0x1A8ULL, (adsRecA > 0.0f) ? adsRecA : adsRecB);
}

static void PatchLegacyScatterTriplet(uint64_t baseAddr) {
    if (!isVaildPtr(baseAddr)) return;
    int slot = -1;
    for (int i = 0; i < 64; i++) {
        if (s_legacyStatsSaved[i].active && s_legacyStatsSaved[i].baseAddr == baseAddr) { slot = i; break; }
        if (slot < 0 && !s_legacyStatsSaved[i].active) slot = i;
    }
    if (slot < 0) return;
    SavedFloat3BlockEntry &e = s_legacyStatsSaved[slot];
    if (!e.active || e.baseAddr != baseAddr) {
        e.baseAddr = baseAddr;
        for (int i = 0; i < 3; i++) e.origFloats[i] = ReadAddr<float>(baseAddr + (uint64_t)i * 4ULL);
        e.active = true;
    }
    for (int i = 0; i < 3; i++) {
        float cur = ReadAddr<float>(baseAddr + (uint64_t)i * 4ULL);
        if (isfinite(cur) && fabsf(cur) > 1e-5f && fabsf(cur) < 500.0f) {
            WriteAddr<float>(baseAddr + (uint64_t)i * 4ULL, 0.0f);
        }
    }
}

static void PatchWeaponRepScatter(uint64_t repObj) {
    if (!GameOffsetsCheckObjectClass(repObj, "UGCWeaponRepItem")) return;
    static uint64_t s_repOffs[4] = { 0, 0, 0, 0 };
    static uint64_t s_repKlass = 0;
    uint64_t rk = ReadAddr<uint64_t>(repObj);
    if (isVaildPtr(rk) && rk != s_repKlass) {
        s_repOffs[0] = kRepScatterNum   ? kRepScatterNum   : 0x224;
        s_repOffs[1] = kRepScatterMax   ? kRepScatterMax   : 0x228;
        s_repOffs[2] = kRepScatterSpeed ? kRepScatterSpeed : 0x270;
        s_repOffs[3] = kRepScatterMove  ? kRepScatterMove  : 0x27C;
        const char *names[4] = {
            "<ScatterNum>k__BackingField",
            "<ScatterMax>k__BackingField",
            "<ScatterSpeed>k__BackingField",
            "<ScatterMove>k__BackingField"
        };
        for (int i = 0; i < 4; i++) {
            uint64_t f = GameOffsetsFindFieldOffset(repObj, names[i]);
            if (f != 0) s_repOffs[i] = f;
        }
        s_repKlass = rk;
    }

    int slot = -1;
    for (int i = 0; i < 32; i++) {
        if (s_repSaved[i].active && s_repSaved[i].ptr == repObj) { slot = i; break; }
        if (slot < 0 && !s_repSaved[i].active) slot = i;
    }
    if (slot < 0) slot = 0;
    SavedRepScatterEntry &e = s_repSaved[slot];
    if (!e.active || e.ptr != repObj) {
        e.ptr = repObj;
        for (int i = 0; i < 4; i++) e.origFloats[i] = ReadAddr<float>(repObj + s_repOffs[i]);
        e.active = true;
    }
    for (int i = 0; i < 4; i++) {
        float cur = ReadAddr<float>(repObj + s_repOffs[i]);
        if (!isfinite(cur) || fabsf(cur) > 1e-5f) {
            WriteAddr<float>(repObj + s_repOffs[i], 0.0f);
        }
    }
}

static void PatchScaleAccumulatorZero(uint64_t scaleObj) {
    if (!isVaildPtr(scaleObj)) return;
    uint64_t sk = ReadAddr<uint64_t>(scaleObj);
    if (!isVaildPtr(sk)) return;

    const bool isSimple = GameOffsetsCheckObjectClass(scaleObj, "LGHPMAKCEDJ");

    int slot = -1;
    for (int i = 0; i < 16; i++) {
        if (s_scaleSaved[i].active && s_scaleSaved[i].ptr == scaleObj) { slot = i; break; }
        if (slot < 0 && !s_scaleSaved[i].active) slot = i;
    }
    if (slot < 0) return;
    SavedScaleAccumEntry &e = s_scaleSaved[slot];
    if (isSimple) {
        if (!e.active || e.ptr != scaleObj) {
            e.ptr = scaleObj;
            e.isSimple = true;
            e.origFloats[0] = ReadAddr<float>(scaleObj + 0x10ULL);
            e.active = true;
        }
        float cur = ReadAddr<float>(scaleObj + 0x10ULL);
        if (isfinite(cur) && fabsf(cur) > 1e-5f && fabsf(cur) <= 100.0f) {
            WriteAddr<float>(scaleObj + 0x10ULL, 0.0f);
        }
        return;
    }

    const uint64_t accOffs[5] = {
        kScaleAccumA ? kScaleAccumA : 0x18ULL,
        kScaleAccumB ? kScaleAccumB : 0x1CULL,
        kScaleAccumC ? kScaleAccumC : 0x20ULL,
        kScaleAccumD ? kScaleAccumD : 0x24ULL,
        kScaleAccumE ? kScaleAccumE : 0x28ULL
    };
    if (!e.active || e.ptr != scaleObj) {
        e.ptr = scaleObj;
        e.isSimple = false;
        for (int i = 0; i < 5; i++) e.origFloats[i] = ReadAddr<float>(scaleObj + accOffs[i]);
        e.active = true;
    }
    for (int i = 0; i < 5; i++) {
        float cur = ReadAddr<float>(scaleObj + accOffs[i]);
        if (isfinite(cur) && fabsf(cur) > 1e-5f && fabsf(cur) <= 100.0f) {
            WriteAddr<float>(scaleObj + accOffs[i], 0.0f);
        }
    }
}

static void PatchGameModeSettingRecoil(uint64_t matchGame) {
    if (!isVaildPtr(matchGame) || !kMatchGameModeSetting) return;
    uint64_t gms = ReadAddr<uint64_t>(matchGame + kMatchGameModeSetting);
    if (!GameOffsetsCheckObjectClass(gms, "GameModeSetting")) return;

    const uint64_t fOffs[6] = {
        kFppVibrateRotateSpeed ? kFppVibrateRotateSpeed : 0xA44ULL,
        kFppRecoilYFactor ? kFppRecoilYFactor : 0xA58ULL,
        kFppRecoilZFactor ? kFppRecoilZFactor : 0xA5CULL,
        kFppRecoilBackwardX ? kFppRecoilBackwardX : 0xA60ULL,
        kFppRecoilBackwardZ ? kFppRecoilBackwardZ : 0xA64ULL,
        kFppCameraMaxfireRotateAngle ? kFppCameraMaxfireRotateAngle : 0xA84ULL
    };
    if (!s_gmsSaved.active || s_gmsSaved.ptr != gms) {
        s_gmsSaved.ptr = gms;
        s_gmsSaved.origFppRecoil  = ReadAddr<uint8_t>(gms + kFppRecoil);
        s_gmsSaved.origFppVibrate = ReadAddr<uint8_t>(gms + kFppVibrateRotate);
        for (int i = 0; i < 6; i++) s_gmsSaved.origFloats[i] = ReadAddr<float>(gms + fOffs[i]);
        s_gmsSaved.active = true;
    }
    if (kFppRecoil && ReadAddr<uint8_t>(gms + kFppRecoil) != 0) {
        WriteAddr<uint8_t>(gms + kFppRecoil, 0);
    }
    if (kFppVibrateRotate && ReadAddr<uint8_t>(gms + kFppVibrateRotate) != 0) {
        WriteAddr<uint8_t>(gms + kFppVibrateRotate, 0);
    }
    for (int i = 0; i < 6; i++) {
        float cur = ReadAddr<float>(gms + fOffs[i]);
        if (isfinite(cur) && fabsf(cur) > 1e-5f) {
            WriteAddr<float>(gms + fOffs[i], 0.0f);
        }
    }
}

static void RestoreAllNoRecoilSaved(void) {
    for (int i = 0; i < 128; i++) {
        if (!s_arrSaved[i].active) continue;
        uint64_t arrPtr = s_arrSaved[i].arrPtr;
        if (!isVaildPtr(arrPtr)) continue;
        int32_t len = ReadAddr<int32_t>(arrPtr + (kIl2CppArrayMaxLength ? kIl2CppArrayMaxLength : 0x18ULL));
        int32_t n = (s_arrSaved[i].count < len) ? s_arrSaved[i].count : len;
        if (n <= 0 || n > 64) continue;
        uint64_t itemsBase = arrPtr + (kIl2CppArrayItems ? kIl2CppArrayItems : 0x20ULL);
        for (int32_t j = 0; j < n; j++) {
            if (isfinite(s_arrSaved[i].origVals[j])) {
                WriteAddr<float>(itemsBase + (uint64_t)j * 4ULL, s_arrSaved[i].origVals[j]);
            }
        }
    }
    for (int i = 0; i < 64; i++) {
        if (!s_gfSlotSaved[i].active) continue;
        uint64_t ctrl = s_gfSlotSaved[i].ctrlPtr;
        if (!GameOffsetsCheckObjectClass(ctrl, "MHCJPPCFDGM")) continue;
        uint64_t base = ctrl + s_gfSlotSaved[i].slotOff;
        for (int j = 0; j < 18; j++) {
            if (s_gfSlotSaved[i].zeroedRecoil[j] && isfinite(s_gfSlotSaved[i].origRecoilFloats[j])) {
                WriteAddr<float>(base + 0x10ULL + (uint64_t)j * 4ULL, s_gfSlotSaved[i].origRecoilFloats[j]);
            }
        }
        for (int j = 0; j < 8; j++) {
            if (s_gfSlotSaved[i].zeroedSpread[j] && isfinite(s_gfSlotSaved[i].origSpreadFloats[j])) {
                WriteAddr<float>(base + 0x88ULL + (uint64_t)j * 4ULL, s_gfSlotSaved[i].origSpreadFloats[j]);
            }
        }
    }
    for (int i = 0; i < 32; i++) {
        if (!s_gfSaved[i].active) continue;
        uint64_t gf = s_gfSaved[i].ptr;
        if (GameOffsetsCheckObjectClass(gf, "WeaponGunFeelProfileData")) {
            for (int b = 0; b < 6; b++) {
                WriteAddr<uint8_t>(gf + s_gfLayout.boolOffs[b], s_gfSaved[i].origBools[b]);
            }
            for (int f = 0; f < 42; f++) {
                if (isfinite(s_gfSaved[i].origFloats[f])) {
                    WriteAddr<float>(gf + s_gfLayout.floatOffs[f], s_gfSaved[i].origFloats[f]);
                }
            }
            for (int j = 0; j < 5; j++) {
                if (isfinite(s_gfSaved[i].origExtraFloats[j])) {
                    WriteAddr<float>(gf + kGunFeelExtraRecoilFloats[j], s_gfSaved[i].origExtraFloats[j]);
                }
            }
            if (isfinite(s_gfSaved[i].origExtraFloats[5])) {
                WriteAddr<float>(gf + kGunFeelVisualYawOff, s_gfSaved[i].origExtraFloats[5]);
            }
        }
    }
    for (int i = 0; i < 64; i++) {
        if (!s_legacyStatsSaved[i].active) continue;
        uint64_t baseAddr = s_legacyStatsSaved[i].baseAddr;
        if (!isVaildPtr(baseAddr)) continue;
        for (int j = 0; j < 3; j++) {
            if (isfinite(s_legacyStatsSaved[i].origFloats[j])) {
                WriteAddr<float>(baseAddr + (uint64_t)j * 4ULL, s_legacyStatsSaved[i].origFloats[j]);
            }
        }
    }
    for (int i = 0; i < 32; i++) {
        if (!s_repSaved[i].active) continue;
        uint64_t rep = s_repSaved[i].ptr;
        if (GameOffsetsCheckObjectClass(rep, "UGCWeaponRepItem")) {
            const uint64_t offs[4] = {
                kRepScatterNum ? kRepScatterNum : 0x224ULL,
                kRepScatterMax ? kRepScatterMax : 0x228ULL,
                kRepScatterSpeed ? kRepScatterSpeed : 0x270ULL,
                kRepScatterMove ? kRepScatterMove : 0x27CULL
            };
            for (int j = 0; j < 4; j++) {
                if (isfinite(s_repSaved[i].origFloats[j])) {
                    WriteAddr<float>(rep + offs[j], s_repSaved[i].origFloats[j]);
                }
            }
        }
    }
    for (int i = 0; i < 16; i++) {
        if (!s_scaleSaved[i].active) continue;
        uint64_t sc = s_scaleSaved[i].ptr;
        if (isVaildPtr(sc) && isVaildPtr(ReadAddr<uint64_t>(sc))) {
            if (s_scaleSaved[i].isSimple) {
                if (isfinite(s_scaleSaved[i].origFloats[0])) {
                    WriteAddr<float>(sc + 0x10ULL, s_scaleSaved[i].origFloats[0]);
                }
                continue;
            }
            const uint64_t accOffs[5] = {
                kScaleAccumA ? kScaleAccumA : 0x18ULL,
                kScaleAccumB ? kScaleAccumB : 0x1CULL,
                kScaleAccumC ? kScaleAccumC : 0x20ULL,
                kScaleAccumD ? kScaleAccumD : 0x24ULL,
                kScaleAccumE ? kScaleAccumE : 0x28ULL
            };
            for (int j = 0; j < 5; j++) {
                if (isfinite(s_scaleSaved[i].origFloats[j])) {
                    WriteAddr<float>(sc + accOffs[j], s_scaleSaved[i].origFloats[j]);
                }
            }
        }
    }
    if (s_gmsSaved.active && GameOffsetsCheckObjectClass(s_gmsSaved.ptr, "GameModeSetting")) {
        uint64_t gms = s_gmsSaved.ptr;
        if (kFppRecoil) WriteAddr<uint8_t>(gms + kFppRecoil, s_gmsSaved.origFppRecoil);
        if (kFppVibrateRotate) WriteAddr<uint8_t>(gms + kFppVibrateRotate, s_gmsSaved.origFppVibrate);
        const uint64_t fOffs[6] = {
            kFppVibrateRotateSpeed ? kFppVibrateRotateSpeed : 0xA44ULL,
            kFppRecoilYFactor ? kFppRecoilYFactor : 0xA58ULL,
            kFppRecoilZFactor ? kFppRecoilZFactor : 0xA5CULL,
            kFppRecoilBackwardX ? kFppRecoilBackwardX : 0xA60ULL,
            kFppRecoilBackwardZ ? kFppRecoilBackwardZ : 0xA64ULL,
            kFppCameraMaxfireRotateAngle ? kFppCameraMaxfireRotateAngle : 0xA84ULL
        };
        for (int j = 0; j < 6; j++) {
            if (isfinite(s_gmsSaved.origFloats[j])) {
                WriteAddr<float>(gms + fOffs[j], s_gmsSaved.origFloats[j]);
            }
        }
    }
    ClearNoRecoilSavedStateLocked();
}

struct WeaponLayoutOffsets {
    uint64_t klass;
    uint64_t handlerOff;
    uint64_t nmStructOff;
    uint64_t oofStatsOff;
    uint64_t gfCtrlOff;
    uint64_t gfProfileOff;
    uint64_t repItemOff;
};
static WeaponLayoutOffsets s_weaponLayoutCache[16]{};

static WeaponLayoutOffsets ResolveWeaponLayout(uint64_t w) {
    WeaponLayoutOffsets def{
        0, 0x80ULL, 0xA8ULL, 0x260ULL, 0x320ULL,
        kWeaponGunFeelProfile ? kWeaponGunFeelProfile : 0x328ULL,
        kWeaponRepItem ? kWeaponRepItem : 0x608ULL
    };
    uint64_t wk = ReadAddr<uint64_t>(w);
    if (!isVaildPtr(wk)) return def;
    for (int i = 0; i < s_weaponLayoutN; i++) {
        if (s_weaponLayoutCache[i].klass == wk) return s_weaponLayoutCache[i];
    }
    WeaponLayoutOffsets res = def;
    res.klass = wk;
    if (uint64_t f = GameOffsetsFindFieldOffset(w, "<AGEGFKNEJKO>k__BackingField")) res.handlerOff = f;
    if (uint64_t f = GameOffsetsFindFieldOffset(w, "LBDPMDNIAOP")) res.nmStructOff = f;
    if (uint64_t f = GameOffsetsFindFieldOffset(w, "HBHGIOANJCL")) res.oofStatsOff = f;
    if (uint64_t f = GameOffsetsFindFieldOffset(w, "ACFKHPBIDAO")) res.gfCtrlOff = f;
    if (uint64_t f = GameOffsetsFindFieldOffset(w, "LFAHJNMAECL")) res.gfProfileOff = f;
    if (uint64_t f = GameOffsetsFindFieldOffset(w, "DLDJFMBHDPP")) res.repItemOff = f;
    if (s_weaponLayoutN < 16) s_weaponLayoutCache[s_weaponLayoutN++] = res;
    return res;
}
} // namespace

void ApplyNoRecoilAndNoSpread(uint64_t matchGame, uint64_t localPlayerPawn, bool enable) {
    pthread_mutex_lock(&s_noRecoilMtx);
    if (!enable) {
        if (s_noRecoilApplied) {
            RestoreAllNoRecoilSaved();
        }
        pthread_mutex_unlock(&s_noRecoilMtx);
        return;
    }
    if (!isVaildPtr(localPlayerPawn)) {
        pthread_mutex_unlock(&s_noRecoilMtx);
        return;
    }

    // 1. Collect all unique weapon objects currently held by localPlayerPawn (incl. dual-wield).
    uint64_t weapons[12]{};
    int wCount = 0;
    auto pushUnique = [&](uint64_t w) {
        if (!isVaildPtr(w) || wCount >= 12) return;
        for (int i = 0; i < wCount; i++) if (weapons[i] == w) return;
        weapons[wCount++] = w;
    };
    auto pushWeapon = [&](uint64_t w) {
        if (!isVaildPtr(w) || wCount >= 12) return;
        uint64_t owner = ReadAddr<uint64_t>(w + 0x60ULL);
        if (owner != localPlayerPawn) return;
        pushUnique(w);
        if (GameOffsetsCheckObjectClass(w, "GBFFIIGJEEJ")) {
            uint64_t subA = ReadAddr<uint64_t>(w + 0x848ULL);
            uint64_t subB = ReadAddr<uint64_t>(w + 0x850ULL);
            uint64_t subC = ReadAddr<uint64_t>(w + 0x858ULL);
            if (isVaildPtr(subA) && ReadAddr<uint64_t>(subA + 0x60ULL) == localPlayerPawn) pushUnique(subA);
            if (isVaildPtr(subB) && ReadAddr<uint64_t>(subB + 0x60ULL) == localPlayerPawn) pushUnique(subB);
            if (isVaildPtr(subC) && ReadAddr<uint64_t>(subC + 0x60ULL) == localPlayerPawn) pushUnique(subC);
        }
    };

    if (kActiveWeapon) pushWeapon(ReadAddr<uint64_t>(localPlayerPawn + kActiveWeapon));
    if (kRuntimeWeapon) pushWeapon(ReadAddr<uint64_t>(localPlayerPawn + kRuntimeWeapon));

    uint64_t holder = kWeaponHolder ? ReadAddr<uint64_t>(localPlayerPawn + kWeaponHolder) : 0;
    if (isVaildPtr(holder) && ReadAddr<uint64_t>(holder + 0x30ULL) == localPlayerPawn) {
        pushWeapon(ReadAddr<uint64_t>(holder + (kHolderActiveWeapon ? kHolderActiveWeapon : 0xA0ULL)));
        pushWeapon(ReadAddr<uint64_t>(holder + 0xA8ULL));
        pushWeapon(ReadAddr<uint64_t>(holder + 0x130ULL));
        uint64_t arr = kHolderWeaponArray ? ReadAddr<uint64_t>(holder + kHolderWeaponArray) : 0;
        if (isVaildPtr(arr)) {
            int len = ReadAddr<int>(arr + kIl2CppArrayMaxLength);
            if (len > 0 && len <= 8) {
                for (int i = 0; i < len; i++) {
                    pushWeapon(ReadAddr<uint64_t>(arr + kIl2CppArrayItems + (uint64_t)i * 8ULL));
                }
            }
        }
    }

    int patchedGf = 0, patchedCtrl = 0, patchedOof = 0, patchedRep = 0;
    for (int i = 0; i < wCount; i++) {
        uint64_t w = weapons[i];
        WeaponLayoutOffsets wl = ResolveWeaponLayout(w);

        uint64_t gfCtrl = ReadAddr<uint64_t>(w + wl.gfCtrlOff);
        if (isVaildPtr(gfCtrl)) {
            PatchGunFeelController(gfCtrl);
            patchedCtrl++;
        }

        uint64_t gf = ReadAddr<uint64_t>(w + wl.gfProfileOff);
        if (isVaildPtr(gf)) {
            PatchGunFeelProfile(gf);
            patchedGf++;
        }

        uint64_t oof = ReadAddr<uint64_t>(w + wl.oofStatsOff);
        if (GameOffsetsCheckObjectClass(oof, "OOFGEFHFPIP")) {
            PatchLegacyScatterTriplet(oof + 0x54ULL); // BOHBLODLOEM / DPAMAOBOODI / LDMJOIFBJKP
            patchedOof++;
        }
        // Weapon inline NMKKGNMIJEJ.BOHBLODLOEM/DPAMAOBOODI/LDMJOIFBJKP (+0xF8..+0x100)
        PatchLegacyScatterTriplet(w + wl.nmStructOff + 0xF8ULL);

        uint64_t handler = ReadAddr<uint64_t>(w + wl.handlerOff);
        if (GameOffsetsCheckObjectClass(handler, "KDHOBFNDLGN")) {
            PatchLegacyScatterTriplet(handler + 0x28ULL + 0xF8ULL);
        }

        uint64_t rep = ReadAddr<uint64_t>(w + wl.repItemOff);
        if (isVaildPtr(rep)) {
            PatchWeaponRepScatter(rep);
            patchedRep++;
        }
    }

    // 2. Zero PlayerAttributes scatter scale accumulators (both LGHPMAKCEDJ +0x10 and OFHFFOHOAFE +0x18..+0x28).
    int patchedAttrs = 0;
    uint64_t attrsOff = kPlayerAttributes ? kPlayerAttributes : 0x7E8ULL;
    uint64_t attrs = ReadAddr<uint64_t>(localPlayerPawn + attrsOff);
    if (GameOffsetsCheckObjectClass(attrs, "PlayerAttributes")) {
        const uint64_t attrPtrOffs[4] = {
            kAttrsBuffWeaponScatterScale,
            kAttrsBuffEcaWeaponScatterScale,
            kAttrsBuffEcaScatterNumScale,
            kAttrsBuffEcaScatterMaxScale
        };
        for (int i = 0; i < 4; i++) {
            if (attrPtrOffs[i]) {
                uint64_t sc = ReadAddr<uint64_t>(attrs + attrPtrOffs[i]);
                if (isVaildPtr(sc)) {
                    PatchScaleAccumulatorZero(sc);
                    patchedAttrs++;
                }
            }
        }
    }

    // 3. Zero FPP camera recoil/shake in GameModeSetting if available.
    if (isVaildPtr(matchGame)) {
        PatchGameModeSettingRecoil(matchGame);
    }

    static double s_lastLog = 0;
    double nowT = CFAbsoluteTimeGetCurrent();
    if (nowT - s_lastLog > 8.0) {
        s_lastLog = nowT;
        NSLog(@"[NoRecoil] w=%d ctrl=%d gf=%d oof=%d rep=%d attrs=%d",
              wCount, patchedCtrl, patchedGf, patchedOof, patchedRep, patchedAttrs);
    }

    s_noRecoilApplied = true;
    pthread_mutex_unlock(&s_noRecoilMtx);
}
