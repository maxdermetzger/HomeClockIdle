#import <UIKit/UIKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <rootless.h>

static NSString *const kPrefsPath = @"/var/mobile/Library/Preferences/com.example.homeclockidle.plist";
static const NSTimeInterval kDefaultIdleTimeout = 60.0;
static const NSTimeInterval kDismissCooldown = 0.6;

@interface HCIOverlayWindow : UIWindow
@property (nonatomic, copy) void (^onUserTouch)(void);
@end

@implementation HCIOverlayWindow
- (void)sendEvent:(UIEvent *)event {
    [super sendEvent:event];
    if (event.type == UIEventTypeTouches && self.onUserTouch) {
        for (UITouch *touch in event.allTouches) {
            if (touch.phase == UITouchPhaseBegan) {
                self.onUserTouch();
                break;
            }
        }
    }
}
@end

@interface HCIClockController : NSObject
@property (nonatomic, strong) NSTimer *idleTimer;
@property (nonatomic, strong) NSTimer *clockTickTimer;
@property (nonatomic, strong) HCIOverlayWindow *clockWindow;
@property (nonatomic, strong) UILabel *timeLabel;
@property (nonatomic, strong) UILabel *dateLabel;
@property (nonatomic, assign) NSTimeInterval idleTimeout;
@property (nonatomic, assign) NSTimeInterval lastToggleTime;
@property (nonatomic, assign) BOOL showingClock;
+ (instancetype)sharedInstance;
- (void)reloadSettings;
- (void)scheduleIdleTimer;
- (void)recordActivityFromTouch;
@end

@implementation HCIClockController

+ (instancetype)sharedInstance {
    static HCIClockController *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[self alloc] init];
    });
    return instance;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _idleTimeout = kDefaultIdleTimeout;
        _showingClock = NO;
        _lastToggleTime = 0;
        [self reloadSettings];
        [self scheduleIdleTimer];
    }
    return self;
}

- (void)reloadSettings {
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:ROOT_PATH_NS(kPrefsPath)];
    NSNumber *timeoutNum = prefs[@"IdleTimeout"];
    if ([timeoutNum respondsToSelector:@selector(doubleValue)] && timeoutNum.doubleValue >= 5.0) {
        self.idleTimeout = timeoutNum.doubleValue;
    } else {
        self.idleTimeout = kDefaultIdleTimeout;
    }
}

- (UIWindowScene *)activeWindowScene API_AVAILABLE(ios(13.0)) {
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *ws = (UIWindowScene *)scene;
            if (ws.activationState == UISceneActivationStateForegroundActive ||
                ws.activationState == UISceneActivationStateForegroundInactive) {
                return ws;
            }
        }
    }
    for (UIScene *scene in [UIApplication sharedApplication].connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            return (UIWindowScene *)scene;
        }
    }
    return nil;
}

- (void)ensureClockWindow {
    if (self.clockWindow) {
        UIWindowScene *ws = [self activeWindowScene];
        if (ws && self.clockWindow.windowScene != ws) {
            self.clockWindow.windowScene = ws;
        }
        return;
    }

    CGRect bounds = [UIScreen mainScreen].bounds;
    UIWindowScene *ws = [self activeWindowScene];
    HCIOverlayWindow *win = nil;
    if (ws) {
        win = [[HCIOverlayWindow alloc] initWithWindowScene:ws];
        win.frame = ws.coordinateSpace.bounds;
    } else {
        win = [[HCIOverlayWindow alloc] initWithFrame:bounds];
    }

    win.windowLevel = UIWindowLevelAlert + 200;
    win.backgroundColor = [UIColor blackColor];
    win.hidden = YES;

    UIViewController *vc = [[UIViewController alloc] init];
    vc.view.backgroundColor = [UIColor blackColor];

    UILabel *timeLbl = [[UILabel alloc] initWithFrame:CGRectMake(20, win.bounds.size.height * 0.28, win.bounds.size.width - 40, 180)];
    timeLbl.textColor = [UIColor whiteColor];
    timeLbl.textAlignment = NSTextAlignmentCenter;
    timeLbl.font = [UIFont monospacedDigitSystemFontOfSize:140 weight:UIFontWeightLight];
    timeLbl.adjustsFontSizeToFitWidth = YES;
    timeLbl.minimumScaleFactor = 0.4;

    UILabel *dateLbl = [[UILabel alloc] initWithFrame:CGRectMake(20, CGRectGetMaxY(timeLbl.frame) + 8, win.bounds.size.width - 40, 50)];
    dateLbl.textColor = [UIColor colorWithWhite:0.65 alpha:1.0];
    dateLbl.textAlignment = NSTextAlignmentCenter;
    dateLbl.font = [UIFont systemFontOfSize:28 weight:UIFontWeightMedium];

    [vc.view addSubview:timeLbl];
    [vc.view addSubview:dateLbl];
    win.rootViewController = vc;

    __weak typeof(self) weakSelf = self;
    win.onUserTouch = ^{
        [weakSelf hideClockOverlay];
    };

    self.timeLabel = timeLbl;
    self.dateLabel = dateLbl;
    self.clockWindow = win;
}

