#import "MDDeviceUUID.h"
#import "MDShield.h"
#import "ESPPrefs.h"

#import <Security/Security.h>
#import <CommonCrypto/CommonDigest.h>
#import <dlfcn.h>
#import <string.h>

static NSString *MDFormatCanonicalUUIDFromSeed(NSString *seed) {
    if (seed.length == 0) return nil;
    NSData *data = [seed dataUsingEncoding:NSUTF8StringEncoding];
    if (!data.length) return nil;

    uint8_t digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256(data.bytes, (CC_LONG)data.length, digest);

    digest[6] = (uint8_t)((digest[6] & 0x0F) | 0x40);
    digest[8] = (uint8_t)((digest[8] & 0x3F) | 0x80);

    return [NSString stringWithFormat:
            @"%02X%02X%02X%02X-%02X%02X-%02X%02X-%02X%02X-%02X%02X%02X%02X%02X%02X",
            digest[0], digest[1], digest[2], digest[3],
            digest[4], digest[5],
            digest[6], digest[7],
            digest[8], digest[9],
            digest[10], digest[11], digest[12], digest[13], digest[14], digest[15]];
}

static BOOL MDIsValidUUIDString(NSString *s) {
    if (s.length < 8 || s.length > 128) return NO;
    NSCharacterSet *allowed = [NSCharacterSet characterSetWithCharactersInString:@"ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"];
    return [[s stringByTrimmingCharactersInSet:allowed] length] == 0;
}

#pragma mark - Hardware Identifiers (IOKit + MobileGestalt via dlopen)

typedef mach_port_t (*PFN_IORegistryEntryFromPath)(mach_port_t, const char *);
typedef CFMutableDictionaryRef (*PFN_IOServiceMatching)(const char *);
typedef mach_port_t (*PFN_IOServiceGetMatchingService)(mach_port_t, CFDictionaryRef);
typedef CFTypeRef (*PFN_IORegistryEntryCreateCFProperty)(mach_port_t, CFStringRef, CFAllocatorRef, uint32_t);
typedef kern_return_t (*PFN_IOObjectRelease)(mach_port_t);

