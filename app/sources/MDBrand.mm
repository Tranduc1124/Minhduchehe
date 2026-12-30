#import "MDBrand.h"
#import "MDShield.h"

BOOL MDBrandIsVanhDz(void) {
#if MD_BRAND_VANHDZ
    return YES;
#else
    return NO;
#endif
}

BOOL MDBrandShowContact(void) {
#if MD_BRAND_VANHDZ
    return NO;
#else
    return YES;
#endif
}

NSString *MDBrandDisplayName(void) {
#if MD_BRAND_VANHDZ
    return MD_OBF_STR("MINDO X VanhDz");
#else
    return MD_OBF_STR("Mindze");
#endif
}

NSString *MDBrandActivationTitle(void) {
#if MD_BRAND_VANHDZ
    return MD_OBF_STR("Kích hoạt MINDO X VanhDz");
#else
    return MD_OBF_STR("Kích hoạt Mindze");
#endif
}

NSString *MDBrandKeyPlaceholder(void) {
    return MD_OBF_STR("MINDZE-XXXX-XXXX-XXXX");
}

NSString *MDBrandProfileSub(void) {
#if MD_BRAND_VANHDZ
    return MD_OBF_STR("External");
#else
    return MD_OBF_STR("@Bolaminhduc");
#endif
}

NSString *MDBrandFooterLeft(void) {
#if MD_BRAND_VANHDZ
    return MD_OBF_STR("MINDO X VanhDz • External");
#else
    return MD_OBF_STR("Mindze • External");
#endif
}

NSString *MDBrandFooterRight(void) {
#if MD_BRAND_VANHDZ
    return MD_OBF_STR("MINDO X VanhDz");
#else
    return MD_OBF_STR("dev: @Bolaminhduc");
#endif
}

NSString *MDBrandAboutText(void) {
#if MD_BRAND_VANHDZ
    return MD_OBF_STR("MINDO X VanhDz External");
#else
    return MD_OBF_STR("Mindze External\ndev: @Bolaminhduc");
#endif
}

NSString *MDBrandContactTitle(void) {
#if MD_BRAND_VANHDZ
    return @"";
#else
    return MD_OBF_STR("Liên hệ Admin / Mua Key (@BoLaMinhDuc)");
#endif
}

NSString *MDBrandContactHandle(void) {
#if MD_BRAND_VANHDZ
    return @"";
#else
    return MD_OBF_STR("BoLaMinhDuc");
#endif
}

BOOL MDBrandVerifyInfoPlistIntegrity(void) {
    NSDictionary *info = [NSBundle mainBundle].infoDictionary;
    if (!info) return NO;
    NSString *expected = MDBrandDisplayName();
    NSString *disp = info[MD_OBF_STR("CFBundleDisplayName")];
    NSString *name = info[MD_OBF_STR("CFBundleName")];
    if (![disp isKindOfClass:[NSString class]] || ![disp isEqualToString:expected]) {
        return NO;
    }
    if (![name isKindOfClass:[NSString class]] || ![name isEqualToString:expected]) {
        return NO;
    }
    NSString *bid = info[MD_OBF_STR("CFBundleIdentifier")];
    if (![bid isKindOfClass:[NSString class]] || bid.length < 4) {
        return NO;
    }
    NSString *exec = info[MD_OBF_STR("CFBundleExecutable")];
#if MD_BRAND_VANHDZ
    NSString *expectedExec = MD_OBF_STR("MINDOXVanhDz");
#else
    NSString *expectedExec = MD_OBF_STR("Mindze");
#endif
    if (![exec isKindOfClass:[NSString class]] || ![exec isEqualToString:expectedExec]) {
        return NO;
    }
    NSArray *urlTypes = info[MD_OBF_STR("CFBundleURLTypes")];
    if (![urlTypes isKindOfClass:[NSArray class]]) return NO;
    NSString *schemePrefix = MD_OBF_STR("tserver.");
    BOOL foundScheme = NO;
    for (id item in urlTypes) {
        if (![item isKindOfClass:[NSDictionary class]]) continue;
        NSArray *schemes = ((NSDictionary *)item)[MD_OBF_STR("CFBundleURLSchemes")];
        if (![schemes isKindOfClass:[NSArray class]]) continue;
        for (id s in schemes) {
            if ([s isKindOfClass:[NSString class]] && [(NSString *)s hasPrefix:schemePrefix]) {
                foundScheme = YES;
                break;
            }
        }
        if (foundScheme) break;
    }
    return foundScheme;
}
