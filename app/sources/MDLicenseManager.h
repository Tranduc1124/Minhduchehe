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
@property (nonatomic, readonly) BOOL isLifetime;
@property (nonatomic, readonly) NSInteger maxDevices;

- (NSString *)remainingDisplayString;
- (NSString *)maskedCurrentKey;
- (void)refreshMetadataFromSDK;

/// Configures package token, binds host function watches, and runs authorization gate.
- (void)startWithAuthorizedHandler:(void (^)(void))onAuthorized
                    revokedHandler:(void (^)(NSString *reason))onRevoked;

/// Triggers or re-checks authorization flow via the SDK gate.
- (void)verifySavedKeyWithCompletion:(void (^)(BOOL ok, NSString *code, NSString *message))completion;

/// Confirms/activates a license key against the SDK backend.
- (void)activateKey:(NSString *)key
         completion:(void (^)(BOOL ok, NSString *code, NSString *message))completion;

/// Clears local lease state when switching keys or when revoked.
- (void)clearAuthorizationAndKeepSavedKey:(BOOL)keepSavedKey;

@end

NS_ASSUME_NONNULL_END
