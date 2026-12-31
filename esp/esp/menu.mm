#import "menu.h"
#import "ModMenuViewController.h"
#import "icons.h"

#import "ESPPrefs.h"
#import "esp.h"
#import "../../app/sources/MDShield.h"

#include <sys/types.h>

#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <CoreFoundation/CoreFoundation.h>

static const CGFloat kMenuButtonSize = 56.0f;
static const CGFloat kMenuIconCorner = 14.0f;
static const CGFloat kAccentR = 1.0f, kAccentG = 0.35f, kAccentB = 0.2f;
static const CGFloat kAuxButtonSize = 46.0f;
static const CGFloat kAuxGap = 8.0f;

// =======================================================
// LỚP CANVAS ẨN ĐỂ LÀM STREAMER MODE CHO ICON MENU
// =======================================================
@interface HTHIconSecureWrapper : UITextField
@end

@implementation HTHIconSecureWrapper
- (BOOL)canBecomeFirstResponder { return NO; }
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event { return nil; }
- (BOOL)pointInside:(CGPoint)point withEvent:(UIEvent *)event { return NO; }
@end
// =======================================================

@interface MenuView ()
@property (nonatomic, strong) UIButton *menuButton;
@property (nonatomic, strong) UIImageView *menuIconImageView;
@property (nonatomic, strong) UIButton *aimbotButton;
@property (nonatomic, strong) UIButton *aimPosButton;

@property (nonatomic, strong) CADisplayLink *displayLink;
@property (nonatomic, assign) BOOL appliedStreamerMode;
@property (nonatomic, strong) HTHIconSecureWrapper *secureTextField;
@property (nonatomic, strong) UIView *secureCanvas;

@property (nonatomic, assign) NSInteger trackingPointerId;

@property (nonatomic, assign) BOOL touchOnButton, buttonDragging;
@property (nonatomic, assign) BOOL touchOnAimbotButton, aimbotButtonDragging;
@property (nonatomic, assign) BOOL touchOnAimPosButton, aimPosButtonDragging;

@property (nonatomic, assign) CGPoint buttonDragStartCenter;
@property (nonatomic, assign) CGPoint buttonDragStartPoint;

@property (nonatomic, assign) CGPoint aimbotDragStartCenter;
@property (nonatomic, assign) CGPoint aimbotDragStartPoint;

@property (nonatomic, assign) CGPoint aimPosDragStartCenter;
@property (nonatomic, assign) CGPoint aimPosDragStartPoint;

@property (nonatomic, strong) ModMenuViewController *presentedModMenu;
@property (nonatomic, assign) BOOL isTransitioningMenu;
@property (nonatomic, assign) BOOL didApplyInitialLayoutForSize;
@end

@implementation MenuView

- (void)resetTouchTrackingState {
    _touchOnButton = NO;
    _touchOnAimbotButton = NO;
    _touchOnAimPosButton = NO;

    _buttonDragging = NO;
    _aimbotButtonDragging = NO;
    _aimPosButtonDragging = NO;

    _trackingPointerId = -1;
}

- (void)clampButton:(UIButton *)button size:(CGSize)size {
    if (!button || button.hidden) return;
    CGFloat w = CGRectGetWidth(self.bounds);
    CGFloat h = CGRectGetHeight(self.bounds);
    if (w < size.width || h < size.height) return;

    CGRect frame = button.frame;
    frame.size = size;
    if (frame.origin.x < 0.0f) frame.origin.x = 0.0f;
    if (frame.origin.y < 0.0f) frame.origin.y = 0.0f;
    if (CGRectGetMaxX(frame) > w) frame.origin.x = w - size.width;
    if (CGRectGetMaxY(frame) > h) frame.origin.y = h - size.height;
    button.frame = frame;
}

