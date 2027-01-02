#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>   // CACurrentMediaTime, the retry log throttle
#import "GameOffsets.h"
#import "ESPPrefs.h"
#import "offsetmax.h"
#import "pid.h"
#import "MDShield.h"

#include <string.h>
#include <pthread.h>
#import "../DSMemory.h"

// Obfuscated target identifiers (zero plaintext __cstring)
static constexpr GameOffsets kOffsetsFF = {
    .GameFacadeTypeInfo = 0xB9FB3C0, // 1.135.1: COW.GameFacade_TypeInfo (script.json)
    .TypeInfoStatics = 0xB8,
    .CurrentGame = 0x0,
    .CurrentMatchGame = 0x8,
    .Match = 0x90,
    .MatchLocalPlayer = 0xD8,
    .MatchGameSceneLoaded = 0x148, // 1.135.1: MatchGame.m_SceneLoaded
    .CameraControllerManager = 0xE0, // 1.135.1: MatchGame.m_CameraControllerManager
    .MainCamera = 0x20,
    .CameraInner = 0x10,
    .ViewMatrixOff = 0x80,
    .ProjMatrixOff = 0xC0,
    .BodyPartTransNode = 0x10,
    .HeadNode = 0x720, // 1.135.1: Player.HMLALBOMDAL
    .HipNode = 0x728, // 1.135.1: Player.INEPNBALPHG
    .LeftAnkleNode = 0x758, // 1.135.1: Player.APHIAECBMMD
    .RightAnkleNode = 0x760, // 1.135.1: Player.EEFKPLNIDLN
    .RightToeNode = 0x770, // 1.135.1: Player.EFHCJPCCEHA
    .LeftToeNode = 0x768, // 1.135.1: Player.OFOPKIODGPG
    .LeftShoulderNode = 0x788, // 1.135.1: Player.MICENIOIEPG (bone_LeftArm)
    .RightShoulderNode = 0x790, // 1.135.1: Player.DIDMKIFFHKD (bone_RightArm)
    .NeckNode = 0x730,    // 1.135.1: Player.KNJOKBDGPMN (bone_Neck)
    .ChestNode = 0xA88,   // 1.135.1: Player.CNLGKDEADPG (bone_Spine1)
    .SpineNode = 0xA80,   // 1.135.1: Player.LJIGGAOOHDF (bone_Spine)
    .LeftHandNode = 0x7A0, // 1.135.1: Player.CFHOCGBOEEH
    .RightHandNode = 0x798, // 1.135.1: Player.FOGNMODFNDO
    .LeftElbowNode = 0x7B0, // 1.135.1: Player.AFPCCHJCJHB
    .RightElbowNode = 0x7A8, // 1.135.1: Player.JJHDJGHFMEL
    .PlayerIDStruct = 0x480, // 1.135.1: Player.JDDGEGLJPPD
    .PlayerID = 0x480, // 1.135.1: Player.JDDGEGLJPPD
    .UserID = 0x470, // 1.135.1: Player.KOFIDKBHDBD
    .IsClientBot = 0x518, // 1.135.1: Player.IsClientBot
    .IsDead = 0x7C, // 1.135.1: AttackableEntity.AEPALDBECFK
    .EntityRecycled = 0x28, // 1.135.1: GCommon.Entity.m_Recycle
    .EntityNeedUpdate = 0x20, // 1.135.1: GCommon.Entity.NeedUpdate
    .DataPool = 0x70,
    .DataPoolInner = 0x10,
    .DataPoolEntriesBase = 0x20,
    .DataPoolEntryStride = 0x8,
    .DataPoolValue = 0x18,
    .AimRotation = 0x68C, // 1.135.1: Player.<FABFBCAOJLP>k__BackingField
    .AimRotationAux = 0x6A8, // 1.135.1: Player.<OKOONBOMFOO>k__BackingField
    .CurrentAimRotation = 0x1C94, // 1.135.1: Player.m_CurrentAimRotation
    .CallSetAimRotationCount = 0x890, // 1.135.1: Player.CallSetAimRotationCount
    .UserControlHandler = 0x548, // 1.135.1: Player.CFGCFOJMDMO
    .AimSampleX = 0xA8,          // 1.135.1: UserControlHandler.m_aimInputSampleX
    .AimSampleY = 0xB0,          // 1.135.1: UserControlHandler.m_aimInputSampleY
    .AimSampleHead = 0xB8,       // 1.135.1: UserControlHandler.m_aimInputSampleHead
    .AimSampleFilled = 0xBC,     // 1.135.1: UserControlHandler.m_aimInputSampleFilled
    .AimSampleTickCounter = 0xC0, // 1.135.1: UserControlHandler.m_aimInputSampleTickCounter
    .AimAssistTypeInfo = 0xBA010D8, // 1.135.1: COW.GamePlay.OJEPLDGCFEF_TypeInfo (script.json)
    .AaStaticKnolgmjlcef = 0x24, // 1.135.1: OJEPLDGCFEF.CIENOMIFCGA
    .AaStaticNfkcllpalej = 0x28, // 1.135.1: OJEPLDGCFEF.IKGBOLNDFCP
    .GameVarDefTypeInfo = 0xB9FB470, // 1.135.1: COW.GameVarDef_TypeInfo (script.json)
    .GvdEnableCheckBuf = 0x48B4,       // 1.135.1: GameVarDef.EnableCheckBuf
    .GvdEnableAimInputSample = 0x48B5, // 1.135.1: GameVarDef.EnableAimInputSample
    .GvdAimInputSampleCount = 0x48B8,  // 1.135.1: GameVarDef.AimInputSampleCount
    .GvdAimInputSampleIntervalTick = 0x48BC, // 1.135.1: GameVarDef.AimInputSampleIntervalTick
    .GvdEnableInternalSetRotation = 0x104, // 1.135.1: GameVarDef.EnableInternalSetRotation
    .GvdRotationPlan = 0x3AE4, // 1.135.1: GameVarDef.RotationPlan
    .CheckBufPending = 0x6C8,  // 1.135.1: Player.<OOMHCFJHOOJ>k__BackingField
    .AimAssistPtr = 0x6B8, // 1.135.1: Player.m_AimAssist
    .AimAssistIceWallPtr = 0x6C0, // 1.135.1: Player.m_AimAssistForIceWall
    .EAimAssistMode = 0x6E0, // 1.135.1: Player.AEMKEONCNGA
    .PlayerAnimComponent = 0x7E0, // 1.135.1: Player.FCJAEEBIPPK
    .PlayerAttributes = 0x7E8, // 1.135.1: Player.PPDMHPONIEF
    .RunSpeedUpScale = 0x2C8, // 1.135.1: PlayerAttributes.RunSpeedUpScale
    .IsFiring = 0x2220, // 1.135.1: Player.KIEFNNHJJPN (EMKNPFMCLNB StartFireState enum)
    .IsPrepareAttack = 0x8C8, // 1.135.1: Player.<DDBPMDMHGBL>k__BackingField
    .LastFireBtnDownTime = 0x19EC, // 1.135.1: Player.LastFireBtnDownTime
    .LastPlayBulletTrackEffectTime = 0xF4C, // 1.135.1: Player.LastPlayBulletTrackEffectTime
    .LastSmartFireTime = 0xEB0, // 1.135.1: Player.LastSmartFireTime
    .VisibleObj = 0xB68, // 1.135.1: Player.BCPEOONICPE
    .VisibleObjFlags = 0x10,
    .ISVisibleCamera = 0x1,
    .ISVisibleDynamicPVS = 0x100000,
    .ISVisibleFPPMask = 0xFFFBFFFF,
    .MainCameraTransform = 0x460, // 1.135.1: Player.NDBNNJBNHOJ/MainCameraTransform
    .MyPhysXData = 0x2178, // 1.135.1: Player.MIFFPBABMFI (Player.DLELIGPICPB)
    .PhxNpeononogeo = 0x20, // 1.135.1: Player.DLELIGPICPB.<LHMHGMPCPPA>k__BackingField
    .GhgState = 0x10, // 1.135.1: Player.DHOPOCELBFA.BNFHMOOALBD
    .Knocked = 0x13C8, // 1.135.1: Player.IsKnockedDownBleed
    .BeingRescuredState = 0x207A, // 1.135.1: Player.HFODKLJFMDD
    .MatchPlayerDict = 0x128,
    .DictEntries = 0x18,
    .DictCount = 0x20,
    .Il2CppArrayMaxLength = 0x18,
    .Il2CppArrayItems = 0x20,
    .DictEntryStrideBytePlayer = 0x28,
    .DictEntryValueOffByte = 0x20,
    .TransformInner = 0x10,
    .TransformMatrix = 0x38,
    .TransformIndex = 0x40,
    .MatrixList = 0x18,
    .MatrixIndices = 0x20,
    .Nickname = 0x508, // 1.135.1: Player.ELAEOPJOCGD
    .StringFirstChar = 0x14,
    .ActiveWeapon = 0x678, // 1.135.1: Player.ActiveUISightingWeapon
    .WeaponID = 0x600,
    .WeaponCategory = 0xC4,
    .WeaponHolder = 0x7C0, // 1.135.1: Player.OBLDMCJDNGE (AACOHFNEAJJ)
    .HolderActiveWeapon = 0xA0, // 1.135.1: AACOHFNEAJJ.HMFOKBKKIAP
    .WeaponRepItem = 0x608, // 1.135.1: LLKBKJNHFAO.DLDJFMBHDPP (UGCWeaponRepItem)
    .SwitchWeaponTime = 0x294, // 1.135.1: UGCWeaponRepItem.<SwitchWeaponTime>k__BackingField
    .PreSwitchWeaponTime = 0x298, // 1.135.1: UGCWeaponRepItem.<PreSwitchWeaponTime>k__BackingField
    .PostSwitchWeaponTime = 0x29C, // 1.135.1: UGCWeaponRepItem.<PostSwitchWeaponTime>k__BackingField
    .NicknameDisplay = 0x510, // 1.135.1: Player.NicknameDisplay
    .HitObjectInfo = 0xF18, // 1.135.1: Player.AHIECPJOJOL (JNHPMNJDKEN)
    .HitObjectInfoAlt = 0xF20, // 1.135.1: Player.BDIDJEBPDHD (JNHPMNJDKEN)
    .HitObjectDir = 0x40, // 1.135.1: JNHPMNJDKEN.DMHAABEHJFF
    .HitObjectOrigin = 0x4C, // 1.135.1: JNHPMNJDKEN.DBLKHBPJNBJ
    .FollowCameraObj = 0x710, // 1.135.1: Player.NPIGAIENJIN (FollowCamera)
    .FollowCameraDistance = 0x70,
    .VehicleIAmIn = 0x9B8, // 1.135.1: Player.GBAOHOKAIGP
    .LevelStropIAmOn = 0x9D0, // 1.135.1: Player.MKKLFDLCPLL
    .RootNode = 0x718, // 1.135.1: Player.JPACKCKBADE
    .PlayerTransform = 0x780, // 1.135.1: Player.DHAEKPLOBKB
    .LastAimingTargetFromWeapon = 0xF30, // 1.135.1: Player.<CIAJAPHKPFN>k__BackingField
    .BaseGameUIScene = 0x10,
    .UIInGameScenePrepareCtrl = 0x780, // 1.135.1: UIInGameScene.m_PrepareCtrl
    .UIInGameSceneQuickUseMedkit = 0xAA8, // 1.135.1: UIInGameScene.m_UIHudQuickUseMedkitController
    .PrepTimerStartTime = 0xB8, // 1.135.1: UIHudPreparationTimerController.m_StartTime
    .PrepTimerTotalTime = 0xBC, // 1.135.1: UIHudPreparationTimerController.m_TotalTime
    .PrepTimerContextType = 0xC0, // 1.135.1: UIHudPreparationTimerController.m_ContextType
    .PrepTimerStage1Time = 0xC4, // 1.135.1: UIHudPreparationTimerController.m_Stage1Time
    .PrepTimerIsFinished = 0x130, // 1.135.1: UIHudPreparationTimerController.m_IsPrepareFinished
    .PrepTimerProgressSpeed = 0x150, // 1.135.1: UIHudPreparationTimerController.m_CurrentProgressSpeed
    .PrepTimerProgressRate = 0x154, // 1.135.1: UIHudPreparationTimerController.m_CurrentProgressRate
    .PlayerPrepTimerType = 0x53C, // 1.135.1: Player.BLDEBJAKPDA
    .PlayerNetPrepDuration = 0x2970, // 1.135.1: PlayerNetwork.PEHHEHKAJGG
    .PlayerNetPrepType = 0x2974, // 1.135.1: PlayerNetwork.KDBMOIFICMD
    .PlayerNetPrepFloatA = 0x2984, // 1.135.1: PlayerNetwork.NNEPMOOMOCD
    .PlayerNetPrepFloatB = 0x2988, // 1.135.1: PlayerNetwork.MGJEEOHPMIO
    .PlayerIsCuring = 0x572, // 1.135.1: Player.<POIIEAOLGPN>k__BackingField
    .PlayerIsPreparing = 0x573, // 1.135.1: Player.<DNGGJECOONL>k__BackingField
    .PlayerIsEating = 0x574, // 1.135.1: Player.<LLOFOGGLGKK>k__BackingField
    .PlayerIsRepairing = 0x575, // 1.135.1: Player.<GNHCMHGFPDE>k__BackingField
    .PlayerNetPrepFloatC = 0x298C, // 1.135.1: PlayerNetwork.MIPAAAJMPGG
    .PlayerNetPrepFloatD = 0x29A0, // 1.135.1: PlayerNetwork.MPBPNMJLOEE
    .WeaponConsumableCsv = 0x68,
    .WeaponConsumableCsvFloatA = 0x24,
    .WeaponConsumableCsvFloatB = 0x28,
    .WeaponConsumableCsvFloatC = 0x40,
    .WeaponRepairRepItem = 0x78,
    .WeaponFirstAidRepItem = 0x80,
    .WeaponInhalerRepItem = 0x88,
    .UGCFirstAidDuration = 0x34,
    .UGCFirstAidPretime = 0x38,
    .UGCRepairPreTime = 0x20,
    .RepFireInterval = 0x208, // 1.135.1: UGCWeaponRepItem.<FireInterval>k__BackingField
    .RepRepeatFireInterval = 0x230, // 1.135.1: UGCWeaponRepItem.<RepeatFireInterval>k__BackingField
    .RepScatterNum = 0x224, // 1.135.1: UGCWeaponRepItem.<ScatterNum>k__BackingField
    .RepScatterMax = 0x228, // 1.135.1: UGCWeaponRepItem.<ScatterMax>k__BackingField
    .RepScatterSpeed = 0x270, // 1.135.1: UGCWeaponRepItem.<ScatterSpeed>k__BackingField
    .RepScatterRecoverSpeed = 0x274, // 1.135.1: UGCWeaponRepItem.<ScatterRecoverSpeed>k__BackingField
    .RepScatterMove = 0x27C, // 1.135.1: UGCWeaponRepItem.<ScatterMove>k__BackingField
    .AttrsBuffWeaponScatterScale = 0x118, // 1.135.1: PlayerAttributes.BuffWeaponScatterScale
    .AttrsBuffEcaWeaponScatterScale = 0x120, // 1.135.1: PlayerAttributes.BuffEcaWeaponScatterScale
    .AttrsBuffEcaScatterNumScale = 0x128, // 1.135.1: PlayerAttributes.BuffEcaScatterNumScale
    .AttrsBuffEcaScatterMaxScale = 0x130, // 1.135.1: PlayerAttributes.BuffEcaScatterMaxScale
    .AttrsBuffEcaIgnoreWeaponScatter = 0x358, // 1.135.1: PlayerAttributes.BuffEcaIgnoreWeaponScatter
    .AttrsReloadNoConsumeAmmo = 0x110, // 1.135.1: PlayerAttributes.ReloadNoConsumeAmmoclip
    .AttrsShootNoReload = 0x111,       // 1.135.1: PlayerAttributes.ShootNoReload
    .AttrsFireIntervalScale = 0x260, // 1.135.1: PlayerAttributes.GMCAOAJCOOK
    .AttrsFireIntervalScaleTwo = 0x278, // 1.135.1: PlayerAttributes.HPNHJCOGGHJ
    .AttrsFireIntervalScaleBuffECA = 0x270, // 1.135.1: PlayerAttributes.FireIntervalScaleBuffECA_AccumulateWithBounds
    .ScaleAccumA = 0x18,
    .ScaleAccumB = 0x1C,
    .ScaleAccumC = 0x20,
    .ScaleAccumD = 0x24,
    .ScaleAccumE = 0x28,
    .SafeRefHashSet = 0x10,
    .HashSetBuckets = 0x10,
    .HashSetSlots = 0x18,
    .HashSetCount = 0x20,
    .HashSetLastIndex = 0x24,
    .HashSetFreeList = 0x28,
    .FppGameModeEnable = 0x9F9, // 1.135.1: GameModeSetting.FPPGameModeEnable
    .FppRecoil = 0xA40, // 1.135.1: GameModeSetting.FPPRecoil
    .FppVibrateRotate = 0xA41, // 1.135.1: GameModeSetting.FPPVibrateRotate
    .FppVibrateRotateSpeed = 0xA44, // 1.135.1: GameModeSetting.FPPVibrateRotateSpeed
    .FppRecoilYCycleTime = 0xA50, // 1.135.1: GameModeSetting.FPPRecoilYCycleTime
    .FppRecoilZCycleTime = 0xA54, // 1.135.1: GameModeSetting.FPPRecoilZCycleTime
    .FppRecoilYFactor = 0xA58, // 1.135.1: GameModeSetting.FPPRecoilYFactor
    .FppRecoilZFactor = 0xA5C, // 1.135.1: GameModeSetting.FPPRecoilZFactor
    .FppRecoilBackwardX = 0xA60, // 1.135.1: GameModeSetting.FPPRecoilBackwardX
    .FppRecoilBackwardZ = 0xA64, // 1.135.1: GameModeSetting.FPPRecoilBackwardZ
    .FppRecoilBackwardSpeed = 0xA68, // 1.135.1: GameModeSetting.FPPRecoilBackwardSpeed
    .FppCameraMaxfireRotateAngle = 0xA84, // 1.135.1: GameModeSetting.FPPCameraMaxfireRotateAngle
    .FppCameraFireRotateTime = 0xA88, // 1.135.1: GameModeSetting.FPPCameraFireRotateTime
    .RuntimeWeapon = 0x1970, // 1.135.1: Player.CEMHJOIHAHH
    .AvatarManager = 0x7F0,  // 1.135.1: Player.BOMCDKLAAPD
    .AvatarMgrIsRecycled = 0xB8, // 1.135.1: AvatarManager.IsRecycled
    .AvatarMgrAvatar = 0x138,    // 1.135.1: AvatarManager.HCKAJAKHCNJ
    .AvatarObjIsVisible = 0x109, // 1.135.1: UmaAvatarSimple.IsVisible
    .CapsuleHuman = 0xBD0,       // 1.135.1: Player.BFOPFGBNIKN
    .CapsuleCollider = 0xBD8,    // 1.135.1: Player.BNEBOGAOHLN
    .VehicleAimingCameraPos = 0x348, // 1.135.1: Vehicle.AimingCameraPos
    .PlayerMatchByteDict = 0x148, // 1.135.1: Match.MIFJEJHFJHE
    .MatchGameModeSetting = 0x98, // 1.135.1: MatchGame.m_GameModeSetting
    .WeaponGunFeelProfile = 0x328, // 1.135.1: LLKBKJNHFAO.LFAHJNMAECL
    .HolderWeaponArray = 0x88, // 1.135.1: AACOHFNEAJJ.DNGAGPIMOCL
    .HitInfoTypeInfo = 0xB9FDEA8, // 1.135.1: COW.GamePlay.JNHPMNJDKEN_TypeInfo
    .AttrsMedkitFasterRate = 0x104, // 1.135.1: PlayerAttributes.FSModeUseMedikitFasterRate
    .PlayerSwapWeaponTime = 0x888,  // 1.135.1: Player.EGMDNABDNOM
    .WeaponOwner = 0x60,            // 1.135.1: LGDPEFPFOBK.<NPLGDPBPNIM>k__BackingField
    .WeaponPreSwitchTime = 0x100,   // 1.135.1: LLKBKJNHFAO.LDMJOIFBJKP
    .WeaponPostSwitchTime = 0x104,  // 1.135.1: LLKBKJNHFAO.HDFANEOIHID
    .WeaponSwitchTime = 0x108,      // 1.135.1: LLKBKJNHFAO.GMLKMMMIBEB
    .WeaponCsvData = 0x260,         // 1.135.1: LLKBKJNHFAO.HBHGIOANJCL
    .WeaponGunFeelCtrl = 0x320,     // 1.135.1: LLKBKJNHFAO gun-feel controller
    .WeaponCombineType = 0x488,     // 1.135.1: LLKBKJNHFAO.OCHKILJGAMA
    .RepCombineType = 0x238,        // 1.135.1: UGCWeaponRepItem.<CombineType>k__BackingField
    .UIMaleAvatarTypeInfo = 0xBA0F1A8,            // 1.135.1: COW.UIMaleAvatar_TypeInfo
    .UIModelManagerSingletonTypeInfo = 0xBA8B100, // 1.135.1: GCommon.SingletonModule<UIModelManager>_TypeInfo
    .UIMaleAvatarLocalAvatar = 0x0,
    .UIAvatarReady = 0xB8,
    .UIAvatarPendingBuild = 0xBD,
    .UIAvatarResetOnEnable = 0xF0,
    .UIStatedInternalState = 0x3B8,
    .UIStatedCurrentState = 0x3C0,
    .UIStatedSlotClothes = 0x90,
    .UIAvatarStateAvatarId = 0x10,
    .UIAvatarStateSkinColor = 0x1C,
    .UIAvatarStateClothes = 0x28,
    .WardrobeItemId = 0x30,
    .WardrobeItemType = 0x34,
    .UIModelMgrModelLists = 0x20,
    .UIModelAvatarCurrent = 0x38,
    .UIModelAvatarDataDirty = 0x10,
    .UIModelAvatarDataId = 0x14,
    .UIModelAvatarDataIsFemale = 0x18,
    .UIModelAvatarDataSkinColor = 0x1C,
    .UIModelAvatarDataClothDict = 0x28,
    .AvatarMgrPAvatarData = 0xC0,
    .PAvatarDataAvatarId = 0x10,
    .PAvatarDataSkinColor = 0x14,
    .PAvatarDataClothes = 0x18,
    .SingletonModuleAppContextTypeInfo = 0xBA03D88, // 1.135.1: GCommon.SingletonModuleAppContext_TypeInfo
    .LocManagerTypeInfo = 0xB9FF590,                // 1.135.1: GCommon.LocManager_TypeInfo
    .LocManagerGetInstanceMethod = 0xBA8BCA8,       // 1.135.1: Method$TsiU.TSingleton<LocManager>.get_instance()
    .LocManagerTranslationsOff = 0x50,              // 1.135.1: LocManager.m_LocTextTranslations
    .CSSharedItemDataManagerTypeInfo = 0xB9F7418,   // 1.135.1: COW.CSSharedItemDataManager_TypeInfo
    .WardrobeManagerDictOff = 0x20,                 // 1.135.1: AvatarWardrobeDataManager.m_dictIdToWardrobeData
    .WardrobeManagerSetsDictOff = 0x68,             // 1.135.1: AvatarWardrobeDataManager.m_dictWardrobeSets
    .WardrobeAvatarIdOff = 0x28,                    // 1.135.1: AvatarWardrobeData.avatarID
    .WardrobeSetIdOff = 0x2C,                       // 1.135.1: AvatarWardrobeData.setID
    .CSItemDictOff = 0x20,                          // 1.135.1: CSSharedItemDataManager.m_dictIdToCSItemData
    .CSItemNameIdOff = 0x14,                        // 1.135.1: CSSharedItemData.nameId
    .CSItemRareOff = 0x20,                          // 1.135.1: CSSharedItemData.Rare
};

