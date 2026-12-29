#import "krw_internal.h"

#import <string.h>
#import <unistd.h>

// The zero carrier clears one aligned 8-byte kernel word. A two-map carrier
// then restores its saved parser register through a small scratch procedure
// before the model exits. Every offset below is a byte offset in the verified
// HWX template or the target-owned 0x3000-byte kernel scratch range.
static const uint64_t kZeroRedirectProcedureOffset = 0x2500ULL;
static const uint64_t kZeroRedirectVectorOffset = 0x2620ULL;
static const uint64_t kZeroRedirectDescriptorOffset = 0x2640ULL;

static const uint64_t kExactFakeProcedureOffset = 0x2b38ULL;
static const uint64_t kExactFakeContextOffset = 0x2d30ULL;
static const uint64_t kExactStateVectorOffset = 0x2e10ULL;
static const uint64_t kExactStateVectorEndOffset = 0x2e60ULL;
static const uint64_t kExactStateOffset = 0x700ULL;
static const NSUInteger kExactStateCount = 9;
static const NSUInteger kExactStateRecordCount = kExactStateCount;
static const uint64_t kExactStateStride = 0x10ULL;
static const uint64_t kExactDescriptorVectorOffset = 0x2748ULL;
static const NSUInteger kExactBindVectorCapacity = 2;
static const uint64_t kExactBindSentinelDescriptorOffset = 0x28a0ULL;
static const uint64_t kExactBindSentinelMetadataOffset = 0x2920ULL;
static const uint64_t kExactDescriptorOffset = 0x2e80ULL;
static const uint64_t kExactMetadataVectorOffset = 0x2ef8ULL;
static const uint64_t kExactMetadataOffset = 0x2f00ULL;
static const uint64_t kExactTriplesOffset = 0x2f58ULL;
static const uint64_t kExactLogVectorOffset = 0x2980ULL;
static const uint64_t kExactLogBufferOffset = 0x29d0ULL;
static const uint64_t kExactLogRecordSize = 0x30ULL;
static const uint64_t kExactScratchEndOffset = 0x2fe8ULL;

static BOOL UsesComposedExactWrite(const KRWTarget *target) {
    return target && target->transientZeroWrite;
}

static BOOL UsesH12Carrier(const KRWTarget *target) {
    return target && target->hwxCPUSubtype == 3;
}

@interface KRWContext (ANEWritePrivate)
- (BOOL)validateAlignedWriteAddress:(uint64_t)address
                              error:(NSError **)error;
- (BOOL)validateMaxWriteAddress:(uint64_t)address error:(NSError **)error;
- (BOOL)expectedFailResult:(KRWModelLoadResult *)result
                        op:(NSString *)op
                     error:(NSError **)error;
- (BOOL)prepareZeroRedirectScratchWithError:(NSError **)error;
@end

@implementation KRWContext (ANEWrite)

#pragma mark - Write primitives

- (BOOL)validateAlignedWriteAddress:(uint64_t)address
                              error:(NSError **)error {
    if (!self.ready) return [self fail:@"krw not initialized" code:20 error:error];
    if (!KRWIsCanonicalKernelAddress(address) || (address & 7)) {
        return [self fail:[NSString stringWithFormat:
            @"write address is not canonical/aligned: %@", KRWHex64(address)]
                         code:21 error:error];
    }
    return YES;
}

- (BOOL)validateMaxWriteAddress:(uint64_t)address error:(NSError **)error {
    uint64_t last = 0;
    if (!self.ready) return [self fail:@"krw not initialized" code:20 error:error];
    if (!KRWIsCanonicalKernelAddress(address) ||
        __builtin_add_overflow(address, 7ULL, &last) ||
        !KRWIsCanonicalKernelAddress(last)) {
        return [self fail:[NSString stringWithFormat:
            @"max-write address is not a canonical eight-byte window: %@",
            KRWHex64(address)] code:21 error:error];
    }
    return YES;
}

- (BOOL)expectedFailResult:(KRWModelLoadResult *)result
                        op:(NSString *)op
                     error:(NSError **)error {
    NSNumber *underlying = [result.loadError.userInfo[@"_ANEErrorUnderlyingStatus"]
        isKindOfClass:NSNumber.class]
        ? result.loadError.userInfo[@"_ANEErrorUnderlyingStatus"] : nil;
    NSNumber *stage = [result.loadError.userInfo[@"_ANEErrorLoadStage"]
        isKindOfClass:NSNumber.class]
        ? result.loadError.userInfo[@"_ANEErrorLoadStage"] : nil;
    BOOL expected = result && !result.exceptionRaised && !result.loaded &&
        result.programHandle == 0 && result.loadError &&
        [result.loadError.domain isEqualToString:@"com.apple.appleneuralengine"] &&
        (result.loadError.code == 53 || result.loadError.code == 59) &&
        underlying.unsignedIntValue == 1 && stage.unsignedIntValue == 4;
    if (!expected) {
        return [self fail:[NSString stringWithFormat:
            @"%@ did not reach the pinned post-store failure: loaded=%d handle=%llu error=%@",
            op, result.loaded, result.programHandle,
            result.errorChain ?: @"missing-result"] code:22 error:error];
    }
    return YES;
}