static NSString *MDReadIOKitPlatformUUID(void) {
    void *h = dlopen([MD_OBF_STR("/System/Library/Frameworks/IOKit.framework/IOKit") UTF8String], RTLD_LAZY);
    if (!h) return nil;

    auto pFromPath   = (PFN_IORegistryEntryFromPath)dlsym(h, [MD_OBF_STR("IORegistryEntryFromPath") UTF8String]);
    auto pMatching   = (PFN_IOServiceMatching)dlsym(h, [MD_OBF_STR("IOServiceMatching") UTF8String]);
    auto pGetService = (PFN_IOServiceGetMatchingService)dlsym(h, [MD_OBF_STR("IOServiceGetMatchingService") UTF8String]);
    auto pCreateProp = (PFN_IORegistryEntryCreateCFProperty)dlsym(h, [MD_OBF_STR("IORegistryEntryCreateCFProperty") UTF8String]);
    auto pRelease    = (PFN_IOObjectRelease)dlsym(h, [MD_OBF_STR("IOObjectRelease") UTF8String]);
    if (!pCreateProp || !pRelease) return nil;

    NSString *result = nil;
    NSString *kPropUUID = MD_OBF_STR("IOPlatformUUID");
    NSString *kPropSN   = MD_OBF_STR("IOPlatformSerialNumber");

    if (pMatching && pGetService) {
        CFMutableDictionaryRef match = pMatching([MD_OBF_STR("IOPlatformExpertDevice") UTF8String]);
        if (match) {
            mach_port_t svc = pGetService(0, match);
            if (svc) {
                CFTypeRef uuidRef = pCreateProp(svc, (__bridge CFStringRef)kPropUUID, kCFAllocatorDefault, 0);
                if (uuidRef && CFGetTypeID(uuidRef) == CFStringGetTypeID()) {
                    NSString *str = [(__bridge NSString *)uuidRef stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                    if (str.length >= 8) result = str;
                }
                if (uuidRef) CFRelease(uuidRef);

                if (result.length == 0) {
                    CFTypeRef snRef = pCreateProp(svc, (__bridge CFStringRef)kPropSN, kCFAllocatorDefault, 0);
                    if (snRef && CFGetTypeID(snRef) == CFStringGetTypeID()) {
                        NSString *str = [(__bridge NSString *)snRef stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                        if (str.length >= 6) result = [NSString stringWithFormat:@"SN:%@", str];
                    }
                    if (snRef) CFRelease(snRef);
                }
                pRelease(svc);
            }
        }
    }

    if (result.length == 0 && pFromPath) {
        mach_port_t tree = pFromPath(0, [MD_OBF_STR("IODeviceTree:/") UTF8String]);
        if (tree) {
            CFTypeRef uuidRef = pCreateProp(tree, (__bridge CFStringRef)kPropUUID, kCFAllocatorDefault, 0);
            if (uuidRef && CFGetTypeID(uuidRef) == CFStringGetTypeID()) {
                NSString *str = [(__bridge NSString *)uuidRef stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
                if (str.length >= 8) result = str;
            }
            if (uuidRef) CFRelease(uuidRef);
            pRelease(tree);
        }
    }

    return result;
}

typedef CFTypeRef (*PFN_MGCopyAnswer)(CFStringRef property);

static NSString *MDReadMobileGestaltUDID(void) {
    void *h = dlopen([MD_OBF_STR("/usr/lib/libMobileGestalt.dylib") UTF8String], RTLD_LAZY);
    if (!h) return nil;
    auto pMG = (PFN_MGCopyAnswer)dlsym(h, [MD_OBF_STR("MGCopyAnswer") UTF8String]);
    if (!pMG) return nil;

    NSString *result = nil;
    NSArray<NSString *> *props = @[ MD_OBF_STR("UniqueDeviceID"), MD_OBF_STR("SerialNumber") ];
    for (NSString *prop in props) {
        CFTypeRef val = pMG((__bridge CFStringRef)prop);
        if (val && CFGetTypeID(val) == CFStringGetTypeID()) {
            NSString *s = [(__bridge NSString *)val stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
            if (s.length >= 8) {
                result = [NSString stringWithFormat:@"%@:%@", prop, s];
                CFRelease(val);
                break;
            }
        }
        if (val) CFRelease(val);
    }
    return result;
}

static NSString *MDComputeHardwareDeviceUUID(void) {
    NSString *hw = MDReadIOKitPlatformUUID();
    if (hw.length > 0) {
        return MDFormatCanonicalUUIDFromSeed([NSString stringWithFormat:@"%@:%@", MD_OBF_STR("MINHDUC-HW-V1"), [hw uppercaseString]]);
    }
    NSString *mg = MDReadMobileGestaltUDID();
    if (mg.length > 0) {
        return MDFormatCanonicalUUIDFromSeed([NSString stringWithFormat:@"%@:%@", MD_OBF_STR("MINHDUC-MG-V1"), [mg uppercaseString]]);
    }
    return nil;
}

#pragma mark - Encrypted Keychain & Unsandboxed Anchor Storage

static NSData *MDKeychainReadData(NSString *account) {
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: MD_OBF_STR("com.tranminhduc.ff.license"),
        (__bridge id)kSecAttrAccount: account,
        (__bridge id)kSecReturnData: @YES,
        (__bridge id)kSecMatchLimit: (__bridge id)kSecMatchLimitOne,
    };
    CFTypeRef result = NULL;
    OSStatus st = SecItemCopyMatching((__bridge CFDictionaryRef)query, &result);
    if (st != errSecSuccess || !result) {
        if (result) CFRelease(result);
        return nil;
    }
    return (__bridge_transfer NSData *)result;
}

static void MDKeychainWriteData(NSString *account, NSData * _Nullable data) {
    NSDictionary *query = @{
        (__bridge id)kSecClass: (__bridge id)kSecClassGenericPassword,
        (__bridge id)kSecAttrService: MD_OBF_STR("com.tranminhduc.ff.license"),
        (__bridge id)kSecAttrAccount: account,
    };
    if (!data.length) {
        SecItemDelete((__bridge CFDictionaryRef)query);
        return;
    }
    NSDictionary *attrs = @{
        (__bridge id)kSecValueData: data,
        (__bridge id)kSecAttrAccessible: (__bridge id)kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
    };
    OSStatus st = SecItemUpdate((__bridge CFDictionaryRef)query, (__bridge CFDictionaryRef)attrs);
    if (st == errSecItemNotFound) {
        NSMutableDictionary *add = [query mutableCopy];
        [add addEntriesFromDictionary:attrs];
        SecItemAdd((__bridge CFDictionaryRef)add, NULL);
    }
}

static NSString *MDReadAnchorString(NSData *raw, NSString *seed) {
    if (!raw.length) return nil;
    // Try encrypted v2 blob first
    NSData *dec = MDShieldDecryptLocalBlob(raw, seed);
    if (dec.length > 0) {
        NSString *s = [[NSString alloc] initWithData:dec encoding:NSUTF8StringEncoding];
        return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    }
    // Backwards-compatible fallback for plain UUID
    NSString *plain = [[NSString alloc] initWithData:raw encoding:NSUTF8StringEncoding];
    return [plain stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}

static NSString *MDAnchorPlistPath(void) {
    return MD_OBF_STR("/var/mobile/Library/Preferences/.com.tranminhduc.ff.hwid.plist");
}

static NSString *MDAnchorRawPath(void) {
    return MD_OBF_STR("/var/mobile/Documents/.mindo_hwid");
}

static NSDictionary *MDReadAnchorDict(void) {
    NSDictionary *d = [NSDictionary dictionaryWithContentsOfFile:MDAnchorPlistPath()];
    return [d isKindOfClass:[NSDictionary class]] ? d : nil;
}

static void MDWriteAnchorField(NSString *key, id _Nullable value) {
    NSMutableDictionary *d = [MDReadAnchorDict() mutableCopy] ?: [NSMutableDictionary dictionary];
    if (value) {
        d[key] = value;
    } else {
        [d removeObjectForKey:key];
    }
    NSString *path = MDAnchorPlistPath();
    NSString *dir = [path stringByDeletingLastPathComponent];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    [d writeToFile:path atomically:YES];
}

static void MDWriteAllUUIDAnchors(NSString *uuid) {
    if (!MDIsValidUUIDString(uuid)) return;
    NSString *uuidSeed = MD_OBF_STR("MD-ANCHOR-UUID-V2");
    NSData *plain = [uuid dataUsingEncoding:NSUTF8StringEncoding];
    NSData *enc = MDShieldEncryptLocalBlob(plain, uuidSeed);
    if (!enc.length) return;

    NSString *kcAcct = MD_OBF_STR("persistent_device_uuid_v2");
    NSString *existingKc = MDReadAnchorString(MDKeychainReadData(kcAcct), uuidSeed);
    if (![existingKc isEqualToString:uuid]) {
        MDKeychainWriteData(kcAcct, enc);
    }

    NSString *fieldKey = MD_OBF_STR("d_blob");
    NSDictionary *d = MDReadAnchorDict();
    NSString *existingPlist = [d[fieldKey] isKindOfClass:[NSData class]] ? MDReadAnchorString(d[fieldKey], uuidSeed) : nil;
    if (![existingPlist isEqualToString:uuid]) {
        MDWriteAnchorField(fieldKey, enc);
    }

    NSString *rawPath = MDAnchorRawPath();
    NSData *rawData = [NSData dataWithContentsOfFile:rawPath];
    NSString *existingRaw = MDReadAnchorString(rawData, uuidSeed);
    if (![existingRaw isEqualToString:uuid]) {
        [enc writeToFile:rawPath atomically:YES];
    }

    NSString *prefKey = MD_OBF_STR("MD_DeviceBlob_v2");
    id curPref = AppSettingsObjectForKey(prefKey);
    NSString *existingPref = [curPref isKindOfClass:[NSData class]] ? MDReadAnchorString(curPref, uuidSeed) : nil;
    if (![existingPref isEqualToString:uuid]) {
        AppSettingsSetObject(prefKey, enc);
        ESPPrefsSync();
    }
}

#pragma mark - Public API

NSString *MDGetPersistentDeviceUUID(void) {
    static NSString *sCachedUUID = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSString *uuidSeed = MD_OBF_STR("MD-ANCHOR-UUID-V2");

        // 1. Immutable hardware identity (IOKit / MobileGestalt)
        NSString *resolved = MDComputeHardwareDeviceUUID();

        // 2. Encrypted Keychain anchor (survives app delete & reinstall)
        if (!MDIsValidUUIDString(resolved)) {
            NSString *s = MDReadAnchorString(MDKeychainReadData(MD_OBF_STR("persistent_device_uuid_v2")), uuidSeed);
            if (!MDIsValidUUIDString(s)) {
                s = MDReadAnchorString(MDKeychainReadData(MD_OBF_STR("persistent_device_uuid_v1")), uuidSeed);
            }
            resolved = [s uppercaseString];
        }

        // 3. Encrypted unsandboxed dotfiles outside container
        if (!MDIsValidUUIDString(resolved)) {
            NSDictionary *d = MDReadAnchorDict();
            id v = d[MD_OBF_STR("d_blob")];
            if ([v isKindOfClass:[NSData class]]) {
                resolved = [MDReadAnchorString(v, uuidSeed) uppercaseString];
            }
        }
        if (!MDIsValidUUIDString(resolved)) {
            NSData *raw = [NSData dataWithContentsOfFile:MDAnchorRawPath()];
            resolved = [MDReadAnchorString(raw, uuidSeed) uppercaseString];
        }

        // 4. ESPPrefs fallback
        if (!MDIsValidUUIDString(resolved)) {
            id prefVal = AppSettingsObjectForKey(MD_OBF_STR("MD_DeviceBlob_v2"));
            if ([prefVal isKindOfClass:[NSData class]]) {
                resolved = [MDReadAnchorString(prefVal, uuidSeed) uppercaseString];
            }
        }

        // 5. Generate once and anchor everywhere
        if (!MDIsValidUUIDString(resolved)) {
            resolved = [[[NSUUID UUID] UUIDString] uppercaseString];
        }

        sCachedUUID = resolved;
        MDWriteAllUUIDAnchors(sCachedUUID);
    });
    return sCachedUUID;
}

NSString *MDLoadPersistedLicenseKey(void) {
    // Saved key is encrypted using this device's persistent UUID so copying
    // plist files to another device cannot decrypt or clone the saved key.
    NSString *deviceSeed = MDGetPersistentDeviceUUID();
    NSString *k = nil;

    NSData *kc = MDKeychainReadData(MD_OBF_STR("saved_license_key_v2"));
    if (kc.length > 0) {
        NSData *dec = MDShieldDecryptLocalBlob(kc, deviceSeed);
        if (dec.length > 0) k = [[NSString alloc] initWithData:dec encoding:NSUTF8StringEncoding];
    }
    if (k.length == 0) {
        id v = MDReadAnchorDict()[MD_OBF_STR("k_blob")];
        if ([v isKindOfClass:[NSData class]]) {
            NSData *dec = MDShieldDecryptLocalBlob(v, deviceSeed);
            if (dec.length > 0) k = [[NSString alloc] initWithData:dec encoding:NSUTF8StringEncoding];
        }
    }
    if (k.length == 0) {
        id p = AppSettingsObjectForKey(MD_OBF_STR("MD_KeyBlob_v2"));
        if ([p isKindOfClass:[NSData class]]) {
            NSData *dec = MDShieldDecryptLocalBlob(p, deviceSeed);
            if (dec.length > 0) k = [[NSString alloc] initWithData:dec encoding:NSUTF8StringEncoding];
        }
    }

    k = [[k stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] uppercaseString];
    return k.length > 0 ? k : nil;
}

void MDSavePersistedLicenseKey(NSString *key) {
    NSString *deviceSeed = MDGetPersistentDeviceUUID();
    NSString *clean = [[key stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] uppercaseString];

    NSString *kcAcct = MD_OBF_STR("saved_license_key_v2");
    NSString *plistField = MD_OBF_STR("k_blob");
    NSString *prefKey = MD_OBF_STR("MD_KeyBlob_v2");

    if (clean.length == 0) {
        MDKeychainWriteData(kcAcct, nil);
        MDWriteAnchorField(plistField, nil);
        AppSettingsRemoveKeys(@[ prefKey ]);
        ESPPrefsSync();
        return;
    }

    NSData *enc = MDShieldEncryptLocalBlob([clean dataUsingEncoding:NSUTF8StringEncoding], deviceSeed);
    if (!enc.length) return;

    MDKeychainWriteData(kcAcct, enc);
    MDWriteAnchorField(plistField, enc);
    AppSettingsSetObject(prefKey, enc);
    ESPPrefsSync();
}