- (void)updateClockText {
    NSDate *now = [NSDate date];

    NSDateFormatter *timeFmt = [[NSDateFormatter alloc] init];
    timeFmt.locale = [NSLocale localeWithLocaleIdentifier:@"de_DE"];
    timeFmt.dateFormat = @"HH:mm";

    NSDateFormatter *dateFmt = [[NSDateFormatter alloc] init];
    dateFmt.locale = [NSLocale localeWithLocaleIdentifier:@"de_DE"];
    dateFmt.dateFormat = @"EEEE, d. MMMM";

    self.timeLabel.text = [timeFmt stringFromDate:now];
    self.dateLabel.text = [dateFmt stringFromDate:now];
}

- (void)showClockOverlay {
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (self.showingClock || (now - self.lastToggleTime) < kDismissCooldown) return;

    self.showingClock = YES;
    self.lastToggleTime = now;
    [self.idleTimer invalidate];
    self.idleTimer = nil;

    [self ensureClockWindow];
    [self updateClockText];
    self.clockWindow.hidden = NO;
    [self.clockWindow makeKeyAndVisible];

    [self.clockTickTimer invalidate];
    __weak typeof(self) weakSelf = self;
    NSTimer *tick = [NSTimer timerWithTimeInterval:5.0
                                           repeats:YES
                                             block:^(NSTimer * _Nonnull timer) {
        [weakSelf updateClockText];
    }];
    [[NSRunLoop mainRunLoop] addTimer:tick forMode:NSRunLoopCommonModes];
    self.clockTickTimer = tick;
}

- (void)hideClockOverlay {
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    if (!self.showingClock || (now - self.lastToggleTime) < kDismissCooldown) return;

    self.showingClock = NO;
    self.lastToggleTime = now;
    [self.clockTickTimer invalidate];
    self.clockTickTimer = nil;
    self.clockWindow.hidden = YES;

    [self scheduleIdleTimer];
}

- (void)scheduleIdleTimer {
    dispatch_async(dispatch_get_main_queue(), ^{
        [self.idleTimer invalidate];
        self.idleTimer = nil;
        if (self.showingClock) return;

        __weak typeof(self) weakSelf = self;
        NSTimer *timer = [NSTimer timerWithTimeInterval:self.idleTimeout
                                                repeats:NO
                                                  block:^(NSTimer * _Nonnull t) {
            [weakSelf showClockOverlay];
        }];
        [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
        self.idleTimer = timer;
    });
}

- (void)recordActivityFromTouch {
    if (self.showingClock) {
        [self hideClockOverlay];
    } else {
        [self scheduleIdleTimer];
    }
}

@end

%hook UIWindow

- (void)sendEvent:(UIEvent *)event {
    %orig;
    if (self == [HCIClockController sharedInstance].clockWindow) return;
    if (event.type == UIEventTypeTouches) {
        for (UITouch *touch in event.allTouches) {
            if (touch.phase == UITouchPhaseBegan) {
                [[HCIClockController sharedInstance] recordActivityFromTouch];
                break;
            }
        }
    }
}

%end

%hook SpringBoard

- (void)applicationDidFinishLaunching:(id)application {
    %orig;
    [[HCIClockController sharedInstance] reloadSettings];
    [[HCIClockController sharedInstance] scheduleIdleTimer];
}

%end

%ctor {
    @autoreleasepool {
        [HCIClockController sharedInstance];
    }
}