- (BOOL)prepareZeroRedirectScratchWithError:(NSError **)error {
    if (_target.zeroMapCount != 2 || _zeroRedirectScratchReady) return YES;

    uint64_t procedure = 0;
    uint64_t vector = 0;
    uint64_t descriptor = 0;
    uint64_t scratchEnd = 0;
    if (__builtin_add_overflow(self.scratchAddress,
                               kZeroRedirectProcedureOffset, &procedure) ||
        __builtin_add_overflow(self.scratchAddress,
                               kZeroRedirectVectorOffset, &vector) ||
        __builtin_add_overflow(self.scratchAddress,
                               kZeroRedirectDescriptorOffset, &descriptor) ||
        __builtin_add_overflow(self.scratchAddress, _target.scratchSize,
                               &scratchEnd) ||
        procedure + 0x110 > vector || vector + 8 > descriptor ||
        descriptor + 0x78 > scratchEnd ||
        descriptor + 0x78 > self.scratchAddress + 0x2710ULL) {
        return [self fail:@"zero redirect exceeds its scratch contract"
                         code:23 error:error];
    }

    typedef struct {
        uint64_t address;
        uint64_t value;
    } ZeroRedirectWrite;
    const ZeroRedirectWrite writes[] = {
        // populateAllIOBinds first snapshots and sorts the bind range at
        // +0xd0/+0xd8/+0xe0.  The redirected object lives in persistent
        // scratch rather than a freshly zeroed allocation, so publish an
        // explicit empty range before the driver sees it.  Without this,
        // 24A94425 followed a stale entry equal to `procedure`, then faulted
        // at descriptor->name (+0x68).
        {procedure + 0xd0, vector},
        {procedure + 0xd8, vector},
        {procedure + 0xe0, vector},
        {procedure + 0x100, vector},
        {procedure + 0x108, vector + sizeof(uint64_t)},
        {procedure + 0x110, vector + sizeof(uint64_t)},
        {vector, descriptor},
        // descriptor+0x32 is the 16-bit resource kind.  Type 10 maps to
        // helper selector zero, which returns without storing through x4.
        {descriptor + 0x30, 10ULL << 16},
    };
    BOOL prepared = YES;
    for (NSUInteger i = 0;
         i < sizeof(writes) / sizeof(writes[0]); ++i) {
        if (![self write64MaxAtAddress:writes[i].address
                                 value:writes[i].value
                                 error:error]) {
            prepared = NO;
            break;
        }
    }
    if (!prepared) return NO;

    _zeroRedirectScratchReady = YES;
    return YES;
}

- (BOOL)zero64AtAddress:(uint64_t)address error:(NSError **)error {
    return [self zero64AtAddress:address loadResult:NULL error:error];
}

