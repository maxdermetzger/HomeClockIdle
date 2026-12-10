#import <UIKit/UIKit.h>
#import <CoreGraphics/CoreGraphics.h>
#import <Foundation/Foundation.h>
#import <objc/message.h>
#import <rootless.h>
#import <mach/mach.h>
#import <dlfcn.h>

static NSString *const kPrefsPath = @"/var/mobile/Library/Preferences/com.example.homeclockidle.plist";
static const NSTimeInterval kDefaultIdleTimeout = 60.0;
static NSString *const kDefaultClockBundleID = @"com.apple.mobiletimer";
static NSString *const kHomeBundleID = @"com.apple.Home";
static const NSTimeInterval kLaunchCooldown = 4.0;

typedef struct __IOHIDEventSystemClient *IOHIDEventSystemClientRef;
typedef struct __IOHIDEvent *IOHIDEventRef;
typedef void (*IOHIDEventSystemClientEventCallback)(void *target, void *refcon, void *queue, IOHIDEventRef event);

typedef IOHIDEventSystemClientRef (*HCI_IOHIDEventSystemClientCreate_t)(CFAllocatorRef allocator);
typedef void (*HCI_IOHIDEventSystemClientScheduleWithDispatchQueue_t)(IOHIDEventSystemClientRef client, dispatch_queue_t queue);
typedef void (*HCI_IOHIDEventSystemClientRegisterEventCallback_t)(IOHIDEventSystemClientRef client, IOHIDEventSystemClientEventCallback callback, void *target, void *refcon);

@interface HCIIdleController : NSObject
@property (nonatomic, strong) NSTimer *idleTimer;
@property (nonatomic, assign) NSTimeInterval idleTimeout;
@property (nonatomic, copy) NSString *clockBundleID;
@property (nonatomic, copy) NSString *clockURLScheme;
@property (nonatomic, assign) BOOL launchedClockByIdle;
@property (nonatomic, assign) NSTimeInterval lastAutomatedActionTime;
+ (instancetype)sharedInstance;
- (void)reloadSettings;
- (void)recordUserActivity;
- (void)scheduleIdleTimer;
@end

static BOOL HCIIsInCooldown(void) {
    HCIIdleController *ctrl = [HCIIdleController sharedInstance];
    NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
    return (now - ctrl.lastAutomatedActionTime) < kLaunchCooldown;
}

static void HCIStartAppWithBundleID(NSString *bundleID) {
    if (bundleID.length == 0) return;

    dispatch_async(dispatch_get_main_queue(), ^{
        Class fbServiceClass = NSClassFromString(@"FBSSystemService");
        id service = nil;
        if (fbServiceClass && [fbServiceClass respondsToSelector:@selector(sharedService)]) {
            service = ((id (*)(Class, SEL))objc_msgSend)(fbServiceClass, @selector(sharedService));
        }

        if (service && [service respondsToSelector:@selector(openApplication:options:withResult:)]) {
            NSDictionary *options = @{
                @"__FBSSystemServiceOpenOptionUnlockDevice": @YES
            };
            void (^resultBlock)(NSError *error) = ^(NSError *error) {
                if (error) {
                    NSLog(@"[HomeClockIdle] Fehler beim Starten von %@: %@", bundleID, error);
                }
            };
            ((void (*)(id, SEL, NSString *, NSDictionary *, id))objc_msgSend)(
                service,
                @selector(openApplication:options:withResult:),
                bundleID,
                options,
                resultBlock
            );
            return;
        }

        NSString *scheme = [HCIIdleController sharedInstance].clockURLScheme;
        if ([bundleID isEqualToString:kHomeBundleID]) {
            NSURL *homeURL = [NSURL URLWithString:@"com.apple.Home://"];
            if (homeURL && [[UIApplication sharedApplication] canOpenURL:homeURL]) {
                [[UIApplication sharedApplication] openURL:homeURL options:@{} completionHandler:nil];
            }
        } else if (scheme.length > 0) {
            NSURL *url = [NSURL URLWithString:[NSString stringWithFormat:@"%@://", scheme]];
            if (url && [[UIApplication sharedApplication] canOpenURL:url]) {
                [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
            }
        }
    });
}

static void HCIHandleHIDEvent(void *target, void *refcon, void *queue, IOHIDEventRef event) {
    if (!event) return;
    if (HCIIsInCooldown()) {
        return;
    }
    [[HCIIdleController sharedInstance] recordUserActivity];
}

@implementation HCIIdleController

+ (instancetype)sharedInstance {
    static HCIIdleController *instance = nil;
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
        _clockBundleID = [kDefaultClockBundleID copy];
        _clockURLScheme = @"";
        _launchedClockByIdle = NO;
        _lastAutomatedActionTime = 0;
        [self reloadSettings];
        [self setupHIDMonitoring];
        [self scheduleIdleTimer];
    }
    return self;
}