- (void)layoutSubviews {
    [super layoutSubviews];
    CGFloat w = CGRectGetWidth(self.bounds);
    CGFloat h = CGRectGetHeight(self.bounds);

    _secureTextField.frame = self.bounds;
    _secureCanvas.frame = self.bounds;

    if (!self.didApplyInitialLayoutForSize && w > 32.0f && h > 32.0f) {
        self.didApplyInitialLayoutForSize = YES;
        [self loadMenuButtonPosition];
        [self refreshAllButtonTitles];

        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(refreshAllButtonTitles) name:MD_OBF_STR("AimPosChangedNotification") object:nil];
        [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(refreshAllButtonTitles) name:NSUserDefaultsDidChangeNotification object:nil];
    }

    [self clampButton:_menuButton size:CGSizeMake(kMenuButtonSize, kMenuButtonSize)];
    [self clampButton:_aimbotButton size:CGSizeMake(kAuxButtonSize, kAuxButtonSize)];
    [self clampButton:_aimPosButton size:CGSizeMake(kAuxButtonSize, kAuxButtonSize)];

    [_secureCanvas bringSubviewToFront:_menuButton];
    [_secureCanvas bringSubviewToFront:_aimbotButton];
    [_secureCanvas bringSubviewToFront:_aimPosButton];

    if (_presentedModMenu.view.superview == self) {
        [self bringSubviewToFront:_presentedModMenu.view];
    }
}

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    // Full-screen overlay must never become the hit target — only real controls.
    // Returning self/secure canvas would steal game touches under CLEAR/count/ESP.
    UIView *hit = [super hitTest:point withEvent:event];
    if (!hit || hit == self) return nil;
    if (hit == _menuButton || hit == _aimbotButton || hit == _aimPosButton) return nil;
    if (hit == _secureTextField || hit == _secureCanvas) return nil;
    // Mod menu root is full-screen pass-through; only its panel should hit via custom path.
    if (_presentedModMenu && (hit == _presentedModMenu.view || [hit isDescendantOfView:_presentedModMenu.view])) {
        // Let super find something inside panel; if hit is empty full view → nil.
        if (hit == _presentedModMenu.view) return nil;
    }
    return hit;
}

- (instancetype)initWithFrame:(CGRect)frame {
    self = [super initWithFrame:frame];
    if (self) {
        self.backgroundColor = [UIColor clearColor];
        self.userInteractionEnabled = YES;
        _trackingPointerId = -1;
        
        _secureTextField = [[HTHIconSecureWrapper alloc] initWithFrame:self.bounds];
        _secureTextField.userInteractionEnabled = NO;
        _secureTextField.backgroundColor = [UIColor clearColor];
        _secureTextField.text = @"\u200B"; 
        _secureTextField.textColor = [UIColor clearColor];
        [self addSubview:_secureTextField];
        
        BOOL initStreamer = ESPPrefsBool(MD_OBF_STR("StreamerMode"), NO);
        _secureTextField.secureTextEntry = initStreamer;
        _appliedStreamerMode = initStreamer;
        [_secureTextField layoutIfNeeded];
        
        _secureCanvas = _secureTextField.subviews.firstObject ?: _secureTextField;
        _secureCanvas.userInteractionEnabled = NO;
        
        [self setupMenuButton];
        
        self.displayLink = [CADisplayLink displayLinkWithTarget:self selector:@selector(updateVisibility)];
        [self.displayLink addToRunLoop:[NSRunLoop mainRunLoop] forMode:NSRunLoopCommonModes];
    }
    return self;
}

