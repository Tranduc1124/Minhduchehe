#ifndef TERMINUS_KERNEL_LAYOUT_H
#define TERMINUS_KERNEL_LAYOUT_H

#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    KRWANEGenerationUnknown = 0,
    KRWANEGenerationH11 = 11,
    KRWANEGenerationH16 = 16,
} KRWANEGeneration;

// Every address is an unslid kernel virtual byte address from the exact
// kernelcache. The app derives this object before it starts ANE. It owns the
// object for one initialization and stores a copy only when that copy is bound
// to the current boot. Sizes are bytes. Cache controls point at 0x28-byte
// records. Cache data fields point at their complete backing arrays.
typedef struct {
    uint64_t staticKernelBase;
    uint64_t imageSize;
    uint64_t traceRingBase;
    uint64_t traceRingCounter;
    uint64_t scratchBase;
    uint64_t scratchSize;
    uint64_t hostVMInfo64ControlBase;
    uint64_t hostVMInfo64DataBase;
    uint64_t hostVMInfo64Size;
    uint64_t socketPIDHashDescriptor;
    uint64_t socketApertureCountPointer;
    uint64_t socketApertureTablePointer;
    uint64_t socketDebug;
    uint64_t remoteCallTROLockReturn;
    uint32_t remoteCallTROSpillFromFP;
    uint32_t remoteCallThreadMutexOffset;
    uint32_t remoteCallThreadCtidOffset;
    uint32_t remoteCallThreadIPCActiveOffset;
    uint32_t remoteCallThreadASTOffset;
    uint32_t remoteCallTaskExcGuardOffset;
    uint32_t remoteCallExceptionActionSize;
    uint64_t bulkReadControlBase;
    uint64_t bulkReadDataBase;
    uint64_t bulkReadAckControlBase;
    uint64_t bulkReadAckDataBase;
    uint32_t aneGeneration;
    uint32_t readPostObjectLinkOffset;
    uint32_t readSinkLowPlane;
    uint32_t readSinkHighPlane;
    uint32_t writeLowPlane;
    uint32_t writeHighPlane;
} KRWKernelLayout;

// Parse one decompressed fileset kernelcache. The parser accepts no device or
// build input. It finds each address from Mach-O ownership, chained pointers,
// or a unique ARM64 data-flow signature. `reason` receives a short failure
// description when supplied.
int krw_kernel_layout_resolve(const void *bytes,
                              size_t length,
                              KRWKernelLayout *layout,
                              char *reason,
                              size_t reasonSize);

// Check a previously derived object before reuse from the same-boot cache.
// This validates complete ranges and fixed relationships. It cannot establish
// kernel identity; the caller must bind the object to the current boot.
int krw_kernel_layout_validate(const KRWKernelLayout *layout,
                               char *reason,
                               size_t reasonSize);

#ifdef __cplusplus
}
#endif

#endif
