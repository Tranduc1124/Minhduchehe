#define APICLIENT_NO_AUTO_SETUP 1
#import "MDLicenseManager.h"
#import "MDShield.h"
#import "MDLog.h"
#import "MDTheme.h"
#import "APIClient.h"

#import <UIKit/UIKit.h>

NSString * const MDLicenseDidChangeNotification = @"md.ev.lc";

__attribute__((constructor(113)))
static void MDLicenseSecondaryGateCheck(void) {
    APIClientRequireSealedCore();
    if (!MDShieldOpcodeClean((const void *)&MDShieldVerifyLive) ||
        !MDShieldOpcodeClean((const void *)&MDShieldEnforceIntegrityOrTerminate) ||
        !MDShieldOpcodeClean((const void *)&APIClientValidConfirmed) ||
        !MDShieldOpcodeClean((const void *)&APIClientIsValid) ||
        !MDShieldOpcodeClean((const void *)&APIClientPerformAuthorized) ||
        !MDShieldOpcodeClean((const void *)&APIClientContentKey)) {
        MD_INLINE_TERMINATE();
    }
}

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

    APIClientRequireSealedCore();
    APIClientSetRequiredKeyFormat(MD_OBF_STR("MINDZE,VANHUMINDZE,MINHDUC"), 3u, 4u);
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
    MDShieldProtectHostMethod(self.class, @selector(maskedCurrentKey));
    MDShieldProtectHostMethod(self.class, @selector(remainingDisplayString));
    MDShieldProtectHostMethod(self.class, @selector(startWithAuthorizedHandler:revokedHandler:));

    // Note: application:didFinishLaunchingWithOptions: and openURL: delegates are
    // intentionally wrapped by TserverCallbackBridgePrepare() at runtime, so we
    // watch non-wrapped lifecycle and UI transition entrypoints here.
    // Obfuscated ObjC method integrity watches (app + Tserver SDK)
    // Obfuscated ObjC method integrity watches (app + Tserver SDK)
    Class appDelCls = NSClassFromString(MD_OBF_STR("_0x9199375"));
    if (appDelCls) {
        MDShieldProtectHostMethod(appDelCls, NSSelectorFromString(MD_OBF_STR("applicationDidBecomeActive:")));
        MDShieldProtectHostMethod(appDelCls, NSSelectorFromString(MD_OBF_STR("_0x9284038:")));
        MDShieldProtectHostMethod(appDelCls, NSSelectorFromString(MD_OBF_STR("_0x92ca523")));
        MDShieldProtectHostMethod(appDelCls, NSSelectorFromString(MD_OBF_STR("_0x9228eba")));
    }
    Class gvcCls = NSClassFromString(MD_OBF_STR("_0x91065d9"));
    if (gvcCls) {
        MDShieldProtectHostMethod(gvcCls, NSSelectorFromString(MD_OBF_STR("viewWillAppear:")));
        MDShieldProtectHostMethod(gvcCls, NSSelectorFromString(MD_OBF_STR("_0x92c4c4c")));
        MDShieldProtectHostMethod(gvcCls, NSSelectorFromString(MD_OBF_STR("_0x92595c8")));
        MDShieldProtectHostMethod(gvcCls, NSSelectorFromString(MD_OBF_STR("_0x926761a:")));
    }
    Class espCls = NSClassFromString(MD_OBF_STR("_0x91ced25"));
    if (espCls) {
        MDShieldProtectHostMethod(espCls, NSSelectorFromString(MD_OBF_STR("_0x922cb23")));
        MDShieldProtectHostMethod(espCls, NSSelectorFromString(MD_OBF_STR("_0x9298822:viewWidth:viewHeight:matrixVpWidth:matrixVpHeight:screenCenter:")));
    }
    Class aimCls = NSClassFromString(MD_OBF_STR("_0x9182cb3"));
    if (aimCls) {
        MDShieldProtectHostMethod(aimCls, NSSelectorFromString(MD_OBF_STR("_0x922af3d:isOn:")));
    }
    Class setCls = NSClassFromString(MD_OBF_STR("_0x91cbccc"));
    if (setCls) {
        MDShieldProtectHostMethod(setCls, NSSelectorFromString(MD_OBF_STR("viewWillAppear:")));
        MDShieldProtectHostMethod(setCls, NSSelectorFromString(MD_OBF_STR("_0x92f70b6")));
        MDShieldProtectHostMethod(setCls, NSSelectorFromString(MD_OBF_STR("contact")));
    }
    Class loCls = NSClassFromString(MD_OBF_STR("_0x919bbae"));
    if (loCls) {
        MDShieldProtectHostMethod(loCls, NSSelectorFromString(MD_OBF_STR("_0x927333b:")));
    }
    Class mmCls = NSClassFromString(MD_OBF_STR("_0x91672de"));
    if (mmCls) {
        MDShieldProtectHostMethod(mmCls, NSSelectorFromString(MD_OBF_STR("viewDidLoad")));
        MDShieldProtectHostMethod(mmCls, NSSelectorFromString(MD_OBF_STR("_0x927333b:")));
    }
    Class tsPinCls = NSClassFromString(MD_OBF_STR("_0x81eac0b"));
    if (tsPinCls) {
        MDShieldProtectHostMethod(tsPinCls, NSSelectorFromString(MD_OBF_STR("URLSession:didReceiveChallenge:completionHandler:")));
    }
    Class tsAuthCls = NSClassFromString(MD_OBF_STR("_0x81421db"));
    if (tsAuthCls) {
        MDShieldProtectHostMethod(tsAuthCls, NSSelectorFromString(MD_OBF_STR("_0x826609f:sessionToken:completion:")));
        MDShieldProtectHostMethod(tsAuthCls, NSSelectorFromString(MD_OBF_STR("_0x82e3f54:")));
        MDShieldProtectHostMethod(tsAuthCls, NSSelectorFromString(MD_OBF_STR("_0x82b67b7:")));
    }
    Class tsCryptoCls = NSClassFromString(MD_OBF_STR("_0x81ba741"));
    if (tsCryptoCls) {
        MDShieldProtectHostMethod(tsCryptoCls, NSSelectorFromString(MD_OBF_STR("_0x8230bcd:_0x82c27f3:_0x829d79d:")));
        MDShieldProtectHostMethod(tsCryptoCls, NSSelectorFromString(MD_OBF_STR("_0x82f3ca4:rawKey:sessionId:direction:method:path:nonce:statusCode:")));
    }
    Class tsGateCls = NSClassFromString(MD_OBF_STR("_0x8131626"));
    if (tsGateCls) {
        MDShieldProtectHostMethod(tsGateCls, NSSelectorFromString(MD_OBF_STR("_0x828f8cb:")));
        MDShieldProtectHostMethod(tsGateCls, NSSelectorFromString(MD_OBF_STR("_0x82a3ff0:")));
    }
    Class tsFridaCls = NSClassFromString(MD_OBF_STR("_0x8186562"));
    if (tsFridaCls) {
        MDShieldProtectHostMethod(tsFridaCls, NSSelectorFromString(MD_OBF_STR("_0x825c379")));
    }
    MDShieldMarkObjCWatchesArmed();
}

