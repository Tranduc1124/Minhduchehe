
#import <UIKit/UIKit.h>

@interface MainApplicationDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong, nullable) UIWindow *window;

- (void)showLicenseScreenWithReason:(nullable NSString *)reason autoVerify:(BOOL)autoVerify;
- (void)showMainTabsAnimated:(BOOL)animated;
@end
