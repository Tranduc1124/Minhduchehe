#import "MDLicenseManager.h"
#import "MDDeviceUUID.h"
#import "MDShield.h"
#import "MDLog.h"

#import <UIKit/UIKit.h>
#import <Security/Security.h>
#include <sys/utsname.h>

NSString * const MDLicenseDidChangeNotification = @"MDLicenseDidChangeNotification";

static NSString *MDDeviceModelString(void) {
    struct utsname sysinfo;
    uname(&sysinfo);
    NSString *hw = [NSString stringWithCString:sysinfo.machine encoding:NSUTF8StringEncoding] ?: @"iPhone";
    NSString *name = [[UIDevice currentDevice] name] ?: @"iPhone";
    if (name.length > 48) name = [name substringToIndex:48];
    return [NSString stringWithFormat:@"%@ (%@)", name, hw];
}

static NSData *MDRandomNonce16(void) {
    uint8_t bytes[16];
    if (SecRandomCopyBytes(kSecRandomDefault, sizeof(bytes), bytes) != errSecSuccess) {
        for (size_t i = 0; i < sizeof(bytes); i++) bytes[i] = (uint8_t)arc4random_uniform(256);
    }
    return [NSData dataWithBytes:bytes length:sizeof(bytes)];
}

static NSString *MDDataToHexLower(NSData *data) {
    const uint8_t *b = (const uint8_t *)data.bytes;
    NSMutableString *s = [NSMutableString stringWithCapacity:data.length * 2];
    for (NSUInteger i = 0; i < data.length; i++) [s appendFormat:@"%02x", b[i]];
    return s;
}

@interface MDLicenseManager () <NSURLSessionDelegate>
@property (nonatomic, copy) NSString *deviceUUID;
@property (nonatomic, copy, nullable) NSString *currentKey;
@property (nonatomic, copy, nullable) NSString *lastErrorCode;
@property (nonatomic, copy, nullable) NSString *lastMessage;
@property (nonatomic, copy, nullable) NSString *keyNote;
@property (nonatomic, assign) NSTimeInterval expiresAtTimestamp;
@property (nonatomic, assign) BOOL isLifetime;
@property (nonatomic, assign) NSInteger maxDevices;
@property (nonatomic, assign) NSInteger boundDevices;
@property (nonatomic, assign) BOOL requestInFlight;
@property (nonatomic, strong, nullable) NSTimer *pollTimer;
@property (nonatomic, copy, nullable) void (^revokedHandler)(NSString *reason);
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
        _currentKey = MDLoadPersistedLicenseKey();
    }
    return self;
}

- (BOOL)isAuthorized {
    if (_currentKey.length == 0 || _deviceUUID.length == 0) return NO;
    return MDShieldVerifyLive("license_manager_auth");
}

- (NSString *)remainingDisplayString {
    if (!self.isAuthorized) return @"Chưa kích hoạt";
    if (_isLifetime || _expiresAtTimestamp <= 0) return @"Vĩnh viễn";
    NSTimeInterval rem = _expiresAtTimestamp - [[NSDate date] timeIntervalSince1970];
    if (rem <= 0) return @"Đã hết hạn";
    long sec = (long)rem;
    long days = sec / 86400;
    long hours = (sec % 86400) / 3600;
    long mins = (sec % 3600) / 60;
    if (days > 0) return [NSString stringWithFormat:@"Còn %ld ngày %ld giờ", days, hours];
    if (hours > 0) return [NSString stringWithFormat:@"Còn %ld giờ %ld phút", hours, mins];
    return [NSString stringWithFormat:@"Còn %ld phút", MAX(1L, mins)];
}

- (NSString *)maskedCurrentKey {
    if (_currentKey.length == 0) return @"Chưa có Key";
    if (_currentKey.length <= 10) return _currentKey;
    NSString *head = [_currentKey substringToIndex:6];
    NSString *tail = [_currentKey substringFromIndex:_currentKey.length - 4];
    return [NSString stringWithFormat:@"%@...%@", head, tail];
}

- (void)clearAuthorizationAndKeepSavedKey:(BOOL)keepSavedKey {
    MDShieldInvalidateLease();
    _expiresAtTimestamp = 0;
    _isLifetime = NO;
    _maxDevices = 0;
    _boundDevices = 0;
    _keyNote = nil;
    if (!keepSavedKey) {
        _currentKey = nil;
        MDSavePersistedLicenseKey(nil);
    }
    [[NSNotificationCenter defaultCenter] postNotificationName:MDLicenseDidChangeNotification object:self];
}

- (void)verifySavedKeyWithCompletion:(void (^)(BOOL ok, NSString *code, NSString *message))completion {
    NSString *saved = MDLoadPersistedLicenseKey();
    if (saved.length == 0) {
        MDShieldInvalidateLease();
        if (completion) completion(NO, MD_OBF_STR("NO_KEY"), @"Vui lòng nhập Key để kích hoạt ứng dụng.");
        return;
    }
    [self performAction:MD_OBF_STR("verify") key:saved completion:completion];
}

