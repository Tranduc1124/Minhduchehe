#import "target.h"

#import <dlfcn.h>
#import <objc/message.h>

typedef struct {
    const char *name;
    size_t size;
    const char *sha256;
} KRWTemplate;

static const KRWTemplate kReadGeneric = {
    "read_template", 65536,
    "40105d616b233d7cc629b5ab58f213d419ae00c2840d3d5771ce337b08cb1e24",
};
static const KRWTemplate kReadH12 = {
    "read_h12_template", 65536,
    "d877368e572f5f2fb95f4a4597ad199b2cae84e4f7d574418e3272fc045bd20b",
};
static const KRWTemplate kReadH13 = {
    "read_h13_template", 65536,
    "729e2cea6e95b2676c1d5c30de811eebe6846a95b49421a5ca2e503ca7009802",
};
static const KRWTemplate kReadS6 = {
    "read_s6_template", 65536,
    "51f58675461f9581c129241d1a24dd031802d291e31c96b8470df7eb5407ba9a",
};
static const KRWTemplate kReadS9 = {
    "read_s9_template", 65536,
    "87ded250e2962d0ca0831c8c9eb0a189481e6522b9f509feba7fcc4625a0ad91",
};
static const KRWTemplate kWriteMaximum = {
    "write_max_template", 81920,
    "e42142a4703dc6f575eda8ce3b3044a77a4b35b51b22a731455c3585d188e280",
};
static const KRWTemplate kWriteExact = {
    "write_exact6_template", 81920,
    "8c176a4379c7c7ad30558ba5452c3f1f573f7b3bb430ddff48ae14a08cc8b636",
};
static const KRWTemplate kZeroGeneric = {
    "zero_template", 65536,
    "2b75edc7f48c90260ede274c2934d835d4e3f9b918fd11e82a9aca9c5af44d63",
};
static const KRWTemplate kZeroH12 = {
    "zero_h12_template", 65536,
    "f2bd0dbb4838a10763c8ba381cbedc551528b7c7dc40f285e0e1fd6e2fad16dc",
};
static const KRWTemplate kZeroRedirect = {
    "zero_h18_template", 81920,
    "c12e9328a4a7a0c16a402ad9a9706ba77c3a480853ebaab8f4db116c8747b83d",
};
static const KRWTemplate kZeroS6 = {
    "zero_s6_template", 65536,
    "033b23a9b4f4d9cca3fd2621b0ffca87e0aa706f16e91f66a9d2d991206ff931",
};
static const KRWTemplate kZeroS9 = {
    "zero_s9_template", 65536,
    "9c04e4cff00cd8635cbf1cb25544193eb613a52d53461d7d3206fe166ff65cfe",
};

static BOOL KRWTargetFail(NSString * _Nullable * _Nullable errorMessage,
                          NSString *message) {
    if (errorMessage) *errorMessage = message;
    return NO;
}

static void KRWUseTemplates(KRWTarget *target,
                            const KRWTemplate *read,
                            const KRWTemplate *zero) {
    target->readTemplate = read->name;
    target->readTemplateSize = read->size;
    target->readTemplateSHA256 = read->sha256;
    target->writeTemplate = kWriteMaximum.name;
    target->writeTemplateSize = kWriteMaximum.size;
    target->writeTemplateSHA256 = kWriteMaximum.sha256;
    target->exactWriteTemplate = kWriteExact.name;
    target->exactWriteTemplateSize = kWriteExact.size;
    target->exactWriteTemplateSHA256 = kWriteExact.sha256;
    target->zeroTemplate = zero->name;
    target->zeroTemplateSize = zero->size;
    target->zeroTemplateSHA256 = zero->sha256;
}

static BOOL KRWSubtypeMatchesInterface(uint32_t subtype,
                                       uint32_t generation) {
    if (generation == KRWANEGenerationH11) {
        return subtype >= 3 && subtype <= 6;
    }
    if (generation == KRWANEGenerationH16) {
        return subtype == 7 || subtype == 9 || subtype == 10 ||
            subtype == 11;
    }
    return NO;
}

