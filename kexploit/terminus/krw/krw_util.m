#import "krw_util.h"

#import <string.h>

BOOL KRWIsCanonicalKernelAddress(uint64_t address) {
    // Kernel logical tags occupy bits 59:56. Normalize only those four bits
    // for validation. The carrier still receives the original tagged address.
    uint64_t normalized = address | 0x0f00000000000000ULL;
    return (normalized & 0xffff800000000000ULL) ==
        0xffff800000000000ULL;
}

NSString *KRWHex64(uint64_t value) {
    return [NSString stringWithFormat:@"0x%016llx", value];
}

uint32_t KRWRead32(NSData *data, NSUInteger offset) {
    if (offset > data.length || sizeof(uint32_t) > data.length - offset) {
        return 0;
    }
    uint32_t value = 0;
    memcpy(&value, (const uint8_t *)data.bytes + offset, sizeof(value));
    return value;
}

uint64_t KRWRead64(NSData *data, NSUInteger offset) {
    if (offset > data.length || sizeof(uint64_t) > data.length - offset) {
        return 0;
    }
    uint64_t value = 0;
    memcpy(&value, (const uint8_t *)data.bytes + offset, sizeof(value));
    return value;
}

BOOL KRWWrite32(NSMutableData *data, NSUInteger offset, uint32_t value) {
    if (offset > data.length || sizeof(value) > data.length - offset) return NO;
    memcpy((uint8_t *)data.mutableBytes + offset, &value, sizeof(value));
    return YES;
}

BOOL KRWWrite64(NSMutableData *data, NSUInteger offset, uint64_t value) {
    if (offset > data.length || sizeof(value) > data.length - offset) return NO;
    memcpy((uint8_t *)data.mutableBytes + offset, &value, sizeof(value));
    return YES;
}