- (void)activateKey:(NSString *)key completion:(void (^)(BOOL ok, NSString *code, NSString *message))completion {
    NSString *clean = [[key stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]] uppercaseString];
    if (clean.length < 4) {
        if (completion) completion(NO, MD_OBF_STR("INVALID_KEY_FORMAT"), @"Vui lòng nhập Key hợp lệ.");
        return;
    }
    [self performAction:MD_OBF_STR("activate") key:clean completion:completion];
}

#pragma mark - NSURLSessionDelegate (TLS CA Pinning)

- (void)URLSession:(NSURLSession *)session
didReceiveChallenge:(NSURLAuthenticationChallenge *)challenge
 completionHandler:(void (^)(NSURLSessionAuthChallengeDisposition, NSURLCredential * _Nullable))completionHandler {
    (void)session;
    NSURLProtectionSpace *space = challenge.protectionSpace;
    if ([space.authenticationMethod isEqualToString:NSURLAuthenticationMethodServerTrust] && space.serverTrust) {
        if (MDShieldValidateServerTrust(space.serverTrust, space.host)) {
            NSURLCredential *cred = [NSURLCredential credentialForTrust:space.serverTrust];
            completionHandler(NSURLSessionAuthChallengeUseCredential, cred);
            return;
        }
        completionHandler(NSURLSessionAuthChallengeCancelAuthenticationChallenge, nil);
        return;
    }
    completionHandler(NSURLSessionAuthChallengePerformDefaultHandling, nil);
}

#pragma mark - Encrypted v2 Network Flow

