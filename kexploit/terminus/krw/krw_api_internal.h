#import "krw_internal.h"

NS_ASSUME_NONNULL_BEGIN

// The public and demo-only C boundaries share one serialized process-wide
// session. Call KRWAPILock before reading the context or invoking an operation.
NSRecursiveLock *KRWAPILock(void);
KRWContext *_Nullable KRWAPIContext(void);
int KRWAPISetError(KRWStatus status, NSString *message);
void KRWAPIClearError(void);
int KRWAPIValidateBuffer(uint64_t address,
                         const void *_Nullable buffer,
                         size_t size,
                         NSString *operation);

NS_ASSUME_NONNULL_END
