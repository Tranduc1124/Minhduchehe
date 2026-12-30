#import "UITouch-KIFAdditions.h"
#import <objc/runtime.h>

@implementation UITouch (KIFAdditions)

- (instancetype)initAtPoint:(CGPoint)point
                   inWindow:(UIWindow *)window
                     onView:(UIView *)view;
{
  self = [super init];
  if (self == nil)
    return nil;

  if ([self respondsToSelector:@selector(setWindow:)]) {
    [self setWindow:window];
  }
  if ([self respondsToSelector:@selector(_setLocationInWindow:resetPrevious:)]) {
    [self _setLocationInWindow:point resetPrevious:YES];
  }

  UIView *hitTestView = view;

  if ([self respondsToSelector:@selector(setView:)]) {
    [self setView:hitTestView];
  }
  if ([self respondsToSelector:@selector(setPhase:)]) {
    [self setPhase:UITouchPhaseBegan];
  }
  if (![[NSProcessInfo processInfo] isiOSAppOnMac] &&
      ![[NSProcessInfo processInfo] isMacCatalystApp])
  {
    if ([self respondsToSelector:@selector(_setIsTapToClick:)]) {
      [self _setIsTapToClick:NO];
    }
  }
  else
  {
    if ([self respondsToSelector:@selector(_setIsFirstTouchForView:)]) {
      [self _setIsFirstTouchForView:YES];
    }
    if ([self respondsToSelector:@selector(setIsTap:)]) {
      [self setIsTap:NO];
    }
  }

  if ([self respondsToSelector:@selector(setTimestamp:)]) {
    [self setTimestamp:[[NSProcessInfo processInfo] systemUptime]];
  }

  if ([self respondsToSelector:@selector(setGestureView:)]) {
    [self setGestureView:hitTestView];
  }

  [self kif_setHidEvent];
  return self;
}

- (instancetype)initTouch;
{
  self = [super init];
  if (self == nil)
    return nil;

  UIApplication *app = [UIApplication sharedApplication];
  NSArray *scenes = nil;
  if (app && [app respondsToSelector:@selector(connectedScenes)]) {
    scenes = [[app connectedScenes] allObjects];
  }

  id firstScene = [scenes firstObject];
  NSArray *windows = [firstScene respondsToSelector:@selector(windows)] ? [firstScene windows] : nil;
  UIWindow *window = [windows lastObject];
  CGPoint point = CGPointMake(0, 0);

  if ([self respondsToSelector:@selector(setWindow:)]) {
    [self setWindow:window];
  }
  if ([self respondsToSelector:@selector(_setLocationInWindow:resetPrevious:)]) {
    [self _setLocationInWindow:point resetPrevious:YES];
  }

  UIView *hitTestView = [window hitTest:point withEvent:nil];

  if ([self respondsToSelector:@selector(setView:)]) {
    [self setView:hitTestView];
  }
  if ([self respondsToSelector:@selector(setPhase:)]) {
    [self setPhase:UITouchPhaseEnded];
  }

  if (![[NSProcessInfo processInfo] isiOSAppOnMac] &&
      ![[NSProcessInfo processInfo] isMacCatalystApp])
  {
    if ([self respondsToSelector:@selector(_setIsTapToClick:)]) {
      [self _setIsTapToClick:NO];
    }
  }
  else
  {
    if ([self respondsToSelector:@selector(_setIsFirstTouchForView:)]) {
      [self _setIsFirstTouchForView:YES];
    }
    if ([self respondsToSelector:@selector(setIsTap:)]) {
      [self setIsTap:NO];
    }
  }

  if ([self respondsToSelector:@selector(setTimestamp:)]) {
    [self setTimestamp:[[NSProcessInfo processInfo] systemUptime]];
  }

  if ([self respondsToSelector:@selector(setGestureView:)]) {
    [self setGestureView:hitTestView];
  }

  [self kif_setHidEvent];
  return self;
}

- (void)setLocationInWindow:(CGPoint)location
{
  if ([self respondsToSelector:@selector(setTimestamp:)]) {
    [self setTimestamp:[[NSProcessInfo processInfo] systemUptime]];
  }
  if ([self respondsToSelector:@selector(_setLocationInWindow:resetPrevious:)]) {
    [self _setLocationInWindow:location resetPrevious:NO];
  }
}

- (void)setPhaseAndUpdateTimestamp:(UITouchPhase)phase
{
  if ([self respondsToSelector:@selector(setTimestamp:)]) {
    [self setTimestamp:[[NSProcessInfo processInfo] systemUptime]];
  }
  if ([self respondsToSelector:@selector(setPhase:)]) {
    [self setPhase:phase];
  }
}

- (void)kif_setHidEvent
{
  if (![self respondsToSelector:@selector(_setHidEvent:)]) return;
  IOHIDEventRef event = kif_IOHIDEventWithTouches(@[ self ]);
  if (event != NULL) {
    [self _setHidEvent:event];
    CFRelease(event);
  }
}

@end
