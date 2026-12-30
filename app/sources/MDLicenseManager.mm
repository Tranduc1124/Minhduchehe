#define APICLIENT_NO_AUTO_SETUP 1
#import "MDLicenseManager.h"
#import "MDShield.h"
#import "MDLog.h"
#import "APIClient.h"

#import <UIKit/UIKit.h>

NSString * const MDLicenseDidChangeNotification = @"md.ev.lc";

@interface MDLicenseManager ()
@property (nonatomic, copy, nullable) NSString *currentKey;
@property (nonatomic, copy, nullable) NSString *remainingCached;
@property (nonatomic, assign) BOOL isLifetime;
@property (nonatomic, assign) NSInteger maxDevices;
@property (nonatomic, assign) BOOL sdkConfigured;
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

- (void)ensureConfigured {
    MDShieldEnforceIntegrityOrTerminate(0x1001u);
    if (_sdkConfigured) return;
    _sdkConfigured = YES;

    setTokenC(TS_OBF_STR("pkg_h6d4Qu0vN0xRW9uhxonKGPFqzwjbSuAR"));

    MDShieldProtectHostFunc((const void *)&MDShieldEnvironmentIntegrityOK);
    MDShieldProtectHostFunc((const void *)&MDShieldEnforceIntegrityOrTerminate);
    MDShieldProtectHostFunc((const void *)&MDShieldVerifyLive);
    MDShieldProtectHostFunc((const void *)&MDShieldVerifyRenderTick);
    MDShieldProtectHostFunc((const void *)&MDShieldSyncWithSDK);

    MDShieldProtectHostMethod(self.class, @selector(ensureConfigured));
    MDShieldProtectHostMethod(self.class, @selector(isAuthorized));
    MDShieldProtectHostMethod(self.class, @selector(refreshMetadataFromSDK));
    MDShieldProtectHostMethod(self.class, @selector(clearAuthorizationState));
    MDShieldProtectHostMethod(self.class, @selector(startWithAuthorizedHandler:revokedHandler:));

    // Note: application:didFinishLaunchingWithOptions: and openURL: delegates are
    // intentionally wrapped by TserverCallbackBridgePrepare() at runtime, so we
    // watch non-wrapped lifecycle and UI transition entrypoints here.
    Class appDelCls = NSClassFromString(MD_OBF_STR("MainApplicationDelegate"));
    if (appDelCls) {
        MDShieldProtectHostMethod(appDelCls, NSSelectorFromString(MD_OBF_STR("applicationDidBecomeActive:")));
        MDShieldProtectHostMethod(appDelCls, NSSelectorFromString(MD_OBF_STR("showMainTabsAnimated:")));
        MDShieldProtectHostMethod(appDelCls, NSSelectorFromString(MD_OBF_STR("showGateBackdrop")));
        MDShieldProtectHostMethod(appDelCls, NSSelectorFromString(MD_OBF_STR("buildMainTabController")));
    }
    Class gvcCls = NSClassFromString(MD_OBF_STR("GameViewController"));
    if (gvcCls) {
        MDShieldProtectHostMethod(gvcCls, NSSelectorFromString(MD_OBF_STR("actionTapped")));
        MDShieldProtectHostMethod(gvcCls, NSSelectorFromString(MD_OBF_STR("presentBootLogAndStart")));
        MDShieldProtectHostMethod(gvcCls, NSSelectorFromString(MD_OBF_STR("startHUDForRequest:")));
    }
    Class espCls = NSClassFromString(MD_OBF_STR("ESP_View"));
    if (espCls) {
        MDShieldProtectHostMethod(espCls, NSSelectorFromString(MD_OBF_STR("updateFrame")));
        MDShieldProtectHostMethod(espCls, NSSelectorFromString(MD_OBF_STR("renderESPWithBuffers:viewWidth:viewHeight:matrixVpWidth:matrixVpHeight:screenCenter:")));
    }
    Class aimCls = NSClassFromString(MD_OBF_STR("ESPAimViewController"));
    if (aimCls) {
        MDShieldProtectHostMethod(aimCls, NSSelectorFromString(MD_OBF_STR("toggleChangedForKey:isOn:")));
    }
    Class setCls = NSClassFromString(MD_OBF_STR("SettingsViewController"));
    if (setCls) {
        MDShieldProtectHostMethod(setCls, NSSelectorFromString(MD_OBF_STR("stopESP")));
    }
    Class loCls = NSClassFromString(MD_OBF_STR("LaunchOptionsViewController"));
    if (loCls) {
        MDShieldProtectHostMethod(loCls, NSSelectorFromString(MD_OBF_STR("switchChanged:")));
    }
    Class mmCls = NSClassFromString(MD_OBF_STR("ModMenuViewController"));
    if (mmCls) {
        MDShieldProtectHostMethod(mmCls, NSSelectorFromString(MD_OBF_STR("viewDidLoad")));
        MDShieldProtectHostMethod(mmCls, NSSelectorFromString(MD_OBF_STR("switchChanged:")));
    }
    Class tsPinCls = NSClassFromString(MD_OBF_STR("TserverPinning"));
    if (tsPinCls) {
        MDShieldProtectHostMethod(tsPinCls, NSSelectorFromString(MD_OBF_STR("URLSession:didReceiveChallenge:completionHandler:")));
    }
    Class tsAuthCls = NSClassFromString(MD_OBF_STR("TserverAuth"));
    if (tsAuthCls) {
        MDShieldProtectHostMethod(tsAuthCls, NSSelectorFromString(MD_OBF_STR("activateKey:sessionToken:completion:")));
        MDShieldProtectHostMethod(tsAuthCls, NSSelectorFromString(MD_OBF_STR("bootstrapWithCompletion:")));
        MDShieldProtectHostMethod(tsAuthCls, NSSelectorFromString(MD_OBF_STR("verifyWithCompletion:")));
    }
    Class tsCryptoCls = NSClassFromString(MD_OBF_STR("TserverCrypto"));
    if (tsCryptoCls) {
        MDShieldProtectHostMethod(tsCryptoCls, NSSelectorFromString(MD_OBF_STR("verifyResponse:apiSecret:requiredSignatureScope:")));
        MDShieldProtectHostMethod(tsCryptoCls, NSSelectorFromString(MD_OBF_STR("decryptTransportEnvelopeV3:rawKey:sessionId:direction:method:path:nonce:statusCode:")));
    }
    Class tsGateCls = NSClassFromString(MD_OBF_STR("TserverGateUI"));
    if (tsGateCls) {
        MDShieldProtectHostMethod(tsGateCls, NSSelectorFromString(MD_OBF_STR("completeValidResult:")));
        MDShieldProtectHostMethod(tsGateCls, NSSelectorFromString(MD_OBF_STR("isValidStatus:")));
    }
    Class tsFridaCls = NSClassFromString(MD_OBF_STR("TserverFridaGuard"));
    if (tsFridaCls) {
        MDShieldProtectHostMethod(tsFridaCls, NSSelectorFromString(MD_OBF_STR("enforceAndTerminateIfPresent")));
    }
    MDShieldMarkObjCWatchesArmed();
}

