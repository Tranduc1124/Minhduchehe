#import <notify.h>
#import "rootless.h"
#import <mach-o/dyld.h>
#import <sys/utsname.h>
#import <objc/runtime.h>

#import "HUDHelper.h"
#import "HUDMainApplication.h"
#import "HUDMainApplicationDelegate.h"
#import "../../app/sources/MainApplication.h"
#import "../../app/sources/MainApplicationDelegate.h"
#import "TSEventFetcher.h"
#import "BackboardServices.h"
#import "AXEventRepresentation.h"
#import "UIApplication+Private.h"
#import "../../app/sources/MDShield.h"
#include "oxorany_include.h"

// Dùng static inline để tránh lỗi trùng lặp ký hiệu (duplicate symbol) khi liên kết nhiều file
static inline bool __isOSVersionAtLeast(int major, int minor, int patch) {
    NSOperatingSystemVersion version = [[NSProcessInfo processInfo] operatingSystemVersion];
    if (version.majorVersion > major) return true;
    if (version.majorVersion < major) return false;
    if (version.minorVersion > minor) return true;
    if (version.minorVersion < minor) return false;
    return version.patchVersion >= patch;
}

extern BOOL HUDFloatButtonHandleTouch(CGPoint screenPoint, UITouchPhase phase, NSInteger pointerId);

NSString *mDeviceModel(void) {
    struct utsname systemInfo;
    uname(&systemInfo);
    return [NSString stringWithCString:systemInfo.machine encoding:NSUTF8StringEncoding];
}

void _HUDEventCallback(void *target, void *refcon, IOHIDServiceRef service, IOHIDEventRef event)
{
    static UIApplication *app = [UIApplication sharedApplication];

    if (__isOSVersionAtLeast(15, 1, 0)) {}
    else {
        [app _enqueueHIDEvent:event];
    }

    BOOL shouldUseAXEvent = YES;

    BOOL isExactly15 = NO;
    static NSOperatingSystemVersion version = [[NSProcessInfo processInfo] operatingSystemVersion];
    if (version.majorVersion == 15 && version.minorVersion == 0 && version.patchVersion == 0) {
        NSString *deviceModel = mDeviceModel();
        if (![deviceModel hasPrefix:MD_OBF_STR("iPhone13,")] && ![deviceModel hasPrefix:MD_OBF_STR("iPhone14,")]) {
            isExactly15 = YES;
        }
    }

    if (__isOSVersionAtLeast(15, 0, 0)) {
        shouldUseAXEvent = !isExactly15;
    } else {
        shouldUseAXEvent = NO;
    }

    if (shouldUseAXEvent)
    {
        static Class AXEventRepresentationCls = nil;
        static dispatch_once_t onceToken;
        dispatch_once(&onceToken, ^{
            [[NSBundle bundleWithPath:MD_OBF_STR("/System/Library/PrivateFrameworks/AccessibilityUtilities.framework")] load];
            char axClsName[32];
            MD_OBF_CSTR("AXEventRepresentation", axClsName);
            AXEventRepresentationCls = objc_getClass(axClsName);
        });

        AXEventRepresentation *rep = [AXEventRepresentationCls representationWithHIDEvent:event hidStreamIdentifier:MD_OBF_STR("UIApplicationEvents")];

        {
            void (^handleTouch)(void) = ^(void) {
                static UIWindow *keyWindow = nil;
                static dispatch_once_t onceToken;
                dispatch_once(&onceToken, ^{
                    keyWindow = [[app windows] firstObject];
                });

                UITouchPhase phase = UITouchPhaseEnded;
                if ([rep isTouchDown])
                    phase = UITouchPhaseBegan;
                else if ([rep isMove])
                    phase = UITouchPhaseMoved;
                else if ([rep isCancel])
                    phase = UITouchPhaseCancelled;
                else if ([rep isLift] || [rep isInRange] || [rep isInRangeLift])
                    phase = UITouchPhaseEnded;

                NSInteger pointerId = [[[[rep handInfo] paths] firstObject] pathIdentity];
                CGPoint loc = [rep location];
                BOOL consumed = HUDFloatButtonHandleTouch(loc, phase, pointerId);
                if (consumed) return;

                if (pointerId > 0) {
                    UIView *keyView = [keyWindow hitTest:loc withEvent:nil];
                    [TSEventFetcher receiveAXEventID:MIN(MAX(pointerId, 1), 98) atGlobalCoordinate:loc withTouchPhase:phase inWindow:keyWindow onView:keyView];
                }
            };
            if ([NSThread isMainThread]) {
                handleTouch();
            } else {
                dispatch_async(dispatch_get_main_queue(), handleTouch);
            }
        }
    }
}

extern "C" int HUDMainEntry(int argc, char *argv[])
{
    @autoreleasepool
    {
        if (argc <= 1) {
            return UIApplicationMain(argc, argv, NSStringFromClass([MainApplication class]), NSStringFromClass([MainApplicationDelegate class]));
        }

        if (strcmp(argv[1], oxorany("-hud")) == 0)
        {
            MDShieldEnforceIntegrityOrTerminate(0x0002u);
            MDShieldStartWatchdog();
            pid_t pid = getpid();

            NSString *pidString = [NSString stringWithFormat:@"%d", pid];
            [pidString writeToFile:PID_PATH
                        atomically:YES
                          encoding:NSUTF8StringEncoding
                             error:nil];

            [UIScreen initialize];
            CFRunLoopGetCurrent();

            GSInitialize();
            BKSDisplayServicesStart();
            UIApplicationInitialize();

            UIApplicationInstantiateSingleton([HUDMainApplication class]);
            static id<UIApplicationDelegate> appDelegate = [[HUDMainApplicationDelegate alloc] init];
            [UIApplication.sharedApplication setDelegate:appDelegate];
            [UIApplication.sharedApplication _accessibilityInit];

            [NSRunLoop currentRunLoop];
            BKSHIDEventRegisterEventCallback(_HUDEventCallback);

            if (__isOSVersionAtLeast(15, 0, 0)) {
                GSEventInitialize(0);
                GSEventPushRunLoopMode(kCFRunLoopDefaultMode);
            }

            [UIApplication.sharedApplication __completeAndRunAsPlugin];

            static int _springboardBootToken;
            notify_register_dispatch(oxorany("SBSpringBoardDidLaunchNotification"), &_springboardBootToken, dispatch_get_main_queue(), ^(int token) {
                notify_cancel(token);

                notify_post(NOTIFY_DESTROY_HUD);

                SetHUDEnabled(YES);

                kill(pid, SIGKILL);
            });

            CFRunLoopRun();
            return EXIT_SUCCESS;
        }
    }
}