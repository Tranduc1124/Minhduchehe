#define APICLIENT_NO_AUTO_SETUP 1
#import "MDLicenseManager.h"
#import "MDDeviceUUID.h"
#import "MDShield.h"
#import "MDLog.h"
#import "APIClient.h"

#import <UIKit/UIKit.h>

NSString * const MDLicenseDidChangeNotification = @"MDLicenseDidChangeNotification";

@interface MDLicenseManager ()
@property (nonatomic, copy) NSString *deviceUUID;
@property (nonatomic, copy, nullable) NSString *currentKey;
@property (nonatomic, copy, nullable) NSString *lastErrorCode;
@property (nonatomic, copy, nullable) NSString *lastMessage;
@property (nonatomic, copy, nullable) NSString *remainingCached;
@property (nonatomic, assign) BOOL isLifetime;
@property (nonatomic, assign) NSInteger maxDevices;
@property (nonatomic, assign) BOOL sdkConfigured;
@property (nonatomic, assign) BOOL authStarted;
@property (nonatomic, copy, nullable) void (^pendingAuthBlock)(void);
@property (nonatomic, copy, nullable) void (^pendingRevokeBlock)(NSString *reason);
@end

@implementation MDLicenseManager

+ (instancetype)shared {
    static MDLicenseManager *sInst = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        sInst = [[MDLicenseManager alloc] init];
    });
    return sInst;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _deviceUUID = MDGetPersistentDeviceUUID();
        _maxDevices = 0;
    }
    return self;
}

- (void)ensureConfigured {
    MDShieldEnforceIntegrityOrTerminate("lic_cfg");
    if (_sdkConfigured) return;
    _sdkConfigured = YES;

    setTokenC(TS_OBF_STR("pkg_h6d4Qu0vN0xRW9uhxonKGPFqzwjbSuAR"));

    APIClientProtectHostFunction((const void *)&MDShieldEnvironmentIntegrityOK);
    APIClientProtectHostFunction((const void *)&MDShieldVerifyLive);
    APIClientProtectHostFunction((const void *)&MDShieldVerifyRenderTick);
    APIClientProtectHostFunction((const void *)&MDShieldSyncWithSDK);
    APIClientProtectHostMethod(self.class, @selector(isAuthorized));
    APIClientProtectHostMethod(self.class, @selector(activateKey:completion:));
}

- (BOOL)isAuthorized {
    return MDShieldVerifyLive("license_manager_auth");
}

- (void)refreshMetadataFromSDK {
    if (!APIClientValidConfirmed() || !APIClientPerformAuthorized(MD_OBF_STR("paid"), nil, nil)) {
        _currentKey = nil;
        _remainingCached = nil;
        _isLifetime = NO;
        _maxDevices = 0;
        [[NSNotificationCenter defaultCenter] postNotificationName:MDLicenseDidChangeNotification object:self];
        return;
    }

    NSString *k = APIClientRenderTemplate(MD_OBF_STR("%tserver_key%"));
    NSString *rem = APIClientRenderTemplate(MD_OBF_STR("%tserver_timekeyt%"));
    NSString *life = APIClientRenderTemplate(MD_OBF_STR("%tserver_is_lifetime%"));
    NSString *maxDev = APIClientRenderTemplate(MD_OBF_STR("%tserver_max_devices%"));

    _currentKey = k.length > 0 ? k : @"VALID";
    _remainingCached = rem.length > 0 ? rem : @"Đã kích hoạt";
    _isLifetime = [[life lowercaseString] isEqualToString:@"true"];
    _maxDevices = maxDev.integerValue;

    [[NSNotificationCenter defaultCenter] postNotificationName:MDLicenseDidChangeNotification object:self];
}

- (NSString *)remainingDisplayString {
    if (!self.isAuthorized) return @"Chưa kích hoạt";
    if (_remainingCached.length > 0) return _remainingCached;
    NSString *live = APIClientRenderTemplate(MD_OBF_STR("%tserver_timekeyt%"));
    if (live.length > 0) return live;
    return _isLifetime ? @"Vĩnh viễn" : @"Đang hoạt động";
}

- (NSString *)maskedCurrentKey {
    if (_currentKey.length == 0) return @"Chưa có Key";
    if (_currentKey.length <= 10 || [_currentKey containsString:@"*"]) return _currentKey;
    NSString *head = [_currentKey substringToIndex:6];
    NSString *tail = [_currentKey substringFromIndex:_currentKey.length - 4];
    return [NSString stringWithFormat:@"%@...%@", head, tail];
}