- (BOOL)zero64AtAddress:(uint64_t)address
             loadResult:(KRWModelLoadResult * _Nullable * _Nullable)loadResult
                  error:(NSError **)error {
    if (loadResult) *loadResult = nil;
    if (![self validateAlignedWriteAddress:address error:error]) return NO;
    if (_target.zeroMapCount == 2 &&
        ![self prepareZeroRedirectScratchWithError:error]) return NO;
    if (_zeroTemplate.length != _target.zeroTemplateSize ||
        !_zeroMapLayoutReady ||
        _zeroMapLayout.pairCount != _target.zeroMapCount ||
        _target.zeroMapCount == 0 || _target.zeroMapCount > 2) {
        return [self fail:@"zero64 template scalar mismatch" code:23 error:error];
    }
    for (uint32_t i = 0; i < _target.zeroMapCount; ++i) {
        NSUInteger low = _zeroMapLayout.lowMapFileOffsets[i];
        NSUInteger high = _zeroMapLayout.highMapFileOffsets[i];
        if (KRWRead32(_zeroTemplate, low + 0x34) != 0x00080002 ||
            KRWRead32(_zeroTemplate, high + 0x34) != 0x00080001 ||
            KRWRead32(_zeroTemplate, low + 0x64) != 105 ||
            KRWRead32(_zeroTemplate, high + 0x64) != 106 ||
            KRWRead32(_zeroTemplate, low + 0xb8) != 0 ||
            KRWRead32(_zeroTemplate, high + 0xb8) != 0) {
            return [self fail:@"zero64 template scalar mismatch"
                              code:23 error:error];
        }
    }
    if (_target.zeroMapCount == 2) {
        for (NSUInteger i = 0; i < 2; ++i) {
            NSUInteger descriptor = _zeroMapLayout.descriptorFileOffsets[i];
            if (KRWRead32(_zeroTemplate, descriptor + 0x24) != 4 ||
                KRWRead32(_zeroTemplate, descriptor + 0x2c) != 2 ||
                KRWRead32(_zeroTemplate, descriptor + 0x34) != 0x00010004) {
                return [self fail:@"zero64 redirect descriptor mismatch"
                                  code:23 error:error];
            }
            const NSUInteger low =
                _zeroMapLayout.redirectLowMapFileOffsets[i];
            const NSUInteger high =
                _zeroMapLayout.redirectHighMapFileOffsets[i];
            if (KRWRead32(_zeroTemplate, low + 0x34) != 0x00060001 ||
                KRWRead32(_zeroTemplate, high + 0x34) != 0x00070002 ||
                KRWRead32(_zeroTemplate, low + 0x64) != 103 ||
                KRWRead32(_zeroTemplate, high + 0x64) != 104 ||
                KRWRead32(_zeroTemplate, low + 0x9c) != 0 ||
                KRWRead32(_zeroTemplate, high + 0x9c) != 0 ||
                KRWRead32(_zeroTemplate, low + 0xb8) != 0 ||
                KRWRead32(_zeroTemplate, high + 0xb8) != 0) {
                return [self fail:@"zero64 redirect map mismatch"
                                  code:23 error:error];
            }
        }
    }
    uint64_t encoded = 0;
    if (__builtin_add_overflow(address, 0x80ULL, &encoded)) {
        return [self fail:@"zero64 target overflow" code:24 error:error];
    }
    NSMutableData *model = [_zeroTemplate mutableCopy];
    if (_target.zeroMapCount == 2) {
        const uint64_t redirect = self.scratchAddress +
            kZeroRedirectProcedureOffset;
        for (NSUInteger i = 0; i < 2; ++i) {
            if (!KRWWrite32(model,
                    _zeroMapLayout.redirectLowMapFileOffsets[i] + 0x9c,
                    (uint32_t)redirect) ||
                !KRWWrite32(model,
                    _zeroMapLayout.redirectHighMapFileOffsets[i] + 0x9c,
                    (uint32_t)(redirect >> 32))) {
                return [self fail:@"zero64 redirect patch failed"
                                 code:23 error:error];
            }
        }
    }
    for (uint32_t i = 0; i < _target.zeroMapCount; ++i) {
        if (!KRWWrite32(model,
                        _zeroMapLayout.lowMapFileOffsets[i] + 0x9c,
                        (uint32_t)encoded) ||
            !KRWWrite32(model,
                        _zeroMapLayout.highMapFileOffsets[i] + 0x9c,
                        (uint32_t)(encoded >> 32))) {
            return [self fail:@"zero64 target patch failed"
                             code:23 error:error];
        }
    }
    KRWModelLoadResult *result = [_transport loadModelData:model
        operation:KRWModelOperationZero error:error];
    if (!result) return [self fail:@"zero64 transport failure" code:25 error:error];
    // The native H12 runtime graph is structurally complete, so the parser
    // returns a live program after processing the malicious PlanarMap pair.
    // Pin that completion shape as tightly as the legacy post-store reject:
    // the exact H12 carrier has eight inputs and one output.
    BOOL h12Completed = _target.hwxCPUSubtype == 3 &&
        _target.zeroMapCount == 1 && !result.exceptionRaised &&
        result.loaded && result.programHandle != 0 &&
        result.numInputs == 8 && result.numOutputs == 1 && !result.loadError;
    const BOOL s6Completed = _target.hwxCPUSubtype == 6 &&
        _target.zeroMapCount == 1 && !result.exceptionRaised &&
        result.loaded && result.programHandle != 0 &&
        result.numInputs == 10 && result.numOutputs == 1 && !result.loadError;
    const BOOL h13Completed = _target.hwxCPUSubtype == 4 &&
        _target.zeroMapCount == 2 && !result.exceptionRaised &&
        result.loaded && result.programHandle != 0 && !result.loadError;
    const BOOL confirmedCompleted = _target.acceptsCompletedLoad &&
        !result.exceptionRaised && result.loaded &&
        result.programHandle != 0 && !result.loadError;
    if (!h12Completed && !s6Completed && !h13Completed &&
        !confirmedCompleted &&
        ![self expectedFailResult:result op:@"zero64" error:error]) return NO;
    if (loadResult) *loadResult = result;
    return YES;
}

- (BOOL)write64MaxAtAddress:(uint64_t)address
                       value:(uint64_t)value
                       error:(NSError **)error {
    return [self write64MaxAtAddress:address value:value loadResult:NULL
                               error:error];
}

- (BOOL)write64MaxAtAddress:(uint64_t)address
                       value:(uint64_t)value
                  loadResult:(KRWModelLoadResult * _Nullable * _Nullable)loadResult
                       error:(NSError **)error {
    if (loadResult) *loadResult = nil;
    if (![self validateMaxWriteAddress:address error:error]) return NO;
    if (_target.writeLowPlane == 0 || _target.writeHighPlane == 0) {
        return [self fail:@"write carrier is not resolved for this kernel"
                         code:26 error:error];
    }
    if (_writeTemplate.length != _target.writeTemplateSize ||
        !_maximumWriteLayoutReady) {
        return [self fail:@"write64_max template scalar mismatch" code:26 error:error];
    }
    NSMutableData *model = _writeModelScratch;
    if (model == nil) {
        model = [_writeTemplate mutableCopy];
        if (model == nil) {
            return [self fail:@"write model scratch unavailable"
                         code:26 error:error];
        }
        _writeModelScratch = model;
    }
    const NSUInteger lowMap =
        _maximumWriteLayout.targetMapFileOffsets[0];
    const NSUInteger highMap =
        _maximumWriteLayout.targetMapFileOffsets[1];
    const NSUInteger valueOffset =
        _maximumWriteLayout.valueLowFileOffsets[0];
    if (!KRWWrite32(model, lowMap + 0x64, _target.writeLowPlane) ||
        !KRWWrite32(model, lowMap + 0x9c, (uint32_t)address) ||
        !KRWWrite32(model, highMap + 0x64, _target.writeHighPlane) ||
        !KRWWrite32(model, highMap + 0x9c,
                    (uint32_t)(address >> 32)) ||
        !KRWWrite32(model, valueOffset, (uint32_t)value) ||
        !KRWWrite32(model, valueOffset + 8, (uint32_t)(value >> 32)) ||
        !KRWWrite64(model, _maximumWriteLayout.loadControlFileOffset, 0)) {
        return [self fail:@"write64_max model patch failed"
                         code:26 error:error];
    }
    KRWModelLoadResult *result = [_transport loadModelData:model
        operation:KRWModelOperationMaximum
        error:error];
    if (!result) return [self fail:@"write64_max transport failure" code:27 error:error];
    BOOL redirectCompleted = _target.zeroMapCount == 2 &&
        !result.exceptionRaised && result.loaded && result.programHandle != 0 &&
        result.numInputs == 7 && result.numOutputs == 1;
    const BOOL s6Completed = _target.hwxCPUSubtype == 6 &&
        _target.writeLowPlane == 93 && !result.exceptionRaised &&
        result.loaded && result.programHandle != 0 &&
        result.numInputs == 7 && result.numOutputs == 1;
    if (!redirectCompleted && !s6Completed &&
        ![self expectedFailResult:result op:@"write64_max" error:error]) return NO;
    if (loadResult) *loadResult = result;
    return YES;
}

