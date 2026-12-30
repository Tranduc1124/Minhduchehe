#import <dlfcn.h>
#import <string.h>
#import <CoreFoundation/CoreFoundation.h>
#import "TSEventFetcher.h"
#import "UIEvent+Private.h"
#import "UITouch-KIFAdditions.h"
#import "UIApplication+Private.h"

static NSArray *_safeTouchAry = nil;
static NSMutableArray *_touchAry = nil;
static NSMutableArray *_livingTouchAry = nil;
static CFRunLoopSourceRef _source = NULL;

static UITouch *toRemove = nil;
static UITouch *toStationarify = nil;

static void __TSEventFetcherCallback(void *info)
{
  (void)info;
  UIApplication *app = [UIApplication sharedApplication];
  if (!app || ![app respondsToSelector:@selector(_touchesEvent)]) return;
  UIEvent *event = [app _touchesEvent];
  if (!event) return;

  if ([event respondsToSelector:@selector(_clearTouches)]) {
    [event _clearTouches];
  }

  NSArray *myAry = _safeTouchAry;
  for (UITouch *aTouch in myAry)
  {
    switch (aTouch.phase) {
    case UITouchPhaseEnded:
    case UITouchPhaseCancelled:
      toRemove = aTouch;
      break;
    case UITouchPhaseBegan:
      toStationarify = aTouch;
      break;
    default:
      break;
    }

    if ([event respondsToSelector:@selector(_addTouch:forDelayedDelivery:)]) {
      [event _addTouch:aTouch forDelayedDelivery:NO];
    }
  }

  [app sendEvent:event];
}

static void TSEventFetcherEnsureInitialized(void)
{
  static dispatch_once_t onceToken;
  dispatch_once(&onceToken, ^{
    _livingTouchAry = [[NSMutableArray alloc] init];
    _touchAry = [[NSMutableArray alloc] initWithCapacity:100];

    for (NSInteger i = 0; i < 100; i++)
    {
      UITouch *touch = [[UITouch alloc] initTouch];
      if (touch) {
        [touch setPhaseAndUpdateTimestamp:UITouchPhaseEnded];
        [_touchAry addObject:touch];
      }
    }

    CFRunLoopSourceContext context;
    memset(&context, 0, sizeof(CFRunLoopSourceContext));
    context.perform = __TSEventFetcherCallback;

    _source = CFRunLoopSourceCreate(kCFAllocatorDefault, -2, &context);
    if (_source) {
      CFRunLoopRef loop = CFRunLoopGetMain();
      if (loop) {
        CFRunLoopAddSource(loop, _source, kCFRunLoopCommonModes);
      }
    }
  });
}

@implementation TSEventFetcher

+ (NSInteger)receiveAXEventID:(NSInteger)eventId
           atGlobalCoordinate:(CGPoint)coordinate
               withTouchPhase:(UITouchPhase)phase
                     inWindow:(UIWindow *)window
                       onView:(UIView *)view
{
  TSEventFetcherEnsureInitialized();
  if (!_touchAry || _touchAry.count == 0) return 0;

  BOOL deleted = NO;
  UITouch *touch = nil;
  BOOL needsCopy = NO;

  if (toRemove != nil)
  {
    touch = toRemove;
    toRemove = nil;
    [_livingTouchAry removeObjectIdenticalTo:touch];
    deleted = YES;
    needsCopy = YES;
  }

  if (toStationarify != nil)
  {
    touch = toStationarify;
    toStationarify = nil;
    if (touch.phase == UITouchPhaseBegan)
      [touch setPhaseAndUpdateTimestamp:UITouchPhaseStationary];
  }

  eventId -= 1;
  if (eventId < 0 || (NSUInteger)eventId >= _touchAry.count) {
    return deleted;
  }

  touch = _touchAry[(NSUInteger)eventId];
  BOOL oldState = [_livingTouchAry containsObject:touch];
  BOOL newState = !oldState;
  if (newState)
  {
    if (phase == UITouchPhaseEnded || phase == UITouchPhaseCancelled)
      return deleted;
    touch = [[UITouch alloc] initAtPoint:coordinate inWindow:window onView:view];
    if (!touch) return deleted;
    [_livingTouchAry addObject:touch];
    [_touchAry setObject:touch atIndexedSubscript:(NSUInteger)eventId];
    needsCopy = YES;
  }
  else
  {
    if (touch.phase == UITouchPhaseBegan && phase == UITouchPhaseMoved)
      return deleted;
    [touch setLocationInWindow:coordinate];
  }

  [touch setPhaseAndUpdateTimestamp:phase];

  if (needsCopy)
  {
    CFTypeRef delayRelease = _safeTouchAry ? CFBridgingRetain(_safeTouchAry) : NULL;
    _safeTouchAry = [[NSArray alloc] initWithArray:_livingTouchAry copyItems:NO];
    if (delayRelease) CFBridgingRelease(delayRelease);
  }

  if (_source) {
    CFRunLoopSourceSignal(_source);
  }
  return deleted;
}

@end