- (void)clearAuthorizationAndKeepSavedKey:(BOOL)keepSavedKey {
    (void)keepSavedKey;
    MDShieldInvalidateLease();
    _currentKey = nil;
    _remainingCached = nil;
    _isLifetime = NO;
    _maxDevices = 0;
    [[NSNotificationCenter defaultCenter] postNotificationName:MDLicenseDidChangeNotification object:self];
}

- (void)startWithAuthorizedHandler:(void (^)(void))onAuthorized
                    revokedHandler:(void (^)(NSString *reason))onRevoked {
    [self ensureConfigured];
    _pendingAuthBlock = [onAuthorized copy];
    _pendingRevokeBlock = [onRevoked copy];

    __weak __typeof(self) weakSelf = self;
    APIClientStartAuthorizationWithEvents(^{
        APIClientPerformAuthorized(MD_OBF_STR("paid"), ^{
            __strong __typeof(weakSelf) self = weakSelf;
            if (!self) return;
            if (MDShieldSyncWithSDK()) {
                [self refreshMetadataFromSDK];
                [MDLog appendLine:[NSString stringWithFormat:@"OK License verified (%@).", [self remainingDisplayString]]];
                if (self.pendingAuthBlock) self.pendingAuthBlock();
            }
        }, ^{
            MDShieldInvalidateLease();
        });
    }, ^{
        __strong __typeof(weakSelf) self = weakSelf;
        if (!self) return;
        [self clearAuthorizationAndKeepSavedKey:NO];
        if (self.pendingRevokeBlock) self.pendingRevokeBlock(@"Key đã hết hạn hoặc bị thu hồi.");
    }, ^(NSDictionary *result) {
        __strong __typeof(weakSelf) self = weakSelf;
        if (!self) return;
        NSString *status = [result[@"status"] isKindOfClass:[NSString class]] ? result[@"status"] : @"";
        NSString *errCode = [result[@"errorCode"] isKindOfClass:[NSString class]] ? result[@"errorCode"] : @"";
        self.lastErrorCode = status;
        self.lastMessage = [result[@"message"] isKindOfClass:[NSString class]] ? result[@"message"] : nil;
        if ([status isEqualToString:@"UNSAFE_ENVIRONMENT"] && [errCode isEqualToString:@"tamper_detected"]) {
            MDShieldEnforceIntegrityOrTerminate("sdk_terminal_tamper");
        }
    });
    _authStarted = YES;
}

- (void)verifySavedKeyWithCompletion:(void (^)(BOOL ok, NSString *code, NSString *message))completion {
    [self ensureConfigured];
    if (self.isAuthorized) {
        [self refreshMetadataFromSDK];
        if (completion) completion(YES, @"OK", @"Đã xác thực.");
        return;
    }
    if (completion) {
        completion(NO, _lastErrorCode ?: @"NEED_KEY", _lastMessage ?: @"Vui lòng xác thực trên cổng bản quyền.");
    }
}

- (void)activateKey:(NSString *)key completion:(void (^)(BOOL ok, NSString *code, NSString *message))completion {
    [self ensureConfigured];
    NSString *clean = [[key stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] uppercaseString];
    if (clean.length < 4) {
        if (completion) completion(NO, @"INVALID_KEY_FORMAT", @"Vui lòng nhập Key hợp lệ.");
        return;
    }

    __weak __typeof(self) weakSelf = self;
    APIClientConfirmKey(clean, ^(NSDictionary *result) {
        __strong __typeof(weakSelf) self = weakSelf;
        if (!self) return;
        APIClientPerformAuthorized(MD_OBF_STR("paid"), ^{
            if (MDShieldSyncWithSDK()) {
                [self refreshMetadataFromSDK];
                NSString *msg = [result[@"message"] isKindOfClass:[NSString class]] ? result[@"message"] : @"Kích hoạt thành công.";
                self.lastErrorCode = @"VALID";
                self.lastMessage = msg;
                if (completion) completion(YES, @"VALID", msg);
            } else {
                if (completion) completion(NO, @"TAMPER_DETECTED", @"Lỗi toàn vẹn ứng dụng.");
            }
        }, ^{
            if (completion) completion(NO, @"AUTHORIZATION_LEASE_INVALID", @"Lease không hợp lệ.");
        });
    }, ^(NSDictionary *result) {
        __strong __typeof(weakSelf) self = weakSelf;
        if (!self) return;
        NSString *code = [result[@"status"] isKindOfClass:[NSString class]] ? result[@"status"] : @"SERVER_ERROR";
        NSString *msg = [result[@"message"] isKindOfClass:[NSString class]] ? result[@"message"] : @"Kích hoạt Key thất bại.";
        self.lastErrorCode = code;
        self.lastMessage = msg;
        if (completion) completion(NO, code, msg);
    });
}

@end