// Target-profile MAX — values from offsetmax.h
static constexpr GameOffsets kOffsetsFFMax = {
    .GameFacadeTypeInfo = MAX_kGameFacadeTypeInfo,
    .TypeInfoStatics = MAX_kTypeInfoStatics,
    .CurrentGame = MAX_kCurrentGame,
    .CurrentMatchGame = MAX_kCurrentMatchGame,
    .Match = MAX_kMatch,
    .MatchLocalPlayer = MAX_kMatchLocalPlayer,
    .MatchGameSceneLoaded = MAX_kMatchGameSceneLoaded,
    .CameraControllerManager = MAX_kCameraControllerManager,
    .MainCamera = MAX_kMainCamera,
    .CameraInner = MAX_kCameraInner,
    .ViewMatrixOff = MAX_kViewMatrixOff,
    .ProjMatrixOff = MAX_kProjMatrixOff,
    .BodyPartTransNode = MAX_kBodyPartTransNode,
    .HeadNode = MAX_kHeadNode,
    .HipNode = MAX_kHipNode,
    .LeftAnkleNode = MAX_kLeftAnkleNode,
    .RightAnkleNode = MAX_kRightAnkleNode,
    .RightToeNode = MAX_kRightToeNode,
    .LeftToeNode = MAX_kLeftToeNode,
    .LeftShoulderNode = MAX_kLeftShoulderNode,
    .RightShoulderNode = MAX_kRightShoulderNode,
    .NeckNode = MAX_kNeckNode,
    .ChestNode = MAX_kChestNode,
    .SpineNode = MAX_kSpineNode,
    .LeftHandNode = MAX_kLeftHandNode,
    .RightHandNode = MAX_kRightHandNode,
    .LeftElbowNode = MAX_kLeftElbowNode,
    .RightElbowNode = MAX_kRightElbowNode,
    .PlayerIDStruct = MAX_kPlayerIDStruct,
    .PlayerID = MAX_kPlayerID,
    .UserID = MAX_kUserID,
    .IsClientBot = MAX_kIsClientBot,
    .IsDead = MAX_kIsDead,
    .EntityRecycled = MAX_kEntityRecycled,
    .EntityNeedUpdate = MAX_kEntityNeedUpdate,
    .DataPool = MAX_kDataPool,
    .DataPoolInner = MAX_kDataPoolInner,
    .DataPoolEntriesBase = MAX_kDataPoolEntriesBase,
    .DataPoolEntryStride = MAX_kDataPoolEntryStride,
    .DataPoolValue = MAX_kDataPoolValue,
    .AimRotation = MAX_kAimRotation,
    .AimRotationAux = MAX_kAimRotationAux,
    .CurrentAimRotation = MAX_kCurrentAimRotation,
    .CallSetAimRotationCount = MAX_kCallSetAimRotationCount,
    .UserControlHandler = MAX_kUserControlHandler, // TH 0x4D0 + 8 = 0x4D8
    .AimSampleX = 0xA0, // UserControlHandler object layout — same as TH
    .AimSampleY = 0xA8,
    .AimSampleHead = 0xB0,
    .AimSampleFilled = 0xB4,
    .AimSampleTickCounter = 0xB8,
    .AimAssistTypeInfo = MAX_kAimAssistTypeInfo,
    .AaStaticKnolgmjlcef = MAX_kAaStaticKnolgmjlcef,
    .AaStaticNfkcllpalej = MAX_kAaStaticNfkcllpalej,
    .GameVarDefTypeInfo = MAX_kGameVarDefTypeInfo,
    .GvdEnableCheckBuf = MAX_kGvdEnableCheckBuf,
    .GvdEnableAimInputSample = MAX_kGvdEnableAimInputSample,
    .GvdAimInputSampleCount = MAX_kGvdAimInputSampleCount,
    .GvdAimInputSampleIntervalTick = MAX_kGvdAimInputSampleIntervalTick,
    .GvdEnableInternalSetRotation = MAX_kGvdEnableInternalSetRotation,
    .GvdRotationPlan = MAX_kGvdRotationPlan,
    .CheckBufPending = 0x62C, // TH 0x624 + MAX mid-field +8 (AimRot 0x61c→0x624 bool, Aux 0x630)
    .AimAssistPtr = MAX_kAimAssistPtr,
    .AimAssistIceWallPtr = MAX_kAimAssistIceWallPtr,
    .EAimAssistMode = MAX_kEAimAssistMode,
    .PlayerAnimComponent = MAX_kPlayerAnimComponent,
    .PlayerAttributes = MAX_kPlayerAttributes,
    .RunSpeedUpScale = MAX_kRunSpeedUpScale,
    .IsFiring = MAX_kIsFiring,
    .IsPrepareAttack = MAX_kIsPrepareAttack,
    .LastFireBtnDownTime = MAX_kLastFireBtnDownTime,
    .LastPlayBulletTrackEffectTime = MAX_kLastPlayBulletTrackEffectTime,
    .LastSmartFireTime = MAX_kLastSmartFireTime,
    .VisibleObj = MAX_kVisibleObj,
    .VisibleObjFlags = MAX_kVisibleObjFlags,
    .ISVisibleCamera = MAX_kISVisibleCamera,
    .ISVisibleDynamicPVS = MAX_kISVisibleDynamicPVS,
    .ISVisibleFPPMask = MAX_kISVisibleFPPMask,
    .MainCameraTransform = MAX_kMainCameraTransform,
    .MyPhysXData = MAX_kMyPhysXData,
    .PhxNpeononogeo = MAX_kPhxNpeononogeo,
    .GhgState = MAX_kGhgState,
    .Knocked = MAX_kKnocked,
    .BeingRescuredState = MAX_kBeingRescuredState,
    .MatchPlayerDict = MAX_kMatchPlayerDict,
    .DictEntries = MAX_kDictEntries,
    .DictCount = MAX_kDictCount,
    .Il2CppArrayMaxLength = MAX_kIl2CppArrayMaxLength,
    .Il2CppArrayItems = MAX_kIl2CppArrayItems,
    .DictEntryStrideBytePlayer = MAX_kDictEntryStrideBytePlayer,
    .DictEntryValueOffByte = MAX_kDictEntryValueOffByte,
    .TransformInner = MAX_kTransformInner,
    .TransformMatrix = MAX_kTransformMatrix,
    .TransformIndex = MAX_kTransformIndex,
    .MatrixList = MAX_kMatrixList,
    .MatrixIndices = MAX_kMatrixIndices,
    .Nickname = MAX_kNickname,
    .StringFirstChar = MAX_kStringFirstChar,
    .ActiveWeapon = MAX_kActiveWeapon,
    .WeaponID = MAX_kWeaponID,
    .WeaponCategory = MAX_kWeaponCategory,
    .WeaponHolder = MAX_kWeaponHolder,
    .HolderActiveWeapon = MAX_kHolderActiveWeapon,
    .WeaponRepItem = MAX_kWeaponRepItem,
    .SwitchWeaponTime = MAX_kSwitchWeaponTime,
    .PreSwitchWeaponTime = MAX_kPreSwitchWeaponTime,
    .PostSwitchWeaponTime = MAX_kPostSwitchWeaponTime,
    .NicknameDisplay = MAX_kNicknameDisplay,
    .HitObjectInfo = MAX_kHitObjectInfo,
    .HitObjectInfoAlt = MAX_kHitObjectInfoAlt,
    .HitObjectDir = MAX_kHitObjectDir,
    .HitObjectOrigin = MAX_kHitObjectOrigin,
    .FollowCameraObj = MAX_kFollowCameraObj,
    .FollowCameraDistance = MAX_kFollowCameraDistance,
    .VehicleIAmIn = MAX_kVehicleIAmIn,
    .LevelStropIAmOn = MAX_kLevelStropIAmOn,
    .RootNode = MAX_kRootNode,
    .PlayerTransform = MAX_kPlayerTransform,
    .LastAimingTargetFromWeapon = MAX_kLastAimingTargetFromWeapon,
    .BaseGameUIScene = MAX_kBaseGameUIScene,
    .UIInGameScenePrepareCtrl = MAX_kUIInGameScenePrepareCtrl,
    .UIInGameSceneQuickUseMedkit = MAX_kUIInGameSceneQuickUseMedkit,
    .PrepTimerStartTime = MAX_kPrepTimerStartTime,
    .PrepTimerTotalTime = MAX_kPrepTimerTotalTime,
    .PrepTimerContextType = MAX_kPrepTimerContextType,
    .PrepTimerStage1Time = MAX_kPrepTimerStage1Time,
    .PrepTimerIsFinished = MAX_kPrepTimerIsFinished,
    .PrepTimerProgressSpeed = MAX_kPrepTimerProgressSpeed,
    .PrepTimerProgressRate = MAX_kPrepTimerProgressRate,
    .PlayerPrepTimerType = MAX_kPlayerPrepTimerType,
    .PlayerNetPrepDuration = MAX_kPlayerNetPrepDuration,
    .PlayerNetPrepType = MAX_kPlayerNetPrepType,
    .PlayerNetPrepFloatA = MAX_kPlayerNetPrepFloatA,
    .PlayerNetPrepFloatB = MAX_kPlayerNetPrepFloatB,
    .PlayerIsCuring = MAX_kPlayerIsCuring,
    .PlayerIsPreparing = MAX_kPlayerIsPreparing,
    .PlayerIsEating = MAX_kPlayerIsEating,
    .PlayerIsRepairing = MAX_kPlayerIsRepairing,
    .PlayerNetPrepFloatC = MAX_kPlayerNetPrepFloatC,
    .PlayerNetPrepFloatD = MAX_kPlayerNetPrepFloatD,
    .WeaponConsumableCsv = MAX_kWeaponConsumableCsv,
    .WeaponConsumableCsvFloatA = MAX_kWeaponConsumableCsvFloatA,
    .WeaponConsumableCsvFloatB = MAX_kWeaponConsumableCsvFloatB,
    .WeaponConsumableCsvFloatC = MAX_kWeaponConsumableCsvFloatC,
    .WeaponRepairRepItem = MAX_kWeaponRepairRepItem,
    .WeaponFirstAidRepItem = MAX_kWeaponFirstAidRepItem,
    .WeaponInhalerRepItem = MAX_kWeaponInhalerRepItem,
    .UGCFirstAidDuration = MAX_kUGCFirstAidDuration,
    .UGCFirstAidPretime = MAX_kUGCFirstAidPretime,
    .UGCRepairPreTime = MAX_kUGCRepairPreTime,
    .RepFireInterval = MAX_kRepFireInterval,
    .RepRepeatFireInterval = MAX_kRepRepeatFireInterval,
    .RepScatterNum = MAX_kRepScatterNum,
    .RepScatterMax = MAX_kRepScatterMax,
    .RepScatterSpeed = MAX_kRepScatterSpeed,
    .RepScatterRecoverSpeed = MAX_kRepScatterRecoverSpeed,
    .RepScatterMove = MAX_kRepScatterMove,
    .AttrsBuffWeaponScatterScale = MAX_kAttrsBuffWeaponScatterScale,
    .AttrsBuffEcaWeaponScatterScale = MAX_kAttrsBuffEcaWeaponScatterScale,
    .AttrsBuffEcaScatterNumScale = 0x128,
    .AttrsBuffEcaScatterMaxScale = 0x130,
    .AttrsBuffEcaIgnoreWeaponScatter = MAX_kAttrsBuffEcaIgnoreWeaponScatter,
    .AttrsReloadNoConsumeAmmo = MAX_kAttrsReloadNoConsumeAmmo,
    .AttrsShootNoReload = MAX_kAttrsShootNoReload,
    .AttrsFireIntervalScale = MAX_kAttrsFireIntervalScale,
    .AttrsFireIntervalScaleTwo = MAX_kAttrsFireIntervalScaleTwo,
    .AttrsFireIntervalScaleBuffECA = MAX_kAttrsFireIntervalScaleBuffECA,
    .ScaleAccumA = MAX_kScaleAccumA,
    .ScaleAccumB = MAX_kScaleAccumB,
    .ScaleAccumC = MAX_kScaleAccumC,
    .ScaleAccumD = MAX_kScaleAccumD,
    .ScaleAccumE = MAX_kScaleAccumE,
    .SafeRefHashSet = MAX_kSafeRefHashSet,
    .HashSetBuckets = MAX_kHashSetBuckets,
    .HashSetSlots = MAX_kHashSetSlots,
    .HashSetCount = MAX_kHashSetCount,
    .HashSetLastIndex = MAX_kHashSetLastIndex,
    .HashSetFreeList = MAX_kHashSetFreeList,
    .FppGameModeEnable = MAX_kFppGameModeEnable,
    .FppRecoil = MAX_kFppRecoil,
    .FppVibrateRotate = MAX_kFppVibrateRotate,
    .FppVibrateRotateSpeed = MAX_kFppVibrateRotateSpeed,
    .FppRecoilYCycleTime = MAX_kFppRecoilYCycleTime,
    .FppRecoilZCycleTime = MAX_kFppRecoilZCycleTime,
    .FppRecoilYFactor = MAX_kFppRecoilYFactor,
    .FppRecoilZFactor = MAX_kFppRecoilZFactor,
    .FppRecoilBackwardX = MAX_kFppRecoilBackwardX,
    .FppRecoilBackwardZ = MAX_kFppRecoilBackwardZ,
    .FppRecoilBackwardSpeed = MAX_kFppRecoilBackwardSpeed,
    .FppCameraMaxfireRotateAngle = MAX_kFppCameraMaxfireRotateAngle,
    .FppCameraFireRotateTime = MAX_kFppCameraFireRotateTime,
    .RuntimeWeapon = MAX_kRuntimeWeapon,
    .AvatarManager = 0x770,
    .AvatarMgrIsRecycled = 0xB8,
    .AvatarMgrAvatar = 0x138,
    .AvatarObjIsVisible = 0x109,
    .CapsuleHuman = 0xBD0,
    .CapsuleCollider = 0xBD8,
    .VehicleAimingCameraPos = 0x348,
    .PlayerMatchByteDict = 0x148,
    .MatchGameModeSetting = 0x98,
    .WeaponGunFeelProfile = 0x328,
    .HolderWeaponArray = 0x88,
    .HitInfoTypeInfo = 0xB9FDEA8,
    .AttrsMedkitFasterRate = MAX_kAttrsMedkitFasterRate,
    .PlayerSwapWeaponTime = MAX_kPlayerSwapWeaponTime,
    .WeaponOwner = MAX_kWeaponOwner,
    .WeaponPreSwitchTime = MAX_kWeaponPreSwitchTime,
    .WeaponPostSwitchTime = MAX_kWeaponPostSwitchTime,
    .WeaponSwitchTime = MAX_kWeaponSwitchTime,
    .WeaponCsvData = MAX_kWeaponCsvData,
    .WeaponGunFeelCtrl = MAX_kWeaponGunFeelCtrl,
    .WeaponCombineType = MAX_kWeaponCombineType,
    .RepCombineType = MAX_kRepCombineType,
    .UIMaleAvatarTypeInfo = MAX_kUIMaleAvatarTypeInfo,
    .UIModelManagerSingletonTypeInfo = MAX_kUIModelManagerSingletonTypeInfo,
    .UIMaleAvatarLocalAvatar = 0,
    .UIAvatarReady = 0,
    .UIAvatarPendingBuild = 0,
    .UIAvatarResetOnEnable = 0,
    .UIStatedInternalState = 0,
    .UIStatedCurrentState = 0,
    .UIStatedSlotClothes = 0,
    .UIAvatarStateAvatarId = 0,
    .UIAvatarStateSkinColor = 0,
    .UIAvatarStateClothes = 0,
    .WardrobeItemId = 0,
    .WardrobeItemType = 0,
    .UIModelMgrModelLists = 0,
    .UIModelAvatarCurrent = 0,
    .UIModelAvatarDataDirty = 0,
    .UIModelAvatarDataId = 0,
    .UIModelAvatarDataIsFemale = 0,
    .UIModelAvatarDataSkinColor = 0,
    .UIModelAvatarDataClothDict = 0,
    .AvatarMgrPAvatarData = 0,
    .PAvatarDataAvatarId = 0,
    .PAvatarDataSkinColor = 0,
    .PAvatarDataClothes = 0,
    .SingletonModuleAppContextTypeInfo = 0,
    .LocManagerTypeInfo = 0,
    .LocManagerGetInstanceMethod = 0,
    .LocManagerTranslationsOff = 0x50,
    .CSSharedItemDataManagerTypeInfo = 0,
    .WardrobeManagerDictOff = 0x20,
    .WardrobeManagerSetsDictOff = 0x68,
    .WardrobeAvatarIdOff = 0x28,
    .WardrobeSetIdOff = 0x2C,
    .CSItemDictOff = 0x20,
    .CSItemNameIdOff = 0x14,
    .CSItemRareOff = 0x20,
};

