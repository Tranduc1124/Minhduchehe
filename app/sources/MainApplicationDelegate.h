#import <UIKit/UIKit.h>

@interface MainApplicationDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong, nullable) UIWindow *window;

- (void)showMainTabsAnimated:(BOOL)animated;
- (void)showGateBackdrop;
@end