- (void)setupMenuButton {
    // Unified draggable liquid-glass floating icon (56x56 rounded square with drop shadow)
    _menuButton = [UIButton buttonWithType:UIButtonTypeCustom];
    _menuButton.frame = CGRectMake(20, 100, kMenuButtonSize, kMenuButtonSize);
    _menuButton.backgroundColor = [UIColor clearColor];
    _menuButton.layer.masksToBounds = NO;
    _menuButton.layer.shadowColor = [UIColor blackColor].CGColor;
    _menuButton.layer.shadowOpacity = 0.42f;
    _menuButton.layer.shadowRadius = 10.0f;
    _menuButton.layer.shadowOffset = CGSizeMake(0.0f, 4.0f);

    _menuIconImageView = [[UIImageView alloc] initWithFrame:_menuButton.bounds];
    _menuIconImageView.contentMode = UIViewContentModeScaleAspectFill;
    _menuIconImageView.layer.cornerRadius = kMenuIconCorner;
    if (@available(iOS 13.0, *)) {
        _menuIconImageView.layer.cornerCurve = kCACornerCurveContinuous;
    }
    _menuIconImageView.clipsToBounds = YES;
    _menuIconImageView.layer.borderWidth = 1.0f;
    _menuIconImageView.layer.borderColor = [UIColor colorWithWhite:1.0f alpha:0.28f].CGColor;
    _menuIconImageView.userInteractionEnabled = NO;

    UIImage *icon = FloatButtonIcon();
    if (!icon) {
        icon = [UIImage imageNamed:@"menu.png"] ?: [UIImage imageNamed:@"icon.png"] ?: [UIImage imageNamed:@"okma.png"];
    }
    if (icon) {
        _menuIconImageView.image = icon;
        CAGradientLayer *sheen = [CAGradientLayer layer];
        sheen.frame = _menuIconImageView.bounds;
        sheen.startPoint = CGPointMake(0.0f, 0.0f);
        sheen.endPoint = CGPointMake(0.8f, 0.8f);
        sheen.colors = @[
            (id)[UIColor colorWithWhite:1.0f alpha:0.22f].CGColor,
            (id)[UIColor colorWithWhite:1.0f alpha:0.04f].CGColor,
            (id)[UIColor colorWithWhite:1.0f alpha:0.00f].CGColor
        ];
        [_menuIconImageView.layer addSublayer:sheen];
    } else {
        _menuIconImageView.backgroundColor = [UIColor colorWithRed:0.10f green:0.12f blue:0.14f alpha:0.90f];
        UILabel *fallback = [[UILabel alloc] initWithFrame:_menuIconImageView.bounds];
        fallback.text = @"M";
        fallback.textColor = [UIColor colorWithRed:kAccentR green:kAccentG blue:kAccentB alpha:1.0f];
        fallback.font = [UIFont boldSystemFontOfSize:22.0f];
        fallback.textAlignment = NSTextAlignmentCenter;
        [_menuIconImageView addSubview:fallback];
    }
    [_menuButton addSubview:_menuIconImageView];
    [_secureCanvas addSubview:_menuButton];

    _aimbotButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _aimbotButton.frame = CGRectMake(CGRectGetMaxX(_menuButton.frame) + kAuxGap, _menuButton.frame.origin.y + 5.0f, kAuxButtonSize, kAuxButtonSize);
    _aimbotButton.backgroundColor = [UIColor colorWithRed:0.08f green:0.11f blue:0.15f alpha:0.78f];
    _aimbotButton.layer.cornerRadius = kAuxButtonSize / 2.0f;
    _aimbotButton.layer.borderWidth = 1.0f;
    _aimbotButton.layer.borderColor = [UIColor colorWithWhite:1.0f alpha:0.20f].CGColor;
    _aimbotButton.layer.shadowColor = [UIColor blackColor].CGColor;
    _aimbotButton.layer.shadowOpacity = 0.28f;
    _aimbotButton.layer.shadowRadius = 6.0f;
    _aimbotButton.layer.shadowOffset = CGSizeMake(0.0f, 3.0f);
    _aimbotButton.titleLabel.font = [UIFont boldSystemFontOfSize:10.0f]; 
    [_aimbotButton setTitle:MD_OBF_STR("SILENT") forState:UIControlStateNormal];
    [_secureCanvas addSubview:_aimbotButton];
    
    _aimPosButton = [UIButton buttonWithType:UIButtonTypeSystem];
    _aimPosButton.frame = CGRectMake(CGRectGetMaxX(_aimbotButton.frame) + kAuxGap, _aimbotButton.frame.origin.y, kAuxButtonSize, kAuxButtonSize);
    _aimPosButton.backgroundColor = [UIColor colorWithRed:0.08f green:0.11f blue:0.15f alpha:0.78f];
    _aimPosButton.layer.cornerRadius = kAuxButtonSize / 2.0f;
    _aimPosButton.layer.borderWidth = 1.0f;
    _aimPosButton.layer.borderColor = [UIColor colorWithWhite:1.0f alpha:0.20f].CGColor;
    _aimPosButton.layer.shadowColor = [UIColor blackColor].CGColor;
    _aimPosButton.layer.shadowOpacity = 0.28f;
    _aimPosButton.layer.shadowRadius = 6.0f;
    _aimPosButton.layer.shadowOffset = CGSizeMake(0.0f, 3.0f);
    _aimPosButton.titleLabel.font = [UIFont boldSystemFontOfSize:11.0f];
    [_aimPosButton setTitle:MD_OBF_STR("HEAD") forState:UIControlStateNormal];
    [_secureCanvas addSubview:_aimPosButton];

    [self loadMenuButtonPosition];
    [self refreshAllButtonTitles];
}