// Target-profile Global 1.135.1 (com.dts.freefireth) — verified from supplied IPA binary/metadata.
static constexpr GameOffsets kOffsetsFFGlobal = []() constexpr {
    GameOffsets g = kOffsetsFF;
    g.GameFacadeTypeInfo = 0xBA0F5A8; // COW.GameFacade_TypeInfo
    g.AimAssistTypeInfo  = 0xBA152C0; // COW.GamePlay.OJEPLDGCFEF_TypeInfo
    g.GameVarDefTypeInfo = 0xBA0F658; // COW.GameVarDef_TypeInfo
    g.HitInfoTypeInfo    = 0xBA12090; // COW.GamePlay.JNHPMNJDKEN_TypeInfo
    g.UIMaleAvatarTypeInfo = 0;            // auto-resolved around kGameFacadeTypeInfo at runtime
    g.UIModelManagerSingletonTypeInfo = 0;
    g.SingletonModuleAppContextTypeInfo = 0;
    g.LocManagerTypeInfo = 0;
    g.LocManagerGetInstanceMethod = 0;
    g.CSSharedItemDataManagerTypeInfo = 0;
    return g;
}();

struct __attribute__((packed)) MDSealedOffsetsSlot {
    uint8_t     magic[16];
    uint8_t     sealedFlag;
    uint8_t     slotCount;
    uint8_t     reserved[2];
    uint32_t    structBytes;
    uint8_t     nonce[16];
    uint8_t     authTag[32];
    GameOffsets ff;
    GameOffsets ffMax;
    GameOffsets ffGlobal;
};