- (void)performAction:(NSString *)action
                  key:(NSString *)key
           completion:(void (^)(BOOL ok, NSString *code, NSString *message))completion {
    NSString *integrityErr = nil;
    if (!MDShieldEnvironmentIntegrityOK(&integrityErr)) {
        MDShieldInvalidateLease();
        self.lastErrorCode = MD_OBF_STR("TAMPER_DETECTED");
        self.lastMessage = integrityErr ?: @"Phát hiện môi trường không an toàn.";
        if (completion) completion(NO, self.lastErrorCode, self.lastMessage);
        return;
    }

    if (MDShieldIsProxyActive()) {
        MDShieldInvalidateLease();
        self.lastErrorCode = MD_OBF_STR("PROXY_BLOCKED");
        self.lastMessage = @"Vui lòng tắt Proxy / VPN bắt gói tin (HTTP Catcher, Proxyman, Shadowrocket...) để xác thực Key.";
        if (completion) completion(NO, self.lastErrorCode, self.lastMessage);
        return;
    }

    NSString *endpoint = MDShieldEndpointURL();
    if (!endpoint.length) {
        MDShieldInvalidateLease();
        self.lastErrorCode = MD_OBF_STR("INTEGRITY_FAIL");
        self.lastMessage = @"Lỗi toàn vẹn cấu hình ứng dụng.";
        if (completion) completion(NO, self.lastErrorCode, self.lastMessage);
        return;
    }

    NSString *uuid = self.deviceUUID ?: MDGetPersistentDeviceUUID();
    self.deviceUUID = uuid;

    uint64_t ts = (uint64_t)[[NSDate date] timeIntervalSince1970];
    NSData *nonce16 = MDRandomNonce16();
    NSString *nonceHex = MDDataToHexLower(nonce16);

    NSDictionary *info = [NSBundle mainBundle].infoDictionary ?: @{};
    NSDictionary *innerReq = @{
        MD_OBF_STR("action"): action,
        MD_OBF_STR("key"): key,
        MD_OBF_STR("uuid"): uuid,
        MD_OBF_STR("device_name"): MDDeviceModelString(),
        MD_OBF_STR("ios_version"): [[UIDevice currentDevice] systemVersion] ?: @"",
        MD_OBF_STR("app_version"): info[@"CFBundleShortVersionString"] ?: @"1.0",
        MD_OBF_STR("bundle_id"): info[@"CFBundleIdentifier"] ?: @"",
        MD_OBF_STR("seal_ok"): @(1),
    };

    NSString *packedB64 = MDShieldPackC2S(innerReq, ts, nonce16);
    if (!packedB64.length) {
        if (completion) completion(NO, MD_OBF_STR("CRYPTO_ERROR"), @"Lỗi mã hoá gói tin xác thực.");
        return;
    }

    NSDictionary *outerReq = @{ @"v": @(2), @"d": packedB64 };
    NSData *jsonData = [NSJSONSerialization dataWithJSONObject:outerReq options:0 error:nil];
    if (!jsonData.length) {
        if (completion) completion(NO, MD_OBF_STR("CLIENT_ERROR"), @"Lỗi đóng gói dữ liệu xác thực.");
        return;
    }

    NSURL *url = [NSURL URLWithString:endpoint];
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:url
                                                     cachePolicy:NSURLRequestReloadIgnoringLocalCacheData
                                                 timeoutInterval:15.0];
    req.HTTPMethod = @"POST";
    [req setValue:MD_OBF_STR("application/json; charset=utf-8") forHTTPHeaderField:MD_OBF_STR("Content-Type")];
    [req setValue:MD_OBF_STR("application/json") forHTTPHeaderField:MD_OBF_STR("Accept")];
    req.HTTPBody = jsonData;

    self.requestInFlight = YES;
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration ephemeralSessionConfiguration];
    cfg.connectionProxyDictionary = @{};
    cfg.timeoutIntervalForRequest = 15.0;
    cfg.timeoutIntervalForResource = 20.0;
    NSURLSession *sess = [NSURLSession sessionWithConfiguration:cfg delegate:self delegateQueue:nil];

    __weak __typeof(self) weakSelf = self;
    [[sess dataTaskWithRequest:req completionHandler:^(NSData *data, __unused NSURLResponse *response, NSError *error) {
        __strong __typeof(weakSelf) self = weakSelf;
        [sess finishTasksAndInvalidate];
        if (!self) return;

        dispatch_async(dispatch_get_main_queue(), ^{
            self.requestInFlight = NO;

            if (error || !data.length) {
                NSString *msg = (error.code == NSURLErrorCancelled || error.code == NSURLErrorServerCertificateUntrusted)
                    ? @"Kết nối bị từ chối do chứng chỉ TLS không hợp lệ (chống MitM)."
                    : [NSString stringWithFormat:@"Không kết nối được máy chủ (%@).",
                       error.localizedDescription ?: @"mạng gián đoạn"];
                self.lastErrorCode = MD_OBF_STR("NETWORK_ERROR");
                self.lastMessage = msg;
                if (completion) completion(NO, self.lastErrorCode, msg);
                return;
            }

            NSDictionary *outer = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if (![outer isKindOfClass:[NSDictionary class]] || [outer[@"v"] integerValue] != 2 || ![outer[@"d"] isKindOfClass:[NSString class]]) {
                MDShieldInvalidateLease();
                self.lastErrorCode = MD_OBF_STR("INVALID_ENVELOPE");
                self.lastMessage = @"Gói tin phản hồi không hợp lệ.";
                if (completion) completion(NO, self.lastErrorCode, self.lastMessage);
                return;
            }

            uint64_t srvEnvelopeTs = 0;
            NSDictionary *json = MDShieldUnpackS2C(outer[@"d"], nonce16, &srvEnvelopeTs);
            if (!json) {
                MDShieldInvalidateLease();
                self.lastErrorCode = MD_OBF_STR("DECRYPT_FAILED");
                self.lastMessage = @"Giải mã hoặc kiểm tra MAC phản hồi thất bại.";
                if (completion) completion(NO, self.lastErrorCode, self.lastMessage);
                return;
            }

            BOOL ok = [json[MD_OBF_STR("ok")] boolValue];
            NSString *code = [json[MD_OBF_STR("code")] isKindOfClass:[NSString class]] ? json[MD_OBF_STR("code")] : @"UNKNOWN";
            NSString *msg  = [json[MD_OBF_STR("message")] isKindOfClass:[NSString class]] ? json[MD_OBF_STR("message")] : @"Không xác định.";
            NSString *respKey   = [json[MD_OBF_STR("key")] isKindOfClass:[NSString class]] ? json[MD_OBF_STR("key")] : @"";
            NSString *respUUID  = [json[MD_OBF_STR("uuid")] isKindOfClass:[NSString class]] ? json[MD_OBF_STR("uuid")] : @"";
            NSString *respNonce = [json[MD_OBF_STR("nonce")] isKindOfClass:[NSString class]] ? json[MD_OBF_STR("nonce")] : @"";
            NSString *leaseId   = [json[MD_OBF_STR("lease_id")] isKindOfClass:[NSString class]] ? json[MD_OBF_STR("lease_id")] : @"";
            NSString *capMask   = [json[MD_OBF_STR("cap_mask")] isKindOfClass:[NSString class]] ? json[MD_OBF_STR("cap_mask")] : @"";
            NSString *ecSig     = [json[MD_OBF_STR("ec_sig")] isKindOfClass:[NSString class]] ? json[MD_OBF_STR("ec_sig")] : @"";
            int64_t expTs = ([json[MD_OBF_STR("expires_at")] respondsToSelector:@selector(longLongValue)]) ? [json[MD_OBF_STR("expires_at")] longLongValue] : 0;
            int64_t srvTs = ([json[MD_OBF_STR("server_time")] respondsToSelector:@selector(longLongValue)]) ? [json[MD_OBF_STR("server_time")] longLongValue] : 0;
            BOOL isLife   = [json[MD_OBF_STR("lifetime")] boolValue] || (expTs <= 0);

            if (![respNonce isEqualToString:nonceHex] || srvTs <= 0 || (int64_t)srvEnvelopeTs != srvTs) {
                MDShieldInvalidateLease();
                self.lastErrorCode = MD_OBF_STR("NONCE_MISMATCH");
                self.lastMessage = @"Phiên xác thực không khớp.";
                if (completion) completion(NO, self.lastErrorCode, self.lastMessage);
                return;
            }

            if (ok && [code isEqualToString:MD_OBF_STR("OK")] && [respUUID isEqualToString:uuid] && [respKey isEqualToString:key]) {
                BOOL committed = MDShieldCommitVerifiedLease(YES, code, respKey, respUUID, expTs, srvTs, respNonce, leaseId, capMask, ecSig, isLife);
                if (!committed) {
                    self.lastErrorCode = MD_OBF_STR("ECDSA_FAILED");
                    self.lastMessage = @"Chữ ký ECDSA P-256 máy chủ không hợp lệ.";
                    if (completion) completion(NO, self.lastErrorCode, self.lastMessage);
                    return;
                }

                self.currentKey = key;
                MDSavePersistedLicenseKey(key);
                self.isLifetime = isLife;
                self.expiresAtTimestamp = isLife ? 0 : (NSTimeInterval)expTs;
                self.maxDevices = [json[MD_OBF_STR("max_devices")] respondsToSelector:@selector(integerValue)] ? [json[MD_OBF_STR("max_devices")] integerValue] : 1;
                self.boundDevices = [json[MD_OBF_STR("bound_devices")] respondsToSelector:@selector(integerValue)] ? [json[MD_OBF_STR("bound_devices")] integerValue] : 1;
                self.keyNote = [json[MD_OBF_STR("note")] isKindOfClass:[NSString class]] ? json[MD_OBF_STR("note")] : nil;
                self.lastErrorCode = code;
                self.lastMessage = msg;
                [MDLog appendLine:[NSString stringWithFormat:@"OK License verified (%@).", [self remainingDisplayString]]];
                [[NSNotificationCenter defaultCenter] postNotificationName:MDLicenseDidChangeNotification object:self];
                if (completion) completion(YES, code, msg);
                return;
            }

            // Denied by server
            MDShieldInvalidateLease();
            self.lastErrorCode = code;
            self.lastMessage = msg;
            if ([action isEqualToString:MD_OBF_STR("verify")] && [code isEqualToString:MD_OBF_STR("KEY_NOT_FOUND")]) {
                MDSavePersistedLicenseKey(nil);
                self.currentKey = nil;
            }
            [[NSNotificationCenter defaultCenter] postNotificationName:MDLicenseDidChangeNotification object:self];
            if (completion) completion(NO, code, msg);
        });
    }] resume];
}