- (BOOL)isAuthorized {
    return MDShieldInlineGateCheck() && MDShieldVerifyLive(0x1002u);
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

    _currentKey = k.length > 0 ? k : MD_OBF_STR("VALID");
    _remainingCached = rem.length > 0 ? rem : MD_OBF_STR("Đã kích hoạt");
    _isLifetime = [[life lowercaseString] isEqualToString:MD_OBF_STR("true")];
    _maxDevices = maxDev.integerValue;

    [[NSNotificationCenter defaultCenter] postNotificationName:MDLicenseDidChangeNotification object:self];
}

- (NSString *)remainingDisplayString {
    if (!self.isAuthorized) return MD_OBF_STR("Chưa kích hoạt");
    if (_remainingCached.length > 0) return _remainingCached;
    NSString *live = APIClientRenderTemplate(MD_OBF_STR("%tserver_timekeyt%"));
    if (live.length > 0) return live;
    return _isLifetime ? MD_OBF_STR("Vĩnh viễn") : MD_OBF_STR("Đang hoạt động");
}

- (NSString *)maskedCurrentKey {
    if (_currentKey.length == 0) return MD_OBF_STR("Chưa có Key");
    if (_currentKey.length <= 10 || [_currentKey containsString:@"*"]) return _currentKey;
    NSString *head = [_currentKey substringToIndex:6];
    NSString *tail = [_currentKey substringFromIndex:_currentKey.length - 4];
    return [NSString stringWithFormat:@"%@...%@", head, tail];
}

- (void)clearAuthorizationState {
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
    if (onAuthorized) _pendingAuthBlock = [onAuthorized copy];
    if (onRevoked) _pendingRevokeBlock = [onRevoked copy];

    __weak __typeof(self) weakSelf = self;
    APIClientStartAuthorizationWithEvents(^{
        APIClientPerformAuthorized(MD_OBF_STR("paid"), ^{
            __strong __typeof(weakSelf) self = weakSelf;
            if (!self) return;
            if (MDShieldSyncWithSDK()) {
                [self refreshMetadataFromSDK];
                [MDLog appendLine:[NSString stringWithFormat:MD_OBF_STR("OK Session active (%@)."), [self remainingDisplayString]]];
                if (self.pendingAuthBlock) self.pendingAuthBlock();
            }
        }, ^{
            MDShieldInvalidateLease();
        });
    }, ^{
        __strong __typeof(weakSelf) self = weakSelf;
        if (!self) return;
        [self clearAuthorizationState];
        if (self.pendingRevokeBlock) self.pendingRevokeBlock(MD_OBF_STR("Key đã hết hạn hoặc bị thu hồi."));
    }, ^(NSDictionary *result) {
        NSString *status = [result[MD_OBF_STR("status")] isKindOfClass:[NSString class]] ? result[MD_OBF_STR("status")] : @"";
        NSString *errCode = [result[MD_OBF_STR("errorCode")] isKindOfClass:[NSString class]] ? result[MD_OBF_STR("errorCode")] : @"";
        if ([status isEqualToString:MD_OBF_STR("UNSAFE_ENVIRONMENT")] && [errCode isEqualToString:MD_OBF_STR("tamper_detected")]) {
            MDShieldEnforceIntegrityOrTerminate(0x1003u);
        }
    });
}

@end