- (BOOL)isAuthorized {
    return MDShieldInlineGateCheck() && MDShieldVerifyLive(0x1002u);
}

- (void)refreshMetadataFromSDK {
    NSData *ck = APIClientContentKey();
    NSString *k = APIClientRenderTemplate(MD_OBF_STR("%tserver_key%"));
    if (!APIClientValidConfirmed() ||
        !APIClientPerformAuthorized(MD_OBF_STR("paid"), nil, nil) ||
        ck.length != 32u ||
        !MDShieldKeyFormatValid(k)) {
        MDShieldInvalidateLease();
        _currentKey = nil;
        _remainingCached = nil;
        _isLifetime = NO;
        _maxDevices = 0;
        [[NSNotificationCenter defaultCenter] postNotificationName:MDLicenseDidChangeNotification object:self];
        return;
    }

    NSString *rem = APIClientRenderTemplate(MD_OBF_STR("%tserver_timekeyt%"));
    NSString *life = APIClientRenderTemplate(MD_OBF_STR("%tserver_is_lifetime%"));
    NSString *maxDev = APIClientRenderTemplate(MD_OBF_STR("%tserver_max_devices%"));

    _currentKey = k;
    _remainingCached = rem.length > 0 ? rem : MDText(MD_OBF_STR("Activated"), MD_OBF_STR("Đã kích hoạt"));
    _isLifetime = [[life lowercaseString] isEqualToString:MD_OBF_STR("true")];
    _maxDevices = maxDev.integerValue;

    [[NSNotificationCenter defaultCenter] postNotificationName:MDLicenseDidChangeNotification object:self];
}

- (NSString *)remainingDisplayString {
    if (!self.isAuthorized) return MDText(MD_OBF_STR("Not Activated"), MD_OBF_STR("Chưa kích hoạt"));
    if (_remainingCached.length > 0) return _remainingCached;
    NSString *live = APIClientRenderTemplate(MD_OBF_STR("%tserver_timekeyt%"));
    if (live.length > 0) return live;
    return _isLifetime ? MDText(MD_OBF_STR("Lifetime"), MD_OBF_STR("Vĩnh viễn"))
                       : MDText(MD_OBF_STR("Active"), MD_OBF_STR("Đang hoạt động"));
}

- (NSString *)maskedCurrentKey {
    if (_currentKey.length == 0) return MDText(MD_OBF_STR("No Key"), MD_OBF_STR("Chưa có Key"));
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
        if (self.pendingRevokeBlock) self.pendingRevokeBlock(MDText(MD_OBF_STR("Key expired or revoked."), MD_OBF_STR("Key đã hết hạn hoặc bị thu hồi.")));
    }, ^(NSDictionary *result) {
        NSString *status = [result[MD_OBF_STR("status")] isKindOfClass:[NSString class]] ? result[MD_OBF_STR("status")] : @"";
        NSString *errCode = [result[MD_OBF_STR("errorCode")] isKindOfClass:[NSString class]] ? result[MD_OBF_STR("errorCode")] : @"";
        if ([status isEqualToString:MD_OBF_STR("UNSAFE_ENVIRONMENT")] && [errCode isEqualToString:MD_OBF_STR("tamper_detected")]) {
            MDShieldEnforceIntegrityOrTerminate(0x1003u);
        }
    });
}

@end