- (void)updateVisibility {
    if (![NSThread isMainThread]) return;
    BOOL isStreamer = ESPPrefsBool(MD_OBF_STR("StreamerMode"), NO);
    if (_appliedStreamerMode != isStreamer) {
        _appliedStreamerMode = isStreamer;
        [_menuButton removeFromSuperview];
        [_aimbotButton removeFromSuperview];
        [_aimPosButton removeFromSuperview];

        _secureTextField.secureTextEntry = isStreamer;
        [_secureTextField setNeedsLayout];
        [_secureTextField layoutIfNeeded];

        _secureCanvas = _secureTextField.subviews.firstObject ?: _secureTextField;
        _secureCanvas.userInteractionEnabled = NO;

        [_secureCanvas addSubview:_menuButton];
        [_secureCanvas addSubview:_aimbotButton];
        [_secureCanvas addSubview:_aimPosButton];
    }
    [self refreshButtonVisibility];
}

- (void)reloadFloatingAuxButtonsFromPrefs {
    [self refreshAllButtonTitles];
}

- (void)loadMenuButtonPosition {
    CGFloat x = ESPPrefsFloat(MD_OBF_STR("FloatingMenuBtnX"), 0.0f);
    CGFloat y = ESPPrefsFloat(MD_OBF_STR("FloatingMenuBtnY"), 0.0f);
    if (x > 0 || y > 0) _menuButton.frame = CGRectMake(x, y, kMenuButtonSize, kMenuButtonSize);

    CGFloat ax = ESPPrefsFloat(MD_OBF_STR("FloatingAimBtnX"), 0.0f);
    CGFloat ay = ESPPrefsFloat(MD_OBF_STR("FloatingAimBtnY"), 0.0f);
    if (ax > 0 || ay > 0) {
        _aimbotButton.frame = CGRectMake(ax, ay, kAuxButtonSize, kAuxButtonSize);
    } else {
        _aimbotButton.frame = CGRectMake(CGRectGetMaxX(_menuButton.frame) + kAuxGap, _menuButton.frame.origin.y, kAuxButtonSize, kAuxButtonSize);
    }

    CGFloat px = ESPPrefsFloat(MD_OBF_STR("FloatingAimPosBtnX"), 0.0f);
    CGFloat py = ESPPrefsFloat(MD_OBF_STR("FloatingAimPosBtnY"), 0.0f);
    if (px > 0 || py > 0) {
        _aimPosButton.frame = CGRectMake(px, py, kAuxButtonSize, kAuxButtonSize);
    } else {
        _aimPosButton.frame = CGRectMake(CGRectGetMaxX(_aimbotButton.frame) + kAuxGap, _aimbotButton.frame.origin.y, kAuxButtonSize, kAuxButtonSize);
    }
}

