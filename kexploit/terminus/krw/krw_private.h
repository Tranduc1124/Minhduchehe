#import "krw.h"

NS_ASSUME_NONNULL_BEGIN

// Demo-only carrier controls. Bulk begin and end must remain paired. On a
// socket target, the pair temporarily uses the acknowledged ANE cache and
// restores the socket before it returns to normal buffer reads and writes.
FOUNDATION_EXPORT int krw_kread_bulk_session_begin(void);
FOUNDATION_EXPORT int krw_kread_bulk_session_end(void);
FOUNDATION_EXPORT int krw_kwrite64_observed(uint64_t kaddr, uint64_t value);
FOUNDATION_EXPORT int krw_kmax64(uint64_t kaddr, uint64_t value);
FOUNDATION_EXPORT int krw_kwrite64_exact(uint64_t kaddr, uint64_t value);
/// Stores one aligned 8-byte word through the active socket without reading
/// it back. The caller must own the target lifetime and any later proof. This
/// is for fields such as AST bits that the kernel can consume immediately.
FOUNDATION_EXPORT int krw_kwrite64_exact_noreadback(
    uint64_t kaddr, uint64_t value);
FOUNDATION_EXPORT int krw_transport_quiesce(uint32_t timeout_ms);
FOUNDATION_EXPORT BOOL krw_uses_socket_carrier(void);

/// Returns the runtime kernel address of the PID-hash descriptor that the
/// exact kernelcache resolver found. Demo uses it to locate processes by PID
/// without a global process-list address or a device profile.
FOUNDATION_EXPORT int krw_pid_hash_descriptor(uint64_t *address);

typedef struct {
    uint64_t lockReturn;
    int32_t spillFromFP;
    uint32_t threadMutexOffset;
    uint32_t threadCtidOffset;
    uint32_t threadIPCActiveOffset;
    uint32_t threadASTOffset;
    uint32_t taskExcGuardOffset;
    uint32_t exceptionActionSize;
} KRWRemoteCallStackLayout;

/// Returns the lock frame and thread fields decoded from the exact kernel's
/// thread_set_exception_ports instruction flow. Offsets and the exception
/// action size are byte distances from their named object or frame pointer.
FOUNDATION_EXPORT int krw_remotecall_stack_layout(
    KRWRemoteCallStackLayout *layout);

NS_ASSUME_NONNULL_END
