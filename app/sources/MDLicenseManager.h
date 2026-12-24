#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString * const MDLicenseDidChangeNotification;

@interface MDLicenseManager : NSObject

+ (instancetype)shared;

@property (nonatomic, readonly) BOOL isAuthorized;
@property (nonatomic, copy, readonly) NSString *deviceUUID;
@property (nonatomic, copy, readonly, nullable) NSString *currentKey;
@property (nonatomic, copy, readonly, nullable) NSString *lastErrorCode;
@property (nonatomic, copy, readonly, nullable) NSString *lastMessage;
@property (nonatomic, copy, readonly, nullable) NSString *keyNote;
@property (nonatomic, readonly) NSTimeInterval expiresAtTimestamp;
@property (nonatomic, readonly) BOOL isLifetime;
@property (nonatomic, readonly) NSInteger maxDevices;
@property (nonatomic, readonly) NSInteger boundDevices;

- (NSString *)remainingDisplayString;
- (NSString *)maskedCurrentKey;

/// Verifies the persisted key against https://mindo.tphat.store/api.php.
- (void)verifySavedKeyWithCompletion:(void (^)(BOOL ok, NSString *code, NSString *message))completion;

/// Activates / binds an arbitrary key entered by the user to the persistent device UUID.
- (void)activateKey:(NSString *)key
         completion:(void (^)(BOOL ok, NSString *code, NSString *message))completion;

/// Clears stored license state (used when switching keys or when revoked/banned).
- (void)clearAuthorizationAndKeepSavedKey:(BOOL)keepSavedKey;

/// Starts periodic live server checks while the app runs. If the key becomes
/// banned, deleted, expired, or unbound on the server, invokes `onRevoked`.
- (void)startPeriodicCheckWithRevokedHandler:(void (^)(NSString *reason))onRevoked;
- (void)stopPeriodicCheck;

@end

NS_ASSUME_NONNULL_END