BOOL KRWReadANECPUSubtype(
    uint32_t *subtype,
    NSString * _Nullable * _Nullable errorMessage) {
    if (subtype) *subtype = 0;
    if (!subtype) {
        return KRWTargetFail(errorMessage, @"missing ANE subtype output");
    }
    void *framework = dlopen(
        "/System/Library/PrivateFrameworks/AppleNeuralEngine.framework/AppleNeuralEngine",
        RTLD_NOW | RTLD_LOCAL);
    Class deviceInfo = NSClassFromString(@"_ANEDeviceInfo");
    SEL selector = NSSelectorFromString(@"aneSubType");
    if (!framework || !deviceInfo ||
        ![(id)deviceInfo respondsToSelector:selector]) {
        return KRWTargetFail(errorMessage,
            @"the ANE device information service is unavailable");
    }
    id value = ((id (*)(id, SEL))objc_msgSend)((id)deviceInfo, selector);
    if ([value isKindOfClass:NSNumber.class] &&
        [value unsignedLongLongValue] <= UINT32_MAX) {
        *subtype = [value unsignedIntValue];
        return YES;
    }
    NSString *architecture = [[value description] lowercaseString];
    if ([architecture isEqualToString:@"h12"]) *subtype = 3;
    else if ([architecture isEqualToString:@"h13"]) *subtype = 4;
    else if ([architecture isEqualToString:@"h14"]) *subtype = 5;
    else if ([architecture isEqualToString:@"h15"]) *subtype = 6;
    else if ([architecture isEqualToString:@"h16"]) *subtype = 7;
    else if ([architecture isEqualToString:@"h17"]) *subtype = 9;
    else if ([architecture isEqualToString:@"h18"]) *subtype = 10;
    else if ([architecture isEqualToString:@"h18g"] ||
             [architecture isEqualToString:@"h19"]) *subtype = 11;
    if (*subtype) return YES;
    return KRWTargetFail(errorMessage, [NSString stringWithFormat:
        @"the ANE device architecture is unsupported: %@",
        architecture ?: @"missing"]);
}