__attribute__((used))
static volatile MDSealedOffsetsSlot g_mdSealedOffsets = {
    MD_BUILD_OFFSETS_MAGIC_BYTES,
    0x00u,
    0x03u,
    { 0u, 0u },
    (uint32_t)sizeof(GameOffsets),
    { 0u },
    { 0u },
    kOffsetsFF,
    kOffsetsFFMax,
    kOffsetsFFGlobal
};

static GameOffsets gRuntimeOffsets = {};
static const GameOffsets *gActiveOffsets = &gRuntimeOffsets;
static pthread_mutex_t gOffsetsMtx = PTHREAD_MUTEX_INITIALIZER;
static uint64_t gLastResolvedMatchGame = 0;
static uint64_t gLastResolvedLocalPlayer = 0;
static pid_t gLastResolvedMgPid = 0;
static pid_t gLastResolvedPlayerPid = 0;
static bool gIsMax = false;
static bool gIsGlobal = false;
static bool gOffsetsUnlocked = false;

__attribute__((constructor(117)))
static void MDGameOffsetsSealPrecheck(void) {
    APIClientRequireSealedCore();
    if (g_mdSealedOffsets.sealedFlag != MD_BUILD_OFFSETS_FLAG ||
        g_mdSealedOffsets.structBytes != (uint32_t)sizeof(GameOffsets) ||
        !MDShieldOpcodeClean((const void *)&MDShieldEnvironmentIntegrityOK) ||
        !MDShieldOpcodeClean((const void *)&APIClientValidConfirmed) ||
        !MDShieldOpcodeClean((const void *)&APIClientContentKey)) {
        MD_INLINE_TERMINATE();
    }
}

