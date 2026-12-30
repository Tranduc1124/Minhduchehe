#pragma once

#import <Foundation/Foundation.h>

#ifndef MD_BRAND_VANHDZ
#define MD_BRAND_VANHDZ 0
#endif

#ifdef __cplusplus
extern "C" {
#endif

#ifndef MD_BRAND_HIDDEN
#define MD_BRAND_HIDDEN __attribute__((visibility("hidden")))
#endif

MD_BRAND_HIDDEN BOOL MDBrandIsVanhDz(void);
MD_BRAND_HIDDEN BOOL MDBrandShowContact(void);

MD_BRAND_HIDDEN NSString * _Nonnull MDBrandDisplayName(void);
MD_BRAND_HIDDEN NSString * _Nonnull MDBrandActivationTitle(void);
MD_BRAND_HIDDEN NSString * _Nonnull MDBrandKeyPlaceholder(void);
MD_BRAND_HIDDEN NSString * _Nonnull MDBrandProfileSub(void);
MD_BRAND_HIDDEN NSString * _Nonnull MDBrandFooterLeft(void);
MD_BRAND_HIDDEN NSString * _Nonnull MDBrandFooterRight(void);
MD_BRAND_HIDDEN NSString * _Nonnull MDBrandAboutText(void);
MD_BRAND_HIDDEN NSString * _Nonnull MDBrandContactTitle(void);
MD_BRAND_HIDDEN NSString * _Nonnull MDBrandContactHandle(void);
MD_BRAND_HIDDEN NSString * _Nonnull MDBrandContactAppURL(void);
MD_BRAND_HIDDEN NSString * _Nonnull MDBrandContactWebURL(void);
MD_BRAND_HIDDEN NSString * _Nonnull MDBrandBootSubtitle(void);

/// Verifies that Info.plist CFBundleDisplayName & CFBundleName were not
/// edited externally to rebrand the application.
MD_BRAND_HIDDEN BOOL MDBrandVerifyInfoPlistIntegrity(void);

#ifdef __cplusplus
}
#endif
