#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface LicenseViewController : UIViewController

@property (nonatomic, copy, nullable) void (^onAuthorized)(void);
@property (nonatomic, assign) BOOL autoCheckingSavedKey;
@property (nonatomic, assign) BOOL allowManualDismiss;
@property (nonatomic, copy, nullable) NSString *initialStatusMessage;
@property (nonatomic, assign) BOOL initialStatusIsError;

- (void)showStatus:(NSString *)message isError:(BOOL)isError;
- (void)beginAutoVerifySavedKey;

@end

NS_ASSUME_NONNULL_END
