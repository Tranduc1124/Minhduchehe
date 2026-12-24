#import <Foundation/Foundation.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MD_HIDDEN __attribute__((visibility("hidden")))

/// Returns a deterministic, persistent device UUID that survives deleting and
/// reinstalling the app (anchored via Hardware IOKit/MobileGestalt + iOS
/// Keychain + unsandboxed persistent storage + ESPPrefs).
MD_HIDDEN NSString * _Nonnull MDGetPersistentDeviceUUID(void);

/// Persists / reads the last activated license key across app reinstalls.
MD_HIDDEN NSString * _Nullable MDLoadPersistedLicenseKey(void);
MD_HIDDEN void MDSavePersistedLicenseKey(NSString * _Nullable key);

#ifdef __cplusplus
}
#endif
