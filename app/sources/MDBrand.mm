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
    return MD_OBF_STR("@MindzeCheat");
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
    return MD_OBF_STR("dev: @MindzeCheat");
#endif
}

NSString *MDBrandAboutText(void) {
#if MD_BRAND_VANHDZ
    return MD_OBF_STR("MINDO X VanhDz External");
#else
    return MD_OBF_STR("Mindze External\ndev: @MindzeCheat");
#endif
}

NSString *MDBrandContactTitle(void) {
#if MD_BRAND_VANHDZ
    return @"";
#else
    return MD_OBF_STR("Liên hệ Admin / Mua Key (@MindzeCheat)");
#endif
}

NSString *MDBrandContactHandle(void) {
#if MD_BRAND_VANHDZ
    return @"";
#else
    return MD_OBF_STR("MindzeCheat");
#endif
}

NSString *MDBrandContactAppURL(void) {
#if MD_BRAND_VANHDZ
    return @"";
#else
    return MD_OBF_STR("tg://resolve?domain=MindzeCheat");
#endif
}

NSString *MDBrandContactWebURL(void) {
#if MD_BRAND_VANHDZ
    return @"";
#else
    return MD_OBF_STR("https://t.me/MindzeCheat");
#endif
}

NSString *MDBrandBootSubtitle(void) {
#if MD_BRAND_VANHDZ
    return MD_OBF_STR("External");
#else
    return MD_OBF_STR("External");
#endif
}

BOOL MDBrandVerifyInfoPlistIntegrity(void) {
    NSDictionary *info = [NSBundle mainBundle].infoDictionary;
    if (![info isKindOfClass:[NSDictionary class]] || info.count == 0) {
        return NO;
    }
    NSString *bid = info[MD_OBF_STR("CFBundleIdentifier")];
    if (![bid isKindOfClass:[NSString class]] || bid.length < 2) {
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
    return YES;
}