- (void)reloadSettings {
    NSString *resolvedPath = ROOT_PATH_NS(kPrefsPath);
    NSDictionary *prefs = [NSDictionary dictionaryWithContentsOfFile:resolvedPath];

    NSNumber *timeoutNum = prefs[@"IdleTimeout"];
    if ([timeoutNum respondsToSelector:@selector(doubleValue)] && timeoutNum.doubleValue >= 5.0) {
        self.idleTimeout = timeoutNum.doubleValue;
    } else {
        self.idleTimeout = kDefaultIdleTimeout;
    }

    NSString *bundleID = prefs[@"ClockBundleID"];
    if ([bundleID isKindOfClass:[NSString class]] && bundleID.length > 0) {
        self.clockBundleID = bundleID;
    } else {
        self.clockBundleID = kDefaultClockBundleID;
    }

    NSString *scheme = prefs[@"ClockURLScheme"];
    if ([scheme isKindOfClass:[NSString class]]) {
        self.clockURLScheme = scheme;
    } else {
        self.clockURLScheme = @"";
    }
}

- (void)setupHIDMonitoring {
    void *iokitHandle = dlopen("/System/Library/Frameworks/IOKit.framework/IOKit", RTLD_NOW);
    if (!iokitHandle) {
        NSLog(@"[HomeClockIdle] IOKit konnte nicht geladen werden.");
        return;
    }

    HCI_IOHIDEventSystemClientCreate_t createFn = (HCI_IOHIDEventSystemClientCreate_t)dlsym(iokitHandle, "IOHIDEventSystemClientCreate");
    HCI_IOHIDEventSystemClientScheduleWithDispatchQueue_t scheduleFn = (HCI_IOHIDEventSystemClientScheduleWithDispatchQueue_t)dlsym(iokitHandle, "IOHIDEventSystemClientScheduleWithDispatchQueue");
    HCI_IOHIDEventSystemClientRegisterEventCallback_t registerFn = (HCI_IOHIDEventSystemClientRegisterEventCallback_t)dlsym(iokitHandle, "IOHIDEventSystemClientRegisterEventCallback");

    if (!createFn || !scheduleFn || !registerFn) {
        NSLog(@"[HomeClockIdle] IOKit HIDEventSystemClient Symbole nicht verfügbar.");
        return;
    }

    IOHIDEventSystemClientRef client = createFn(kCFAllocatorDefault);
    if (!client) return;

    dispatch_queue_t hidQueue = dispatch_queue_create("com.example.homeclockidle.hid", DISPATCH_QUEUE_SERIAL);
    scheduleFn(client, hidQueue);
    registerFn(client, HCIHandleHIDEvent, (__bridge void *)self, NULL);
}

- (void)scheduleIdleTimer {
    [self.idleTimer invalidate];
    self.idleTimer = nil;

    __weak typeof(self) weakSelf = self;
    self.idleTimer = [NSTimer scheduledTimerWithTimeInterval:self.idleTimeout
                                                   repeats:NO
                                                     block:^(NSTimer * _Nonnull timer) {
        __strong typeof(weakSelf) strongSelf = weakSelf;
        if (!strongSelf) return;
        [strongSelf handleIdleTimeoutReached];
    }];
}

- (void)handleIdleTimeoutReached {
    if (HCIIsInCooldown()) {
        [self scheduleIdleTimer];
        return;
    }

    if (self.launchedClockByIdle) {
        return;
    }

    self.launchedClockByIdle = YES;
    self.lastAutomatedActionTime = [[NSDate date] timeIntervalSince1970];
    HCIStartAppWithBundleID(self.clockBundleID);
}

- (void)recordUserActivity {
    if (HCIIsInCooldown()) {
        return;
    }

    BOOL shouldReturnToHome = self.launchedClockByIdle;
    self.launchedClockByIdle = NO;

    [self scheduleIdleTimer];

    if (shouldReturnToHome) {
        self.lastAutomatedActionTime = [[NSDate date] timeIntervalSince1970];
        HCIStartAppWithBundleID(kHomeBundleID);
    }
}

@end

%hook SpringBoard

- (void)applicationDidFinishLaunching:(id)application {
    %orig;
    [HCIIdleController sharedInstance];
}

- (void)_handleSystemUIServiceWillLaunch {
    %orig;
    [[HCIIdleController sharedInstance] reloadSettings];
}

%end

%ctor {
    @autoreleasepool {
        [HCIIdleController sharedInstance];
    }
}