- (void)refreshButtonVisibility {
    if (![NSThread isMainThread]) {
        __weak __typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf refreshButtonVisibility];
        });
        return;
    }
    // No more "hide icon" feature — always show menu icon (unless global HideMenu1 / menu open).
    // One-time force-show for users stuck after older hide builds.
    if (!ESPPrefsBool(MD_OBF_STR("MenuIconForceShow_v3"), NO)) {
        ESPPrefsSetBool(MD_OBF_STR("ShowMenuIcon"), YES); // legacy key, keep true for old prefs
        ESPPrefsSetBool(MD_OBF_STR("LockMenuIcon"), NO);
        _menuButton.frame = CGRectMake(20, 100, kMenuButtonSize, kMenuButtonSize);
        ESPPrefsSetFloat(MD_OBF_STR("FloatingMenuBtnX"), 20.0f);
        ESPPrefsSetFloat(MD_OBF_STR("FloatingMenuBtnY"), 100.0f);
        ESPPrefsSetBool(MD_OBF_STR("MenuIconForceShow_v3"), YES);
        ESPPrefsSync();
    }

    if (_presentedModMenu || _isTransitioningMenu) {
        _menuButton.hidden = YES;
        _aimbotButton.hidden = YES;
        _aimPosButton.hidden = YES;
        return;
    }

    BOOL hideMenu = ESPPrefsBool(MD_OBF_STR("HideMenu1"), NO);
    int menuStyle = (int)ESPPrefsFloat(MD_OBF_STR("MenuLayoutStyle"), 0.0f); // 0 Pro, 1 Lite

    if (hideMenu) {
        _menuButton.hidden = YES;
        _aimbotButton.hidden = YES;
        _aimPosButton.hidden = YES;
        return;
    }

    // Always visible + tappable.
    _menuButton.hidden = NO;
    _menuButton.alpha = 1.0f;
    _menuButton.userInteractionEnabled = YES;
    if (_menuButton.frame.size.width < 8.0f || _menuButton.frame.size.height < 8.0f) {
        _menuButton.frame = CGRectMake(20, 100, kMenuButtonSize, kMenuButtonSize);
    }
    [self clampButton:_menuButton size:CGSizeMake(kMenuButtonSize, kMenuButtonSize)];

    if (menuStyle == 1) {
        _aimbotButton.hidden = YES;
        _aimPosButton.hidden = YES;
    } else {
        BOOL showAim = ESPPrefsBool(MD_OBF_STR("FloatAimBtn"), YES);
        BOOL showAimPos = ESPPrefsBool(MD_OBF_STR("FloatAimPosBtn"), YES);
        _aimbotButton.hidden = !showAim;
        _aimPosButton.hidden = !showAimPos;
        if (!_aimbotButton.hidden) _aimbotButton.alpha = 1.0f;
        if (!_aimPosButton.hidden) _aimPosButton.alpha = 1.0f;
    }

    if (_secureCanvas && _menuButton && _aimbotButton && _aimPosButton) {
        NSArray<UIView *> *sub = _secureCanvas.subviews;
        if (sub.count < 3 || sub[sub.count - 3] != _menuButton || sub[sub.count - 2] != _aimbotButton || sub[sub.count - 1] != _aimPosButton) {
            [_secureCanvas bringSubviewToFront:_menuButton];
            [_secureCanvas bringSubviewToFront:_aimbotButton];
            [_secureCanvas bringSubviewToFront:_aimPosButton];
        }
    }
}

- (void)refreshAllButtonTitles {
    if (![NSThread isMainThread]) {
        __weak __typeof(self) weakSelf = self;
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf refreshAllButtonTitles];
        });
        return;
    }
    BOOL silentOn = ESPPrefsBool(MD_OBF_STR("AimSilent"), NO);
    [_aimbotButton setTitleColor:(silentOn ? [UIColor greenColor] : [UIColor redColor]) forState:UIControlStateNormal];
    
    int aimPos = (int)ESPPrefsFloat(MD_OBF_STR("AimPos"), 0.0f);
    if (aimPos == 0) {
        [_aimPosButton setTitle:MD_OBF_STR("HEAD") forState:UIControlStateNormal];
        [_aimPosButton setTitleColor:[UIColor redColor] forState:UIControlStateNormal];
    } else if (aimPos == 1) {
        [_aimPosButton setTitle:MD_OBF_STR("NECK") forState:UIControlStateNormal];
        [_aimPosButton setTitleColor:[UIColor orangeColor] forState:UIControlStateNormal];
    } else {
        [_aimPosButton setTitle:MD_OBF_STR("BODY") forState:UIControlStateNormal];
        [_aimPosButton setTitleColor:[UIColor yellowColor] forState:UIControlStateNormal];
    }
    [self refreshButtonVisibility];
}

- (UIViewController *)viewControllerForView:(UIView *)view {
    UIResponder *r = view;
    while (r && ![r isKindOfClass:[UIViewController class]]) r = [r nextResponder];
    return [r isKindOfClass:[UIViewController class]] ? (UIViewController *)r : nil;
}