static bool GameIdIsMax(NSString *gameId) {
    (void)gameId;
    return false;
}

static bool GameIdIsGlobal(NSString *gameId) {
    return [gameId isKindOfClass:[NSString class]] &&
           [gameId isEqualToString:MD_OBF_STR("ffglobal")];
}

NSString *GameTargetSelectedId(void) {
    id raw = AppSettingsObjectForKey(MD_OBF_STR("SelectedGameId"));
    if ([raw isKindOfClass:[NSString class]] && [(NSString *)raw length] > 0) {
        if (GameIdIsGlobal((NSString *)raw)) return MD_OBF_STR("ffglobal");
        return GameIdIsMax((NSString *)raw) ? MD_OBF_STR("ffmax") : MD_OBF_STR("ff");
    }
    return MD_OBF_STR("ff");
}

void GameTargetSetSelectedId(NSString *gameId) {
    NSString *resolved = MD_OBF_STR("ff");
    if (GameIdIsGlobal(gameId)) {
        resolved = MD_OBF_STR("ffglobal");
    } else if (GameIdIsMax(gameId)) {
        resolved = MD_OBF_STR("ffmax");
    }
    AppSettingsSetObject(MD_OBF_STR("SelectedGameId"), resolved);
    GameOffsetsReload();
}