- (BOOL)composedWrite64AtAddress:(uint64_t)address
                            value:(uint64_t)value
                            error:(NSError **)error {
    return [self composedWrite64AtAddress:address value:value
                            zeroLoadResult:NULL maxLoadResult:NULL
                                     error:error];
}

- (BOOL)composedWrite64AtAddress:(uint64_t)address
                            value:(uint64_t)value
                   zeroLoadResult:(KRWModelLoadResult * _Nullable * _Nullable)zeroLoadResult
                    maxLoadResult:(KRWModelLoadResult * _Nullable * _Nullable)maxLoadResult
                            error:(NSError **)error {
    if (zeroLoadResult) *zeroLoadResult = nil;
    if (maxLoadResult) *maxLoadResult = nil;
    if (![self validateAlignedWriteAddress:address error:error]) return NO;
    if (![self zero64AtAddress:address loadResult:zeroLoadResult
                         error:error]) return NO;
    if (value == 0) return YES;
    if (![self write64MaxAtAddress:address value:value
                        loadResult:maxLoadResult error:error]) return NO;
    return YES;
}

#pragma mark - Exact write context

- (BOOL)prepareExactWriteScratchWithError:(NSError **)error {
    _exactScratchReady = NO;
    _exactDescriptorVectorNeedsRepair = YES;
    // The exact-write descriptor vector overlaps the read graph's aux and
    // envelope slots. Rebuild the read graph if this path is used later.
    _readContextReady = NO;
    uint64_t scratchEnd = 0;
    uint64_t exactEnd = 0;
    uint64_t traceCounter = 0;
    uint64_t descriptorVectorStart = 0;
    uint64_t descriptorVectorEnd = 0;
    uint64_t bindSentinelVectorStart = 0;
    uint64_t bindSentinelVectorEnd = 0;
    uint64_t bindSentinelDescriptor = 0;
    uint64_t bindSentinelMetadata = 0;
    uint64_t bindSentinelMetadataEnd = 0;
    if (__builtin_add_overflow(self.scratchAddress, _target.scratchSize,
                               &scratchEnd) ||
        __builtin_add_overflow(self.scratchAddress, kExactScratchEndOffset,
                               &exactEnd) ||
        __builtin_add_overflow(self.scratchAddress,
                               kExactDescriptorVectorOffset,
                               &descriptorVectorStart) ||
        __builtin_add_overflow(descriptorVectorStart,
                               kExactBindVectorCapacity * sizeof(uint64_t),
                               &descriptorVectorEnd) ||
        __builtin_add_overflow(self.scratchAddress,
                               KRWExactBindSentinelVectorOffset,
                               &bindSentinelVectorStart) ||
        __builtin_add_overflow(bindSentinelVectorStart,
                               kExactBindVectorCapacity * sizeof(uint64_t),
                               &bindSentinelVectorEnd) ||
        __builtin_add_overflow(self.scratchAddress,
                               kExactBindSentinelDescriptorOffset,
                               &bindSentinelDescriptor) ||
        __builtin_add_overflow(self.scratchAddress,
                               kExactBindSentinelMetadataOffset,
                               &bindSentinelMetadata) ||
        __builtin_add_overflow(bindSentinelMetadata, 0x58,
                               &bindSentinelMetadataEnd) ||
        __builtin_add_overflow(_target.traceRingCounter, self.slide,
                               &traceCounter) ||
        exactEnd > scratchEnd ||
        descriptorVectorStart < self.scratchAddress ||
        descriptorVectorEnd > scratchEnd ||
        bindSentinelVectorStart < self.scratchAddress ||
        bindSentinelVectorEnd > bindSentinelDescriptor ||
        bindSentinelDescriptor + 0x78 > bindSentinelMetadata ||
        bindSentinelMetadataEnd >
            self.scratchAddress + kExactFakeProcedureOffset ||
        !KRWIsCanonicalKernelAddress(traceCounter)) {
        return [self fail:@"exact-write graph exceeds pinned writable scratch"
                         code:28 error:error];
    }

    const uint64_t base = self.scratchAddress;
    const uint64_t context = base + kExactFakeContextOffset;
    const uint64_t stateVector = base + kExactStateVectorOffset;
    const uint64_t state = base + kExactStateOffset;
    const uint64_t procedure = base + kExactFakeProcedureOffset;
    const uint64_t descriptorVector = descriptorVectorStart;
    const uint64_t descriptor = base + kExactDescriptorOffset;
    const uint64_t bindDescriptorVector = bindSentinelVectorStart;
    const uint64_t bindDescriptor = bindSentinelDescriptor;
    const uint64_t bindMetadata = bindSentinelMetadata;
    const uint64_t metadataVector = base + kExactMetadataVectorOffset;
    const uint64_t metadata = base + kExactMetadataOffset;
    const uint64_t triples = base + kExactTriplesOffset;
    const uint64_t logVector = base + kExactLogVectorOffset;
    const uint64_t logBuffer = base + kExactLogBufferOffset;
    const uint64_t logRecordCapacity = 1;
    const uint64_t logBufferEnd =
        logBuffer + logRecordCapacity * kExactLogRecordSize;
    const BOOL h12NaturalZero = UsesH12Carrier(&_target);

    typedef struct {
        uint64_t address;
        uint64_t value;
    } ExactScratchWrite;
    ExactScratchWrite writes[1056] = {0};
    NSUInteger count = 0;
#define EXACT_SCRATCH_WRITE(a, v) \
    do { writes[count++] = (ExactScratchWrite){(a), (v)}; } while (0)
    EXACT_SCRATCH_WRITE(context + 0xa0, stateVector);
    EXACT_SCRATCH_WRITE(context + 0xa8,
                        stateVector + kExactStateCount * sizeof(uint64_t));
    // traverseAllProcedureAndOperationGraphs appends one owned state pointer
    // at the current end before it invokes either bind parser.  Reserve slot
    // 9 for that append while slots 0..8 retain private parser caches.
    EXACT_SCRATCH_WRITE(context + 0xb0,
                        stateVector +
                            (kExactStateCount + 1) * sizeof(uint64_t));
    // populateBindIO validates plane-name spans against this client-program
    // window before it formats an error.  Keep the forged packed name/kind
    // value (0x20000) inside a small, non-wrapping interval.
    EXACT_SCRATCH_WRITE(context + 0x18, 0);
    EXACT_SCRATCH_WRITE(context + 0xd8, 1);
// The caller reuses one cache per procedure across multiple variants, while
// rebuilding the input/output record vectors for every variant.  If the first
// variant publishes its current append index, a later nine-record builder can
// inherit index 9 and hit the strict index < count guard.  Pre-publish index 0
// for all three cached indices instead: every fresh builder owns record 0, and
// the caller can safely reuse that stable selection across variants.
    for (NSUInteger i = 0; i < kExactStateCount; ++i) {
        const uint64_t laneState = state + i * kExactStateStride;
        EXACT_SCRATCH_WRITE(stateVector + i * sizeof(uint64_t), laneState);
        // byte +0 is the published/valid bit; cached input indices at +4/+8
        // and the cached output index at +0xc remain zero.
        EXACT_SCRATCH_WRITE(laneState, 1);
        EXACT_SCRATCH_WRITE(laneState + 8, 0);
    }

    EXACT_SCRATCH_WRITE(procedure, 0);
    EXACT_SCRATCH_WRITE(procedure + 0x40, logVector);
    EXACT_SCRATCH_WRITE(procedure + 0x50, triples);
    EXACT_SCRATCH_WRITE(procedure + 0x58, triples + 0x18);
    // Keep the parser dormant while this graph is assembled.  The exact-write
    // controls publish the single live bind only after every pointer is ready.
    EXACT_SCRATCH_WRITE(procedure + 0xa0, 0);
    EXACT_SCRATCH_WRITE(procedure + 0xa8, 0);
    EXACT_SCRATCH_WRITE(procedure + 0xb0, 0);
    EXACT_SCRATCH_WRITE(procedure + 0xb8, 0);
    EXACT_SCRATCH_WRITE(procedure + 0xc0, 0);
    // The caller iterates [procedure+0x100,+0x108) and writes through the
    // matching one-slot +0x118 range.  Keep this vector at exactly one entry;
    // the larger parser-driven span is installed independently at +0x160.
    EXACT_SCRATCH_WRITE(procedure + 0x100, descriptorVector);
    EXACT_SCRATCH_WRITE(procedure + 0x108, descriptorVector + 8);
    // The exact-write controls replace +0x118/+0x120 with the requested output
    // interval before the fake procedure is ever consumed.
    EXACT_SCRATCH_WRITE(procedure + 0x130, metadataVector);
    EXACT_SCRATCH_WRITE(procedure + 0x138, metadataVector + 8);
    EXACT_SCRATCH_WRITE(procedure + 0x148, 0);
    EXACT_SCRATCH_WRITE(procedure + 0x150, 0);
    EXACT_SCRATCH_WRITE(procedure + 0x1f0, 0);

    EXACT_SCRATCH_WRITE(descriptorVector, descriptor);
    // descriptor+0x32 is the 16-bit kind.  Kind 2 maps to helper type 9.
    EXACT_SCRATCH_WRITE(descriptor + 0x30, 2ULL << 16);
    EXACT_SCRATCH_WRITE(descriptor + 0x38, 0);
    EXACT_SCRATCH_WRITE(descriptor + 0x48, 0);
    EXACT_SCRATCH_WRITE(descriptor + 0x60, 0);
    // The second exact-write control initializes descriptor+0x70 to the value.
    EXACT_SCRATCH_WRITE(metadataVector, metadata);
    // Preserve the original exact-output metadata type. The two-map carrier's
    // type-10 bind sentinel lives in an independent descriptor/metadata pair.
    EXACT_SCRATCH_WRITE(metadata + 0x08, 0);
    EXACT_SCRATCH_WRITE(metadata + 0x48, 0);
    EXACT_SCRATCH_WRITE(metadata + 0x50, 0);
    EXACT_SCRATCH_WRITE(triples, 0);
    EXACT_SCRATCH_WRITE(triples + 8, 0);
    EXACT_SCRATCH_WRITE(triples + 0x10, 0);
    // d395a8 treats +0x08/+0x10/+0x18 as begin/current/end.  Point begin at
    // the post-record cursor: after the single observed append, current equals
    // begin and d39d10 takes its empty-vector fast path.
    EXACT_SCRATCH_WRITE(logVector + 0x08, logBufferEnd);
    // The final exact-write control initializes current (+0x10) to logBuffer.
    EXACT_SCRATCH_WRITE(logVector + 0x18, logBufferEnd);
    // The vector is followed by an unordered-map header.  These fields must
    // not inherit scratch contents even though the empty fast path skips use.
    EXACT_SCRATCH_WRITE(logVector + 0x20, 0);
    EXACT_SCRATCH_WRITE(logVector + 0x28, 0);
    EXACT_SCRATCH_WRITE(logVector + 0x30, 0);
    EXACT_SCRATCH_WRITE(logVector + 0x38, 0);
    EXACT_SCRATCH_WRITE(logVector + 0x40, 0);
    EXACT_SCRATCH_WRITE(logVector + 0x48, 0x3f800000ULL);
    for (NSUInteger i = 1; i < kExactBindVectorCapacity; ++i) {
        EXACT_SCRATCH_WRITE(descriptorVector + i * sizeof(uint64_t),
                            descriptor);
    }
    for (NSUInteger i = 0; i < kExactBindVectorCapacity; ++i) {
        EXACT_SCRATCH_WRITE(
            bindDescriptorVector + i * sizeof(uint64_t), bindDescriptor);
    }
    EXACT_SCRATCH_WRITE(procedure + KRWExactBindVectorOffset,
                        bindDescriptorVector);
    EXACT_SCRATCH_WRITE(procedure + KRWExactBindVectorOffset + 8,
                        bindDescriptorVector +
                            kExactBindVectorCapacity * sizeof(uint64_t));
    EXACT_SCRATCH_WRITE(bindDescriptor + 0x30, 2ULL << 16);
    EXACT_SCRATCH_WRITE(bindDescriptor + 0x38, 0);
    EXACT_SCRATCH_WRITE(bindDescriptor + 0x48, bindMetadata);
    EXACT_SCRATCH_WRITE(bindDescriptor + 0x60, 0);
    // The exact-write controls mirror the value at +0x70 before launch.
    EXACT_SCRATCH_WRITE(bindDescriptor + 0x70, 0);
    // Type 10 takes the bounded skip route. Type 9 enters a distinct helper
    // and must remain exclusive to the exact-output descriptor.
    EXACT_SCRATCH_WRITE(bindMetadata + 0x08, 10);
    EXACT_SCRATCH_WRITE(bindMetadata + 0x48, 0);
    EXACT_SCRATCH_WRITE(bindMetadata + 0x50, 0);
    EXACT_SCRATCH_WRITE(context + 0x28, 0x40000);
#undef EXACT_SCRATCH_WRITE

    NSCAssert(count <= sizeof(writes) / sizeof(writes[0]),
              @"exact scratch write table overflow");
    NSCAssert(kExactStateVectorOffset +
                      (kExactStateCount + 1) * sizeof(uint64_t) <=
                  kExactStateVectorEndOffset &&
                  kExactStateRecordCount == kExactStateCount &&
                  kExactStateOffset >= 0x700 &&
                  kExactStateOffset +
                          kExactStateRecordCount * kExactStateStride <=
                      KRWScratchChildAOffset,
              @"exact state vector/cache packing is outside protected gaps");
    NSCAssert(kExactDescriptorVectorOffset >= KRWScratchAuxOffset + 0xb0 &&
                  kExactDescriptorVectorOffset +
                          kExactBindVectorCapacity * sizeof(uint64_t) <=
                      kExactFakeProcedureOffset &&
                  kExactBindSentinelMetadataOffset + 0x58 <=
                      kExactLogVectorOffset &&
                  kExactLogVectorOffset + 0x50 <=
                      kExactLogBufferOffset &&
                  kExactLogBufferOffset + kExactLogRecordSize <=
                      kExactFakeProcedureOffset &&
                  kExactTriplesOffset + 0x18 <= kExactScratchEndOffset &&
                  (KRWReversibleScratchOffset & 7) == 0 &&
                  KRWReadEnvelopeOffset + sizeof(uint64_t) <=
                      KRWReversibleScratchOffset &&
                  KRWReversibleScratchOffset + KRWReversibleScratchSpan <=
                      KRWExactBindSentinelVectorOffset &&
                  KRWExactBindSentinelVectorOffset +
                          kExactBindVectorCapacity * sizeof(uint64_t) <=
                      kExactBindSentinelDescriptorOffset &&
                  kExactBindSentinelDescriptorOffset + 0x78 <=
                      kExactBindSentinelMetadataOffset &&
                  kExactBindSentinelMetadataOffset + 0x58 <=
                      kExactFakeProcedureOffset,
              @"exact descriptor/graph packing is outside protected scratch");
    NSCAssert(KRWReadAuxLinkOffset == kExactDescriptorVectorOffset &&
                  KRWReadEnvelopeOffset ==
                      kExactDescriptorVectorOffset + sizeof(uint64_t) &&
                  KRWReadEnvelopeOffset + sizeof(uint64_t) ==
                      kExactDescriptorVectorOffset +
                          kExactBindVectorCapacity * sizeof(uint64_t),
              @"read repair slots are outside the exact descriptor vector");
    // Keep trace traffic bounded even when scratch is now outside the ring.
    // H12's linker-padding scratch does not overlap that trace and its native
    // zero graph is transient, so do not touch the unrelated counter here.
    if (!h12NaturalZero &&
        ![self zero64AtAddress:traceCounter error:error]) return NO;
    for (NSUInteger i = 0; i < count; ++i) {
        // The exact H12 scratch is loader-zeroed anonymous padding. Preserve
        // every required zero instead of invoking the successful native zero
        // graph, which later republishes parser residue. Values 1 and 10 are
        // below that residue, so seed them with the monotonic carrier directly
        // from loader zero; pointer-sized and larger fields remain safe under
        // the normal zero+max composition.
        BOOL fieldWritten = YES;
        if (!h12NaturalZero || writes[i].value != 0) {
            BOOL smallH12Scalar = h12NaturalZero &&
                (writes[i].value == 1 || writes[i].value == 10);
            fieldWritten = smallH12Scalar ?
                [self write64MaxAtAddress:writes[i].address
                                    value:writes[i].value error:error] :
                [self composedWrite64AtAddress:writes[i].address
                                          value:writes[i].value error:error];
        }
        if (!fieldWritten) return NO;
    }
    [self emit:@"KRW persistent carrier state ready"];
    _exactScratchReady = YES;
    _exactDescriptorVectorNeedsRepair = NO;
    return YES;
}