- (void)presentModMenu {
    if (_presentedModMenu || _isTransitioningMenu) return;
    UIViewController *parentVC = [self viewControllerForView:self];
    if (!parentVC) parentVC = self.window.rootViewController;
    if (!parentVC) return;

    ModMenuViewController *vc = [[ModMenuViewController alloc] init];
    vc.view.frame = self.bounds;
    __weak MenuView *wself = self;
    vc.onCloseBlock = ^{
        [wself dismissModMenu];
    };
    vc.onExitHUDRequested = ^{
        if (wself.onExitHUDRequested) wself.onExitHUDRequested();
    };
    _presentedModMenu = vc;
    [parentVC addChildViewController:vc];
    [self addSubview:vc.view];
    [vc didMoveToParentViewController:parentVC];
    [self bringSubviewToFront:vc.view];
    [vc animateIn];

    UIButton *menuBtn = _menuButton;
    UIButton *aimBtn = _aimbotButton;
    UIButton *posBtn = _aimPosButton;
    [UIView animateWithDuration:0.22
                          delay:0.0
                        options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
                         menuBtn.alpha = 0.0f;
                         menuBtn.transform = CGAffineTransformMakeScale(0.75f, 0.75f);
                         if (!aimBtn.hidden) {
                             aimBtn.alpha = 0.0f;
                             aimBtn.transform = CGAffineTransformMakeScale(0.75f, 0.75f);
                         }
                         if (!posBtn.hidden) {
                             posBtn.alpha = 0.0f;
                             posBtn.transform = CGAffineTransformMakeScale(0.75f, 0.75f);
                         }
                     } completion:^(BOOL finished) {
                         if (wself.presentedModMenu) {
                             menuBtn.hidden = YES;
                             aimBtn.hidden = YES;
                             posBtn.hidden = YES;
                         }
                         menuBtn.transform = CGAffineTransformIdentity;
                         aimBtn.transform = CGAffineTransformIdentity;
                         posBtn.transform = CGAffineTransformIdentity;
                     }];
}

- (void)dismissModMenuAnimated:(BOOL)animated {
    if (!_presentedModMenu || _isTransitioningMenu) return;
    ModMenuViewController *vc = _presentedModMenu;
    __weak MenuView *wself = self;

    void (^finishDismiss)(void) = ^{
        wself.presentedModMenu = nil;
        [vc willMoveToParentViewController:nil];
        [vc.view removeFromSuperview];
        [vc removeFromParentViewController];
        wself.isTransitioningMenu = NO;

        [wself reloadFloatingAuxButtonsFromPrefs];
        [wself refreshButtonVisibility];
        [wself.secureCanvas bringSubviewToFront:wself.menuButton];
        [wself.secureCanvas bringSubviewToFront:wself.aimbotButton];
        [wself.secureCanvas bringSubviewToFront:wself.aimPosButton];

        if (animated && !wself.menuButton.hidden) {
            wself.menuButton.alpha = 0.0f;
            wself.menuButton.transform = CGAffineTransformMakeScale(0.75f, 0.75f);
            [UIView animateWithDuration:0.28
                                  delay:0.0
                 usingSpringWithDamping:0.80f
                  initialSpringVelocity:0.6f
                                options:UIViewAnimationOptionAllowUserInteraction | UIViewAnimationOptionBeginFromCurrentState
                             animations:^{
                                 wself.menuButton.alpha = 1.0f;
                                 wself.menuButton.transform = CGAffineTransformIdentity;
                             } completion:nil];
        }
    };

    if (!animated) {
        finishDismiss();
        return;
    }

    _isTransitioningMenu = YES;
    [vc animateOutWithCompletion:finishDismiss];
}

- (void)dismissModMenu {
    [self dismissModMenuAnimated:YES];
}

- (void)showMenu {
    if (_presentedModMenu) return;
    [self presentModMenu];
}

- (void)hideMenu {
    if (_presentedModMenu) {
        [self dismissModMenuAnimated:NO];
    }
}