- (void)startPeriodicCheckWithRevokedHandler:(void (^)(NSString *reason))onRevoked {
    self.revokedHandler = onRevoked;
    [self.pollTimer invalidate];
    __weak __typeof(self) weakSelf = self;
    self.pollTimer = [NSTimer scheduledTimerWithTimeInterval:60.0 repeats:YES block:^(__unused NSTimer *t) {
        __strong __typeof(weakSelf) self = weakSelf;
        if (!self || self.requestInFlight) return;

        NSString *integrityReason = nil;
        if (!MDShieldEnvironmentIntegrityOK(&integrityReason)) {
            [self clearAuthorizationAndKeepSavedKey:YES];
            if (self.revokedHandler) self.revokedHandler(integrityReason ?: @"Phát hiện chỉnh sửa ứng dụng.");
            return;
        }

        NSString *key = self.currentKey ?: MDLoadPersistedLicenseKey();
        if (key.length == 0) {
            [self clearAuthorizationAndKeepSavedKey:NO];
            if (self.revokedHandler) self.revokedHandler(@"Key đã bị gỡ.");
            return;
        }
        [self performAction:MD_OBF_STR("verify") key:key completion:^(BOOL ok, NSString *code, NSString *message) {
            if (ok) return;
            if ([code isEqualToString:MD_OBF_STR("NETWORK_ERROR")]) return;
            [self clearAuthorizationAndKeepSavedKey:NO];
            if (self.revokedHandler) self.revokedHandler(message ?: @"Key không còn hợp lệ.");
        }];
    }];
}

- (void)stopPeriodicCheck {
    [self.pollTimer invalidate];
    self.pollTimer = nil;
    self.revokedHandler = nil;
}

@end
