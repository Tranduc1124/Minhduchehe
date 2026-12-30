#import <Foundation/Foundation.h>
#import <QuartzCore/QuartzCore.h>   // CACurrentMediaTime, the retry log throttle
#import "GameOffsets.h"
#import "ESPPrefs.h"
#import "offsetmax.h"
#import "pid.h"
#import "MDShield.h"

#include <string.h>

// Obfuscated target identifiers (zero plaintext __cstring)
static const GameOffsets kOffsetsFF = {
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
    .LeftShoulderNode = 0x740, // 1.135.1: Player.EECJAPHIMMI
    .RightShoulderNode = 0x748, // 1.135.1: Player.AAPGFKBKNCI
    .NeckNode = 0x730,    // 1.135.1: Player.KNJOKBDGPMN — Hip->Shoulder slot
    .ChestNode = 0x738,   // 1.135.1: Player.KADGPAFBOAC — Hip->Shoulder slot
    .SpineNode = 0x750,   // 1.135.1: Player.DPLNKFDAHPP — after shoulders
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
};

// Free Fire MAX — values from offsetmax.h (clone of FF until user patches)
static const GameOffsets kOffsetsFFMax = {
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
};

static const GameOffsets *gActiveOffsets = &kOffsetsFF;
static bool gIsMax = false;

static bool GameIdIsMax(NSString *gameId) {
    (void)gameId;
    return false;
}

NSString *GameTargetSelectedId(void) {
    id raw = AppSettingsObjectForKey(MD_OBF_STR("SelectedGameId"));
    if ([raw isKindOfClass:[NSString class]] && [(NSString *)raw length] > 0) {
        return GameIdIsMax((NSString *)raw) ? MD_OBF_STR("ffmax") : MD_OBF_STR("ff");
    }
    return MD_OBF_STR("ff");
}

void GameTargetSetSelectedId(NSString *gameId) {
    NSString *resolved = GameIdIsMax(gameId) ? MD_OBF_STR("ffmax") : MD_OBF_STR("ff");
    AppSettingsSetObject(MD_OBF_STR("SelectedGameId"), resolved);
    GameOffsetsReload();
}

void GameOffsetsReload(void) {
    gIsMax = GameIdIsMax(GameTargetSelectedId());
    gActiveOffsets = gIsMax ? &kOffsetsFFMax : &kOffsetsFF;
}

const GameOffsets *GameOffsetsCurrent(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        GameOffsetsReload();
    });
    if (!gActiveOffsets) {
        gActiveOffsets = &kOffsetsFF;
    }
    return gActiveOffsets;
}

bool GameTargetIsMax(void) {
    (void)GameOffsetsCurrent();
    return gIsMax;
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
