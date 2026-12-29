#import <UIKit/UIKit.h>

#ifdef __cplusplus
extern "C" {
#endif

// Two switches, each backed by something that already exists:
//   AutoBootOnLaunch  runs the boot from application:didFinishLaunching
//   KeepAliveOn       gates KeepAlive.start, which every caller goes through
@interface LaunchOptionsViewController : UITableViewController
@end

#ifdef __cplusplus
}
#endif