BOOL KRWTargetConfigure(const KRWKernelLayout *layout,
                        uint32_t hwxCPUSubtype,
                        KRWTarget *target,
                        NSString * _Nullable * _Nullable errorMessage) {
    if (target) memset(target, 0, sizeof(*target));
    if (!layout || !target) {
        return KRWTargetFail(errorMessage,
            @"missing kernel layout or target output");
    }

    char validation[160] = {0};
    if (krw_kernel_layout_validate(layout, validation,
                                   sizeof(validation)) != 0) {
        return KRWTargetFail(errorMessage,
            [NSString stringWithFormat:@"invalid derived kernel layout: %s",
                validation]);
    }
    if (!KRWSubtypeMatchesInterface(hwxCPUSubtype,
                                    layout->aneGeneration)) {
        return KRWTargetFail(errorMessage,
            [NSString stringWithFormat:
                @"ANE subtype %u does not match interface generation %u",
                hwxCPUSubtype, layout->aneGeneration]);
    }

    const BOOL legacyGeometry =
        layout->readPostObjectLinkOffset == 0 &&
        layout->readSinkLowPlane == 235 &&
        layout->writeLowPlane == 91;
    const BOOL redirectGeometry =
        layout->readPostObjectLinkOffset != 0 &&
        layout->readSinkLowPlane == 237 &&
        layout->writeLowPlane == 93;
    if (!legacyGeometry && !redirectGeometry) {
        return KRWTargetFail(errorMessage,
            @"the derived ANE carrier geometry has no supported model plan");
    }

    KRWTarget configured = {0};
    configured.hwxCPUSubtype = hwxCPUSubtype;
    configured.readPostObjectLinkOffset =
        layout->readPostObjectLinkOffset;
    configured.readSinkLowPlane = layout->readSinkLowPlane;
    configured.readSinkHighPlane = layout->readSinkHighPlane;
    configured.writeLowPlane = layout->writeLowPlane;
    configured.writeHighPlane = layout->writeHighPlane;
    const uint64_t addressPrefix = layout->staticKernelBase >> 40;
    configured.socketCompatible =
        (addressPrefix == 0xffffff || addressPrefix == 0xfffffe) &&
        layout->socketPIDHashDescriptor &&
        layout->socketApertureCountPointer &&
        layout->socketApertureTablePointer && layout->socketDebug;

    // The live ANE service supplies the subtype. The exact kernelcache
    // supplies the plane geometry. Together they select one sealed carrier
    // set; an absent switch result stops before any model reaches ANE.
    const KRWTemplate *read = &kReadGeneric;
    const KRWTemplate *zero = &kZeroGeneric;
    switch (hwxCPUSubtype) {
        case 3:
            if (!legacyGeometry) break;
            configured.readCarrierKind = KRWReadCarrierNative;
            configured.transientZeroWrite = YES;
            configured.zeroMapCount = 1;
            configured.cloneArchitecture = "h12";
            read = &kReadH12;
            zero = &kZeroH12;
            break;
        case 4:
            // Later H13 drivers use the legacy stack planes. The generic
            // read graph supports both geometries; the native H13 graph has
            // only the redirect-plane maps.
            configured.transientZeroWrite = YES;
            configured.zeroMapCount = 2;
            zero = &kZeroRedirect;
            if (redirectGeometry) {
                configured.readCarrierKind = KRWReadCarrierNative;
                configured.cloneArchitecture = "h13";
                read = &kReadH13;
            }
            break;
        case 5:
            configured.transientZeroWrite = redirectGeometry;
            configured.zeroMapCount = 2;
            zero = &kZeroRedirect;
            break;
        case 6:
            configured.transientZeroWrite = YES;
            configured.zeroMapCount = 1;
            if (redirectGeometry) {
                read = &kReadS6;
                zero = &kZeroS6;
            }
            break;
        case 7:
            configured.transientZeroWrite = redirectGeometry;
            configured.acceptsCompletedLoad = redirectGeometry;
            configured.zeroMapCount = redirectGeometry ? 2 : 1;
            zero = redirectGeometry ? &kZeroRedirect : &kZeroGeneric;
            break;
        case 9:
            // S9 has native one-map and two-map model sets. Geometry chooses
            // the zero graph, while both read graphs use the same S9 model.
            configured.transientZeroWrite = redirectGeometry;
            configured.zeroMapCount = redirectGeometry ? 2 : 1;
            read = &kReadS9;
            zero = redirectGeometry ? &kZeroRedirect : &kZeroS9;
            break;
        case 10:
        case 11:
            configured.transientZeroWrite = redirectGeometry;
            configured.zeroMapCount = redirectGeometry ? 2 : 1;
            zero = redirectGeometry ? &kZeroRedirect : &kZeroGeneric;
            break;
        default:
            break;
    }
    if (configured.zeroMapCount == 0) {
        return KRWTargetFail(errorMessage,
            [NSString stringWithFormat:
                @"ANE subtype %u has no confirmed plan for %@ geometry",
                hwxCPUSubtype,
                redirectGeometry ? @"redirect" : @"legacy"]);
    }
    // Legacy subtype 5 keeps the two-map zero carrier but saves the exact
    // caller procedure at plane 165. Other two-map callers use plane 163.
    configured.exactCallerProcedureLowPlane =
        configured.zeroMapCount == 2 &&
        !(hwxCPUSubtype == 5 && legacyGeometry) ? 163 : 165;
    KRWUseTemplates(&configured, read, zero);

    configured.staticKernelBase = layout->staticKernelBase;
    configured.imageSize = layout->imageSize;
    configured.traceRingBase = layout->traceRingBase;
    configured.traceRingCounter = layout->traceRingCounter;
    configured.scratchBase = layout->scratchBase;
    configured.scratchSize = layout->scratchSize;
    configured.hostVMInfo64ControlBase = layout->hostVMInfo64ControlBase;
    configured.hostVMInfo64DataBase = layout->hostVMInfo64DataBase;
    configured.hostVMInfo64Size = (size_t)layout->hostVMInfo64Size;
    configured.socketPIDHashDescriptor = layout->socketPIDHashDescriptor;
    configured.socketApertureCountPointer =
        layout->socketApertureCountPointer;
    configured.socketApertureTablePointer =
        layout->socketApertureTablePointer;
    configured.socketDebug = layout->socketDebug;
    configured.remoteCallTROLockReturn = layout->remoteCallTROLockReturn;
    configured.remoteCallTROSpillFromFP =
        layout->remoteCallTROSpillFromFP;
    configured.remoteCallThreadMutexOffset =
        layout->remoteCallThreadMutexOffset;
    configured.remoteCallThreadCtidOffset =
        layout->remoteCallThreadCtidOffset;
    configured.remoteCallThreadIPCActiveOffset =
        layout->remoteCallThreadIPCActiveOffset;
    configured.remoteCallThreadASTOffset =
        layout->remoteCallThreadASTOffset;
    configured.remoteCallTaskExcGuardOffset =
        layout->remoteCallTaskExcGuardOffset;
    configured.remoteCallExceptionActionSize =
        layout->remoteCallExceptionActionSize;
    configured.bulkReadControlBase = layout->bulkReadControlBase;
    configured.bulkReadDataBase = layout->bulkReadDataBase;
    configured.bulkReadFlavor = 3;
    configured.bulkReadCount = 4;
    configured.bulkReadAckControlBase = layout->bulkReadAckControlBase;
    configured.bulkReadAckDataBase = layout->bulkReadAckDataBase;
    configured.bulkReadAckFlavor = 5;
    configured.bulkReadAckCount = 12;
    *target = configured;
    return YES;
}