static uint32_t gLoadedSlotIdx = UINT32_MAX;

void GameOffsetsLockAndScrub(void) {
    pthread_mutex_lock(&gOffsetsMtx);
    volatile uint8_t *p = reinterpret_cast<volatile uint8_t *>(&gRuntimeOffsets);
    for (size_t i = 0; i < sizeof(gRuntimeOffsets); i++) p[i] = 0u;
    gOffsetsUnlocked = false;
    gLoadedSlotIdx = UINT32_MAX;
    gLastResolvedMatchGame = 0;
    gLastResolvedLocalPlayer = 0;
    gLastResolvedMgPid = 0;
    gLastResolvedPlayerPid = 0;
    pthread_mutex_unlock(&gOffsetsMtx);
}

void GameOffsetsReload(void) {
    pthread_mutex_lock(&gOffsetsMtx);
    NSString *selectedId = GameTargetSelectedId();
    gIsMax = GameIdIsMax(selectedId);
    gIsGlobal = GameIdIsGlobal(selectedId);
    uint32_t slotIdx = gIsGlobal ? 2u : (gIsMax ? 1u : 0u);
    if (gOffsetsUnlocked && gLoadedSlotIdx == slotIdx && MDShieldInlineCapCheck()) {
        gActiveOffsets = &gRuntimeOffsets;
        pthread_mutex_unlock(&gOffsetsMtx);
        return;
    }
    GameOffsets decrypted = {};
    if (MDShieldUnlockGameOffsets(&g_mdSealedOffsets,
                                  sizeof(g_mdSealedOffsets),
                                  slotIdx,
                                  &decrypted,
                                  sizeof(decrypted))) {
        gRuntimeOffsets = decrypted;
        gOffsetsUnlocked = true;
        gLoadedSlotIdx = slotIdx;
    } else {
        volatile uint8_t *p = reinterpret_cast<volatile uint8_t *>(&gRuntimeOffsets);
        for (size_t i = 0; i < sizeof(gRuntimeOffsets); i++) p[i] = 0u;
        gOffsetsUnlocked = false;
        gLoadedSlotIdx = UINT32_MAX;
    }
    volatile uint8_t *dp = reinterpret_cast<volatile uint8_t *>(&decrypted);
    for (size_t i = 0; i < sizeof(decrypted); i++) dp[i] = 0u;
    gActiveOffsets = &gRuntimeOffsets;
    gLastResolvedMatchGame = 0;
    gLastResolvedLocalPlayer = 0;
    gLastResolvedMgPid = 0;
    gLastResolvedPlayerPid = 0;
    pthread_mutex_unlock(&gOffsetsMtx);
}

const GameOffsets *GameOffsetsCurrent(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        GameOffsetsReload();
    });
    if (!gOffsetsUnlocked && MDShieldInlineCapCheck()) {
        GameOffsetsReload();
    }
    if (!gActiveOffsets) {
        gActiveOffsets = &gRuntimeOffsets;
    }
    return gActiveOffsets;
}

static inline bool il2cppPtrOk(uint64_t p) {
    return p > 0x100000000ULL && p < 0x0000800000000000ULL && (p & 0xFFFF000000000000ULL) == 0;
}

static bool Il2CppReadClassName(uint64_t klass, char *out, size_t maxLen) {
    if (!il2cppPtrOk(klass) || !out || maxLen == 0) return false;
    uint64_t namePtr = ds_read64(klass + 0x10);
    if (!il2cppPtrOk(namePtr)) return false;
    if (!ds_read_str(namePtr, out, maxLen)) return false;
    return out[0] >= 0x20 && out[0] < 0x7F;
}

typedef struct {
    uint64_t namePtr;
    uint64_t typePtr;
    uint64_t parentPtr;
    int32_t  offset;
    uint32_t token;
} DSFieldInfoRaw;

// Walks klass and up to `maxDepth` parents, invoking callback(name, offset) for every
// verified instance/static field. Validates FieldInfo[0].parent == curKlass before reading.
template <typename Fn>
static void Il2CppWalkClassFields(uint64_t rootKlass, int maxDepth, Fn &&cb) {
    uint64_t cur = rootKlass;
    for (int depth = 0; depth < maxDepth && il2cppPtrOk(cur); depth++) {
        uint64_t fieldsPtr = ds_read64(cur + 0x80);
        uint16_t fcount = ds_read16(cur + 0x120);
        if (il2cppPtrOk(fieldsPtr) && fcount > 0 && fcount <= 4096) {
            DSFieldInfoRaw first{};
            if (ds_read(fieldsPtr, &first, sizeof(first)) && first.parentPtr == cur) {
                DSFieldInfoRaw batch[64];
                for (uint16_t idx = 0; idx < fcount; idx += 64) {
                    uint16_t n = (uint16_t)((fcount - idx > 64) ? 64 : (fcount - idx));
                    if (!ds_read(fieldsPtr + (uint64_t)idx * sizeof(DSFieldInfoRaw),
                                 batch, (size_t)n * sizeof(DSFieldInfoRaw))) {
                        break;
                    }
                    for (uint16_t k = 0; k < n; k++) {
                        if (batch[k].parentPtr != cur || batch[k].offset < 0 || !il2cppPtrOk(batch[k].namePtr)) {
                            continue;
                        }
                        char fname[96]{};
                        if (ds_read_str(batch[k].namePtr, fname, sizeof(fname)) && fname[0] != '\0') {
                            if (!cb(fname, (uint64_t)(uint32_t)batch[k].offset)) return;
                        }
                    }
                }
            }
        }
        uint64_t parent = ds_read64(cur + 0x58);
        if (parent == cur) break;
        cur = parent;
    }
}

static uint64_t Il2CppFindPointerFieldByTargetClass(uint64_t obj, const char *targetClassName,
                                                    uint64_t hintOff, uint64_t scanStart, uint64_t scanEnd) {
    if (!il2cppPtrOk(obj) || !targetClassName) return 0;
    auto matchesClass = [&](uint64_t fieldOff) -> bool {
        uint64_t ptr = ds_read64(obj + fieldOff);
        if (!il2cppPtrOk(ptr)) return false;
        uint64_t klass = ds_read64(ptr);
        char cname[64]{};
        return Il2CppReadClassName(klass, cname, sizeof(cname)) && strcmp(cname, targetClassName) == 0;
    };
    if (hintOff != 0 && matchesClass(hintOff)) return hintOff;
    for (uint64_t off = scanStart; off <= scanEnd; off += 8) {
        if (off == hintOff) continue;
        if (matchesClass(off)) return off;
    }
    return 0;
}