- (BOOL)handleTouchAtWindowPoint:(CGPoint)windowPoint phase:(UITouchPhase)phase pointerId:(NSInteger)pointerId {
    CGPoint local = self.window ? [self convertPoint:windowPoint fromView:self.window] : windowPoint;
    const CGFloat kInset = 16.0f;
    const CGFloat kDragThreshold = 10.0f;

    BOOL menuGloballyOff = ESPPrefsBool(MD_OBF_STR("HideMenu1"), NO) || (_presentedModMenu != nil) || _isTransitioningMenu;
    CGRect btnHit = CGRectInset(_menuButton.frame, -kInset, -kInset);
    BOOL insideBtn = !menuGloballyOff && !_menuButton.hidden && CGRectContainsPoint(btnHit, local);
    BOOL insideAim = !menuGloballyOff && !_aimbotButton.hidden && CGRectContainsPoint(CGRectInset(_aimbotButton.frame, -kInset, -kInset), local);
    BOOL insideAimPos = !menuGloballyOff && !_aimPosButton.hidden && CGRectContainsPoint(CGRectInset(_aimPosButton.frame, -kInset, -kInset), local);

    if (_presentedModMenu) {
        CGPoint inMenuView = [self convertPoint:local toView:_presentedModMenu.view];
        if ([_presentedModMenu handleTouchAtViewPoint:inMenuView phase:(NSInteger)phase pointerId:pointerId])
            return YES;
        return NO;
    }

    switch (phase) {
        case UITouchPhaseBegan: {
            if (_trackingPointerId != -1 && pointerId != _trackingPointerId) {
                [self resetTouchTrackingState];
            }
            if (insideBtn && !_touchOnButton) {
                _touchOnButton = YES; _buttonDragging = NO; _trackingPointerId = pointerId;
                _buttonDragStartCenter = _menuButton.center;
                _buttonDragStartPoint = local;
                return YES;
            }
            if (insideAim && !_touchOnAimbotButton) {
                _touchOnAimbotButton = YES; _aimbotButtonDragging = NO; _trackingPointerId = pointerId;
                _aimbotDragStartCenter = _aimbotButton.center;
                _aimbotDragStartPoint = local;
                return YES;
            }
            if (insideAimPos && !_touchOnAimPosButton) {
                _touchOnAimPosButton = YES; _aimPosButtonDragging = NO; _trackingPointerId = pointerId;
                _aimPosDragStartCenter = _aimPosButton.center;
                _aimPosDragStartPoint = local;
                return YES;
            }
            return NO;
        }
        case UITouchPhaseMoved: {
            [CATransaction begin];
            [CATransaction setDisableActions:YES];

            if (_touchOnButton && pointerId == _trackingPointerId) {
                BOOL lockIcon = ESPPrefsBool(MD_OBF_STR("LockMenuIcon"), NO);
                CGFloat dx = local.x - _buttonDragStartPoint.x;
                CGFloat dy = local.y - _buttonDragStartPoint.y;
                if (!lockIcon) {
                    if (!_buttonDragging && ((fabs(dx) + fabs(dy)) > kDragThreshold)) _buttonDragging = YES;
                    if (_buttonDragging) {
                        _menuButton.center = CGPointMake(_buttonDragStartCenter.x + dx, _buttonDragStartCenter.y + dy);
                        [self clampButton:_menuButton size:CGSizeMake(kMenuButtonSize, kMenuButtonSize)];
                    }
                }
                [CATransaction commit];
                return YES;
            }
            if (_touchOnAimbotButton && pointerId == _trackingPointerId) {
                CGFloat dx = local.x - _aimbotDragStartPoint.x;
                CGFloat dy = local.y - _aimbotDragStartPoint.y;
                if (!_aimbotButtonDragging && (fabs(dx) + fabs(dy) > kDragThreshold)) _aimbotButtonDragging = YES;
                if (_aimbotButtonDragging) {
                    _aimbotButton.center = CGPointMake(_aimbotDragStartCenter.x + dx, _aimbotDragStartCenter.y + dy);
                    [self clampButton:_aimbotButton size:CGSizeMake(kAuxButtonSize, kAuxButtonSize)];
                }
                [CATransaction commit];
                return YES;
            }
            if (_touchOnAimPosButton && pointerId == _trackingPointerId) {
                CGFloat dx = local.x - _aimPosDragStartPoint.x;
                CGFloat dy = local.y - _aimPosDragStartPoint.y;
                if (!_aimPosButtonDragging && (fabs(dx) + fabs(dy) > kDragThreshold)) _aimPosButtonDragging = YES;
                if (_aimPosButtonDragging) {
                    _aimPosButton.center = CGPointMake(_aimPosDragStartCenter.x + dx, _aimPosDragStartCenter.y + dy);
                    [self clampButton:_aimPosButton size:CGSizeMake(kAuxButtonSize, kAuxButtonSize)];
                }
                [CATransaction commit];
                return YES;
            }
            [CATransaction commit];
            return _touchOnButton || _touchOnAimbotButton || _touchOnAimPosButton;
        }
        case UITouchPhaseEnded:
        case UITouchPhaseCancelled: {
            if (_trackingPointerId == -1) return NO;
            if (pointerId != _trackingPointerId) {
                if (phase == UITouchPhaseCancelled) [self resetTouchTrackingState];
                return _touchOnButton || _touchOnAimbotButton || _touchOnAimPosButton;
            }

            if (_touchOnAimbotButton) {
                BOOL wasDrag = _aimbotButtonDragging;
                [self resetTouchTrackingState];
                if (wasDrag) {
                    ESPPrefsSetFloat(MD_OBF_STR("FloatingAimBtnX"), _aimbotButton.frame.origin.x);
                    ESPPrefsSetFloat(MD_OBF_STR("FloatingAimBtnY"), _aimbotButton.frame.origin.y);
                    ESPPrefsSync();
                } else {
                    BOOL on = ESPPrefsBool(MD_OBF_STR("AimSilent"), NO);
                    ESPPrefsSetBool(MD_OBF_STR("AimSilent"), !on);
                    [self refreshAllButtonTitles];
                    ESPSyncFromPrefs();
                }
                return YES;
            }

            if (_touchOnAimPosButton) {
                BOOL wasDrag = _aimPosButtonDragging;
                [self resetTouchTrackingState];
                if (wasDrag) {
                    ESPPrefsSetFloat(MD_OBF_STR("FloatingAimPosBtnX"), _aimPosButton.frame.origin.x);
                    ESPPrefsSetFloat(MD_OBF_STR("FloatingAimPosBtnY"), _aimPosButton.frame.origin.y);
                    ESPPrefsSync();
                } else {
                    int aimPos = (int)ESPPrefsFloat(MD_OBF_STR("AimPos"), 0.0f);
                    int menuStyle = (int)ESPPrefsFloat(MD_OBF_STR("MenuLayoutStyle"), 0.0f);
                    int maxPos = (menuStyle == 0) ? 3 : 2;
                    aimPos = (aimPos + 1) % maxPos;
                    ESPPrefsSetFloat(MD_OBF_STR("AimPos"), (float)aimPos);

                    [[NSNotificationCenter defaultCenter] postNotificationName:MD_OBF_STR("AimPosChangedNotification") object:nil];
                    [self refreshAllButtonTitles];
                    ESPSyncFromPrefs();
                }
                return YES;
            }

            if (_touchOnButton) {
                BOOL wasDrag = _buttonDragging;
                [self resetTouchTrackingState];
                if (!wasDrag) [self togglePanel];

                if (wasDrag) {
                    ESPPrefsSetFloat(MD_OBF_STR("FloatingMenuBtnX"), (float)_menuButton.frame.origin.x);
                    ESPPrefsSetFloat(MD_OBF_STR("FloatingMenuBtnY"), (float)_menuButton.frame.origin.y);
                    ESPPrefsSync();
                }
                return YES;
            }
            [self resetTouchTrackingState];
            return NO;
        }
        default: return NO;
    }
}

- (BOOL)handleTouchAtLocalPoint:(CGPoint)localPoint phase:(UITouchPhase)phase pointerId:(NSInteger)pointerId {
    if (self.window) {
        return [self handleTouchAtWindowPoint:[self convertPoint:localPoint toView:self.window] phase:phase pointerId:pointerId];
    }
    return [self handleTouchAtWindowPoint:localPoint phase:phase pointerId:pointerId];
}

- (void)togglePanel {
    if (_presentedModMenu) {
        [self dismissModMenu];
    } else {
        [self presentModMenu];
    }
}

- (void)dealloc {
    [_displayLink invalidate];
    _displayLink = nil;
    [[NSNotificationCenter defaultCenter] removeObserver:self];
}

@end