#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

BOOL KRWIsCanonicalKernelAddress(uint64_t address);
NSString *KRWHex64(uint64_t value);

uint32_t KRWRead32(NSData *data, NSUInteger offset);
uint64_t KRWRead64(NSData *data, NSUInteger offset);
BOOL KRWWrite32(NSMutableData *data, NSUInteger offset, uint32_t value);
BOOL KRWWrite64(NSMutableData *data, NSUInteger offset, uint64_t value);

NS_ASSUME_NONNULL_END