void GameOffsetsResolveRuntime(uint64_t matchGame, uint64_t match, uint64_t localPlayer) {
    if (!ds_attached()) return;
    if (!il2cppPtrOk(matchGame) && !il2cppPtrOk(localPlayer)) return;

    const pid_t curPid = ds_pid();
    pthread_mutex_lock(&gOffsetsMtx);
    const bool needMatchGame = il2cppPtrOk(matchGame) &&
        matchGame != gLastResolvedMatchGame &&
        (curPid <= 0 || curPid != gLastResolvedMgPid);
    const bool needPlayer    = il2cppPtrOk(localPlayer) &&
        localPlayer != gLastResolvedLocalPlayer &&
        (curPid <= 0 || curPid != gLastResolvedPlayerPid);
    if (!needMatchGame && !needPlayer) {
        pthread_mutex_unlock(&gOffsetsMtx);
        return;
    }
    GameOffsets updated = gRuntimeOffsets;
    pthread_mutex_unlock(&gOffsetsMtx);

    int resolvedCount = 0;

    if (needMatchGame) {
        uint64_t mgKlass = ds_read64(matchGame);
        if (il2cppPtrOk(mgKlass)) {
            Il2CppWalkClassFields(mgKlass, 6, [&](const char *name, uint64_t off) -> bool {
                if (strcmp(name, "m_Match") == 0) { updated.Match = off; resolvedCount++; }
                else if (strcmp(name, "m_GameModeSetting") == 0) { updated.MatchGameModeSetting = off; resolvedCount++; }
                else if (strcmp(name, "m_CameraControllerManager") == 0) { updated.CameraControllerManager = off; resolvedCount++; }
                else if (strcmp(name, "m_SceneLoaded") == 0) { updated.MatchGameSceneLoaded = off; resolvedCount++; }
                return true;
            });
        }
    }

    if (needPlayer) {
        uint64_t playerKlass = ds_read64(localPlayer);
        if (il2cppPtrOk(playerKlass)) {
            uint64_t lastHitEffectOff = 0;
            uint64_t lastBulletTrackOff = 0;
            uint64_t lastFireBtnOff = 0;
            Il2CppWalkClassFields(playerKlass, 6, [&](const char *name, uint64_t off) -> bool {
                if (strcmp(name, "m_Recycle") == 0) { updated.EntityRecycled = off; resolvedCount++; }
                else if (strcmp(name, "NeedUpdate") == 0) { updated.EntityNeedUpdate = off; resolvedCount++; }
                else if (strcmp(name, "MainCameraTransform") == 0) { updated.MainCameraTransform = off; resolvedCount++; }
                else if (strcmp(name, "OriginalNickName") == 0) { updated.NicknameDisplay = off; resolvedCount++; }
                else if (strcmp(name, "IsClientBot") == 0) { updated.IsClientBot = off; resolvedCount++; }
                else if (strcmp(name, "ActiveUISightingWeapon") == 0) { updated.ActiveWeapon = off; resolvedCount++; }
                else if (strcmp(name, "m_AimAssist") == 0) { updated.AimAssistPtr = off; resolvedCount++; }
                else if (strcmp(name, "m_AimAssistForIceWall") == 0) { updated.AimAssistIceWallPtr = off; resolvedCount++; }
                else if (strcmp(name, "CallSetAimRotationCount") == 0) { updated.CallSetAimRotationCount = off; resolvedCount++; }
                else if (strcmp(name, "LastSmartFireTime") == 0) { updated.LastSmartFireTime = off; resolvedCount++; }
                else if (strcmp(name, "LastPlayBulletTrackEffectTime") == 0) {
                    updated.LastPlayBulletTrackEffectTime = off;
                    lastBulletTrackOff = off;
                    resolvedCount++;
                }
                else if (strcmp(name, "IsKnockedDownBleed") == 0) { updated.Knocked = off; resolvedCount++; }
                else if (strcmp(name, "LastFireBtnDownTime") == 0) {
                    updated.LastFireBtnDownTime = off;
                    lastFireBtnOff = off;
                    resolvedCount++;
                }
                else if (strcmp(name, "m_CurrentAimRotation") == 0) { updated.CurrentAimRotation = off; resolvedCount++; }
                else if (strcmp(name, "LastHitEffectTime") == 0) { lastHitEffectOff = off; resolvedCount++; }
                return true;
            });

            // Anchor-relative derivation for obfuscated Player fields when region shifts (+/-8 between iOS/ADR/hotfix)
            if (lastBulletTrackOff >= 0x40) {
                updated.HitObjectInfo = lastBulletTrackOff - 0x34ULL;
                updated.HitObjectInfoAlt = lastBulletTrackOff - 0x2CULL;
                updated.LastAimingTargetFromWeapon = lastBulletTrackOff - 0x1CULL;
            }
            if (lastFireBtnOff >= 0x80) {
                updated.RuntimeWeapon = lastFireBtnOff - 0x7CULL;
            }
            if (lastHitEffectOff >= 0x20) {
                updated.IsFiring = lastHitEffectOff - 0x14ULL;
            }

            // Verify/resolve key sub-object pointers by runtime Il2CppClass name
            uint64_t avMgrOff = Il2CppFindPointerFieldByTargetClass(localPlayer, "AvatarManager", updated.AvatarManager, 0x760, 0x880);
            if (avMgrOff) {
                updated.AvatarManager = avMgrOff;
                uint64_t mgr = ds_read64(localPlayer + avMgrOff);
                uint64_t mgrKlass = ds_read64(mgr);
                if (il2cppPtrOk(mgrKlass)) {
                    uint64_t clothOff = 0;
                    Il2CppWalkClassFields(mgrKlass, 3, [&](const char *name, uint64_t off) -> bool {
                        if (strcmp(name, "IsRecycled") == 0) { updated.AvatarMgrIsRecycled = off; resolvedCount++; }
                        else if (strcmp(name, "m_ClothEffectComponent") == 0) { clothOff = off; resolvedCount++; }
                        return true;
                    });
                    if (clothOff >= 8) updated.AvatarMgrAvatar = clothOff - 8ULL;
                    uint64_t avObj = ds_read64(mgr + updated.AvatarMgrAvatar);
                    uint64_t avKlass = ds_read64(avObj);
                    if (il2cppPtrOk(avKlass)) {
                        Il2CppWalkClassFields(avKlass, 4, [&](const char *name, uint64_t off) -> bool {
                            if (strcmp(name, "IsVisible") == 0) { updated.AvatarObjIsVisible = off; resolvedCount++; return false; }
                            return true;
                        });
                    }
                }
            }

            uint64_t capHumanOff = Il2CppFindPointerFieldByTargetClass(localPlayer, "CapsuleHuman", updated.CapsuleHuman, 0xB80, 0xC40);
            if (capHumanOff) updated.CapsuleHuman = capHumanOff;

            uint64_t capColOff = Il2CppFindPointerFieldByTargetClass(localPlayer, "CapsuleCollider", updated.CapsuleCollider, 0xB80, 0xC40);
            if (capColOff) updated.CapsuleCollider = capColOff;

            uint64_t followCamOff = Il2CppFindPointerFieldByTargetClass(localPlayer, "FollowCamera", updated.FollowCameraObj, 0x6D0, 0x760);
            if (followCamOff) updated.FollowCameraObj = followCamOff;

            uint64_t attrsOff = Il2CppFindPointerFieldByTargetClass(localPlayer, "PlayerAttributes", updated.PlayerAttributes, 0x760, 0x860);
            if (attrsOff) {
                updated.PlayerAttributes = attrsOff;
                uint64_t attrsObj = ds_read64(localPlayer + attrsOff);
                uint64_t attrsKlass = ds_read64(attrsObj);
                if (il2cppPtrOk(attrsKlass)) {
                    Il2CppWalkClassFields(attrsKlass, 3, [&](const char *name, uint64_t off) -> bool {
                        if (strcmp(name, "BuffWeaponScatterScale") == 0) { updated.AttrsBuffWeaponScatterScale = off; resolvedCount++; }
                        else if (strcmp(name, "BuffEcaWeaponScatterScale") == 0) { updated.AttrsBuffEcaWeaponScatterScale = off; resolvedCount++; }
                        else if (strcmp(name, "BuffEcaScatterNumScale") == 0) { updated.AttrsBuffEcaScatterNumScale = off; resolvedCount++; }
                        else if (strcmp(name, "BuffEcaScatterMaxScale") == 0) { updated.AttrsBuffEcaScatterMaxScale = off; resolvedCount++; }
                        else if (strcmp(name, "BuffEcaIgnoreWeaponScatter") == 0) { updated.AttrsBuffEcaIgnoreWeaponScatter = off; resolvedCount++; }
                        else if (strcmp(name, "ReloadNoConsumeAmmoclip") == 0) { updated.AttrsReloadNoConsumeAmmo = off; resolvedCount++; }
                        else if (strcmp(name, "ShootNoReload") == 0) { updated.AttrsShootNoReload = off; resolvedCount++; }
                        else if (strcmp(name, "RunSpeedUpScale") == 0) { updated.RunSpeedUpScale = off; resolvedCount++; }
                        else if (strcmp(name, "FSModeUseMedikitFasterRate") == 0) { updated.AttrsMedkitFasterRate = off; resolvedCount++; }
                        return true;
                    });
                }
            }

            uint64_t ucOff = Il2CppFindPointerFieldByTargetClass(localPlayer, "UserControlHandler", updated.UserControlHandler, 0x4C0, 0x5A0);
            if (ucOff) {
                updated.UserControlHandler = ucOff;
                uint64_t uc = ds_read64(localPlayer + ucOff);
                uint64_t ucKlass = ds_read64(uc);
                if (il2cppPtrOk(ucKlass)) {
                    Il2CppWalkClassFields(ucKlass, 3, [&](const char *name, uint64_t off) -> bool {
                        if (strcmp(name, "m_aimInputSampleX") == 0) { updated.AimSampleX = off; resolvedCount++; }
                        else if (strcmp(name, "m_aimInputSampleY") == 0) { updated.AimSampleY = off; resolvedCount++; }
                        else if (strcmp(name, "m_aimInputSampleHead") == 0) { updated.AimSampleHead = off; resolvedCount++; }
                        else if (strcmp(name, "m_aimInputSampleFilled") == 0) { updated.AimSampleFilled = off; resolvedCount++; }
                        else if (strcmp(name, "m_aimInputSampleTickCounter") == 0) { updated.AimSampleTickCounter = off; resolvedCount++; }
                        return true;
                    });
                }
            }
        }
    }

    (void)match;
    pthread_mutex_lock(&gOffsetsMtx);
    gRuntimeOffsets = updated;
    if (needMatchGame) {
        gLastResolvedMatchGame = matchGame;
        if (resolvedCount > 0 && curPid > 0) gLastResolvedMgPid = curPid;
    }
    if (needPlayer) {
        gLastResolvedLocalPlayer = localPlayer;
        if (resolvedCount > 0 && curPid > 0) gLastResolvedPlayerPid = curPid;
    }
    pthread_mutex_unlock(&gOffsetsMtx);

    if (resolvedCount > 0) {
        NSLog(@"[GameOffsets] Runtime iOS IL2CPP resolve ok (%d fields): AvatarMgr=0x%llx Hit=0x%llx/0x%llx Knock=0x%llx AimRot=0x%llx Cap=0x%llx",
              resolvedCount,
              (unsigned long long)updated.AvatarManager,
              (unsigned long long)updated.HitObjectInfo,
              (unsigned long long)updated.HitObjectInfoAlt,
              (unsigned long long)updated.Knocked,
              (unsigned long long)updated.CurrentAimRotation,
              (unsigned long long)updated.CapsuleHuman);
    }
}

