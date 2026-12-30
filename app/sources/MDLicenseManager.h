#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

extern NSString * const MDLicenseDidChangeNotification;

@interface MDLicenseManager : NSObject

+ (instancetype)shared;

@property (nonatomic, readonly) BOOL isAuthorized;
@property (nonatomic, copy, readonly, nullable) NSString *currentKey;
@property (nonatomic, assign, readonly) BOOL isLifetime;
@property (nonatomic, assign, readonly) NSInteger maxDevices;

- (NSString *)remainingDisplayString;
- (NSString *)maskedCurrentKey;
- (void)refreshMetadataFromSDK;

/// Configures package token, binds host function watches, and runs SDK gate.
- (void)startWithAuthorizedHandler:(nullable void (^)(void))onAuthorized
                    revokedHandler:(nullable void (^)(NSString *reason))onRevoked;

- (void)clearAuthorizationState;

@end

NS_ASSUME_NONNULL_END