- (BOOL)write64ExactAtAddress:(uint64_t)address
                         value:(uint64_t)value
                         error:(NSError **)error {
    if (![self validateAlignedWriteAddress:address error:error]) return NO;
    uint64_t targetEnd = 0;
    if (__builtin_add_overflow(address, 8ULL, &targetEnd) ||
        !KRWIsCanonicalKernelAddress(targetEnd - 1)) {
        return [self fail:@"write64_exact target window overflow"
                         code:29 error:error];
    }
    const BOOL h12DirectZero = UsesH12Carrier(&_target) && value == 0;
    if (UsesComposedExactWrite(&_target) && !h12DirectZero) {
        // Clear the target first so the unsigned-max carrier produces the
        // requested value exactly. UINT64_MAX needs no destructive clear.
        const BOOL transientTargetZero = value != UINT64_MAX;
        BOOL issued = transientTargetZero ?
            [self composedWrite64AtAddress:address value:value error:error] :
            [self write64MaxAtAddress:address value:value error:error];
        if (!issued) return NO;
        // A two-map load can return before the final mapped store is visible.
        // Its bounded completion window does not apply to the synchronous
        // H12 post-store reject.
        if (_target.zeroMapCount == 2) {
            usleep(1200 * 1000);
        }
        return YES;
    }
    if (!_exactScratchReady &&
        ![self prepareExactWriteScratchWithError:error]) return NO;

    // The interval check in the type-9 helper uses [value, value+1).  The
    // sole wrapping value cannot satisfy that comparison, but the old max
    // primitive writes UINT64_MAX exactly without a destructive zero.
    if (value == UINT64_MAX) {
        if (![self write64MaxAtAddress:address value:value error:error]) return NO;
        return YES;
    }

    const uint64_t base = self.scratchAddress;
    const uint64_t context = base + kExactFakeContextOffset;
    const uint64_t procedure = base + kExactFakeProcedureOffset;
    const uint64_t descriptor = base + kExactDescriptorOffset;
    const uint64_t bindDescriptor =
        base + kExactBindSentinelDescriptorOffset;
    const uint64_t logVector = base + kExactLogVectorOffset;
    const uint64_t logBuffer = base + kExactLogBufferOffset;
    uint64_t traceCounter = 0;
    if (__builtin_add_overflow(_target.traceRingCounter, self.slide,
                               &traceCounter) ||
        !KRWIsCanonicalKernelAddress(traceCounter) ||
        (!h12DirectZero &&
         ![self zero64AtAddress:traceCounter error:error])) {
        _exactScratchReady = NO;
        return NO;
    }

    if (_exactDescriptorVectorNeedsRepair) {
        const uint64_t repairOffsets[] = {
            KRWReadAuxLinkOffset,
            KRWReadEnvelopeOffset,
        };
        for (NSUInteger i = 0;
             i < sizeof(repairOffsets) / sizeof(repairOffsets[0]); ++i) {
            if (![self composedWrite64AtAddress:base + repairOffsets[i]
                                           value:descriptor
                                           error:error]) {
                _exactScratchReady = NO;
                return NO;
            }
        }
        _exactDescriptorVectorNeedsRepair = NO;
    }

    struct {
        uint64_t address;
        uint64_t value;
    } controls[32] = {0};
    NSUInteger controlCount = 0;
#define EXACT_CONTROL(a, v) \
    do { controls[controlCount++] = (__typeof__(controls[0])){(a), (v)}; } while (0)
    if (!h12DirectZero) {
        EXACT_CONTROL(context + 0xd0, value);
        EXACT_CONTROL(descriptor + 0x70, value);
        EXACT_CONTROL(bindDescriptor + 0x70, value);
    }
        // ca9afc treats +0x118/+0x120 as a contiguous output range and
        // ca9b14 stores directly at begin[index], not through an element.
    EXACT_CONTROL(procedure + 0x118, address);
    EXACT_CONTROL(procedure + 0x120, targetEnd);
    EXACT_CONTROL(logVector + 0x10, logBuffer);
    // This must be the final composed control: output parsing loops while
    // procedure+0xa0 exceeds its next descriptor index.
    EXACT_CONTROL(procedure + 0xa0, 1);
#undef EXACT_CONTROL
    NSCAssert(controlCount <= sizeof(controls) / sizeof(controls[0]),
              @"exact control write table overflow");
    for (NSUInteger i = 0;
         i < controlCount; ++i) {
        BOOL h12SmallControl = h12DirectZero &&
            controls[i].value == 1 &&
            controls[i].address == procedure + 0xa0;
        BOOL controlWritten = h12SmallControl ?
            [self write64MaxAtAddress:controls[i].address
                                value:controls[i].value error:error] :
            [self composedWrite64AtAddress:controls[i].address
                                      value:controls[i].value error:error];
        if (!controlWritten) {
            _exactScratchReady = NO;
            return NO;
        }
    }
    // A two-map carrier can report completion before its final stores are
    // necessarily visible.  On a repeated exact invocation, procedure+0x40's
    // vector current still contained the prior post-append cursor when the
    // carrier started, so d395a8 treated it as full and attempted to free the
    // forged end pointer.  Let every control store, especially logVector+0x10,
    // become visible before consuming the graph.
    if (_target.zeroMapCount == 2) {
        usleep(1200 * 1000);
    }

    if (_exactWriteTemplate.length != _target.exactWriteTemplateSize ||
        !_exactWriteLayoutReady) {
        _exactScratchReady = NO;
        return [self fail:@"write64_exact template scalar mismatch"
                         code:29 error:error];
    }
    NSMutableData *model = [_exactWriteTemplate mutableCopy];
    // The one-map graph reloads the caller procedure from main-sp+0xe0. The
    // common two-map graph uses main-sp+0xd8. Each output plane advances four
    // bytes, so the latter overwrite moves back two planes. The target plan
    // records the low plane because the legacy subtype-5 graph is different.
    const uint32_t callerProcedureLowPlane =
        _target.exactCallerProcedureLowPlane;
    const uint32_t callerProcedureHighPlane =
        callerProcedureLowPlane + 1;
    const NSUInteger *maps = _exactWriteLayout.mapFileOffsets;
    BOOL patched =
        KRWWrite32(model, maps[0] + 0x9c, (uint32_t)context) &&
        KRWWrite32(model, maps[1] + 0x9c,
                   (uint32_t)(context >> 32)) &&
        KRWWrite32(model, maps[2] + 0x9c, (uint32_t)procedure) &&
        KRWWrite32(model, maps[3] + 0x9c,
                   (uint32_t)(procedure >> 32)) &&
        KRWWrite32(model, maps[4] + 0x9c, (uint32_t)procedure) &&
        KRWWrite32(model, maps[5] + 0x9c,
                   (uint32_t)(procedure >> 32)) &&
        KRWWrite32(model, maps[4] + 0x64, callerProcedureLowPlane) &&
        KRWWrite32(model, maps[5] + 0x64,
                   callerProcedureHighPlane) &&
        KRWWrite64(model, _exactWriteLayout.loadControlFileOffset, 0);
    if (!patched) {
        _exactScratchReady = NO;
        return [self fail:@"write64_exact model patch failed"
                         code:29 error:error];
    }

    KRWModelLoadResult *result = [_transport loadModelData:model
        operation:KRWModelOperationExactWrite error:error];
    if (!result ||
        ![self expectedFailResult:result op:@"write64_exact" error:error]) {
        _exactScratchReady = NO;
        if (!result && error && !*error) {
            [self fail:@"write64_exact transport failure" code:29 error:error];
        }
        return NO;
    }
    // Every direct exact invocation borrows the read graph's aux/envelope
    // links for its descriptor vector. Force the next read to republish the
    // complete graph instead of retargeting a context whose links were lost.
    _readContextReady = NO;
    return YES;
}

@end