uint64_t Il2CppFindHandlerInfoOffset(uint64_t handlerObj) {
    if (!il2cppPtrOk(handlerObj)) return 0;
    uint64_t klass = ds_read64(handlerObj);
    if (!il2cppPtrOk(klass)) return 0;

    const pid_t pid = ds_pid();
    const double nowS = CACurrentMediaTime();

    static struct {
        pid_t pid;
        uint64_t klass;
        uint64_t off;
        double negUntil;
    } s_cache[64];
    static int s_cacheN = 0;
    static pthread_mutex_t s_cacheMtx = PTHREAD_MUTEX_INITIALIZER;

    pthread_mutex_lock(&s_cacheMtx);
    for (int i = 0; i < s_cacheN; i++) {
        if (s_cache[i].pid == pid && s_cache[i].klass == klass) {
            const uint64_t cached = s_cache[i].off;
            if (cached != 0) {
                pthread_mutex_unlock(&s_cacheMtx);
                return cached;
            }
            if (nowS < s_cache[i].negUntil) {
                pthread_mutex_unlock(&s_cacheMtx);
                return 0;
            }
            break;
        }
    }
    pthread_mutex_unlock(&s_cacheMtx);

    uint64_t foundOff = 0;
    Il2CppWalkClassFields(klass, 4, [&](const char *, uint64_t off) -> bool {
        if (off < 0x18 || off > 0x400 || (off & 7) != 0) return true;
        uint64_t ptr = ds_read64(handlerObj + off);
        if (!il2cppPtrOk(ptr)) return true;
        uint64_t pk = ds_read64(ptr);
        char cname[32]{};
        if (Il2CppReadClassName(pk, cname, sizeof(cname)) && strcmp(cname, "JNHPMNJDKEN") == 0) {
            foundOff = off;
            return false;
        }
        return true;
    });

    if (foundOff == 0) {
        foundOff = Il2CppFindPointerFieldByTargetClass(handlerObj, "JNHPMNJDKEN", 0x28, 0x18, 0x2C0);
    }

    pthread_mutex_lock(&s_cacheMtx);
    int slot = -1;
    int oldestNegSlot = -1;
    double oldestNegTime = 1e30;
    for (int i = 0; i < s_cacheN; i++) {
        if (s_cache[i].pid != pid) {
            if (slot < 0) slot = i;
            continue;
        }
        if (s_cache[i].klass == klass) {
            slot = i;
            break;
        }
        if (s_cache[i].off == 0 && s_cache[i].negUntil < oldestNegTime) {
            oldestNegTime = s_cache[i].negUntil;
            oldestNegSlot = i;
        }
    }
    if (slot < 0) {
        if (s_cacheN < 64) slot = s_cacheN++;
        else if (oldestNegSlot >= 0) slot = oldestNegSlot;
    }
    if (slot >= 0) {
        s_cache[slot].pid = pid;
        s_cache[slot].klass = klass;
        s_cache[slot].off = foundOff;
        s_cache[slot].negUntil = (foundOff == 0) ? (nowS + 0.40) : 0.0;
    }
    pthread_mutex_unlock(&s_cacheMtx);
    return foundOff;
}

extern "C" bool GameOffsetsCheckObjectClass(uint64_t obj, const char *expectedClassName) {
    if (!il2cppPtrOk(obj) || !expectedClassName) return false;
    uint64_t klass = ds_read64(obj);
    if (!il2cppPtrOk(klass)) return false;

    static struct { uint64_t klass; char name[48]; } s_clsCache[64];
    static int s_clsN = 0;
    static pthread_mutex_t s_clsMtx = PTHREAD_MUTEX_INITIALIZER;

    pthread_mutex_lock(&s_clsMtx);
    for (int i = 0; i < s_clsN; i++) {
        if (s_clsCache[i].klass == klass) {
            bool eq = (strcmp(s_clsCache[i].name, expectedClassName) == 0);
            pthread_mutex_unlock(&s_clsMtx);
            return eq;
        }
    }
    pthread_mutex_unlock(&s_clsMtx);

    char cname[48]{};
    if (!Il2CppReadClassName(klass, cname, sizeof(cname))) return false;
    pthread_mutex_lock(&s_clsMtx);
    bool exists = false;
    for (int i = 0; i < s_clsN; i++) {
        if (s_clsCache[i].klass == klass) { exists = true; break; }
    }
    if (!exists && s_clsN < 64) {
        s_clsCache[s_clsN].klass = klass;
        strncpy(s_clsCache[s_clsN].name, cname, sizeof(s_clsCache[s_clsN].name) - 1);
        s_clsCache[s_clsN].name[sizeof(s_clsCache[s_clsN].name) - 1] = '\0';
        s_clsN++;
    }
    pthread_mutex_unlock(&s_clsMtx);
    return strcmp(cname, expectedClassName) == 0;
}

extern "C" uint64_t GameOffsetsFindFieldOffset(uint64_t obj, const char *fieldName) {
    if (!il2cppPtrOk(obj) || !fieldName) return 0;
    uint64_t klass = ds_read64(obj);
    if (!il2cppPtrOk(klass)) return 0;
    uint64_t found = 0;
    Il2CppWalkClassFields(klass, 4, [&](const char *name, uint64_t off) -> bool {
        if (strcmp(name, fieldName) == 0) { found = off; return false; }
        return true;
    });
    return found;
}

bool GameTargetIsMax(void) {
    (void)GameOffsetsCurrent();
    return gIsMax;
}

bool GameTargetIsGlobal(void) {
    (void)GameOffsetsCurrent();
    return gIsGlobal;
}

NSString *GameTargetDisplayName(void) {
    if (GameTargetIsGlobal()) return MD_OBF_STR("Free Fire Global");
    if (GameTargetIsMax()) return MD_OBF_STR("Free Fire Max");
    return MD_OBF_STR("Free Fire Vn");
}

const char *GameTargetProcessName(void) {
    static char s_ff[16];
    static char s_ffMax[16];
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        MD_OBF_CSTR("FreeFire", s_ff);
        MD_OBF_CSTR("FreeFireMAX", s_ffMax);
    });
    return GameTargetIsMax() ? s_ffMax : s_ff;
}

// Jailed IPA path: kernel-rw provider instead of task_for_pid.
// DSMemory handles attach + module base + reads, all through kexploit.
#import "../DSMemory.h"
#import "pid.h"

int GameTargetProcessPid(void) {
    if (ds_attached()) {
        pid_t p = ds_pid();
        if (p > 0) return p;
    }
    const char *pName = GameTargetProcessName();
    pid_t sysctlPid = GetGameProcesspidExact(pName);
    if (sysctlPid > 0) {
        static pid_t s_lastLogPid = -1;
        if (sysctlPid != s_lastLogPid) {
            s_lastLogPid = sysctlPid;
            NSLog(@"[GameOffsets] Game '%s' detected via sysctl: PID=%d", pName, sysctlPid);
        }
    }
    return sysctlPid;
}

bool GameTargetIsRunning(void) {
    if (ds_attached()) return true;
    return (GameTargetProcessPid() > 0);
}

uintptr_t GameTargetModuleBase(void) {
    // A base of zero counts as not attached. ds_attached() is a bare K(g_ff_task)
    // and g_ff_task survives a failed ds_attach() -- see the note at the top of
    // ds_attach -- so the old test skipped the whole attach block and handed back
    // a zero base for the rest of the process without ever asking again. This is
    // the function the ESP tick calls, so it was the one that never retried.
    if (!ds_attached() || ds_base() == 0) {
        // Throttled, not removed. The game not running is the normal state of
        // this app for most of its life, the ESP tick retries every 30 frames,
        // and an unthrottled NSLog here put two lines a second into the device
        // log for as long as the game stayed closed.
        static uint64_t s_lastTryLogUS = 0;
        uint64_t tUS = (uint64_t)(CACurrentMediaTime() * 1000000.0);
        if (tUS - s_lastTryLogUS >= 1000000) {
            s_lastTryLogUS = tUS;
            NSLog(@"[GameOffsets] GameTargetModuleBase: Attaching to '%s' via ds_attach()...", GameTargetProcessName());
        }
        int ret = ds_attach();
        if (ret != 0) {
            static int s_failCount = 0;
            if (++s_failCount % 30 == 1) {
                NSLog(@"[GameOffsets] ds_attach() failed: code %d", ret);
            }
            return 0;
        }
        NSLog(@"[GameOffsets] ds_attach() SUCCESS: PID=%d, base=0x%llx", ds_pid(), ds_base());
    }
    return (uintptr_t)ds_base();
}
