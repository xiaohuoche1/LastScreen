// 回到刚才（LastScreen）0.1.14
//
// 这一版的原则：宁可什么都不显示，也不能把 SpringBoard 带走。
//  - 不用 block（全部 dispatch_*_f / target-action / NSTimer）
//  - 不用常量字符串字面量（改用 LSSTR 运行时构造，避免 __cfstring 段问题）
//  - 不碰 IOSurface / CARenderServer，截屏只用 _UICreateScreenUIImage
//  - 只挂 SpringBoard 现成的宿主窗口，不自建 UIWindow
//  - 连续 3 次异常启动后自动停用（保护模式），避免无限注销

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <math.h>
#import <stdarg.h>

#define LSSTR(s) [[NSString alloc] initWithBytes:(s) length:(sizeof(s) - 1) \
                                       encoding:NSUTF8StringEncoding]

static NSString *LSDomain(void) {
    return LSSTR("com.jiboteng.lastscreen");
}
static NSString *LSPrefsFilePath(void) {
    return LSSTR("/var/mobile/Library/Preferences/com.jiboteng.lastscreen.plist");
}
static NSString *LSDataDirectory(void) {
    return LSSTR("/var/mobile/Library/LastScreen");
}
static NSString *LSVersionString(void) {
    return LSSTR("0.1.14");
}
static NSString *LSProbeLogPath(void) {
    return LSSTR("/var/mobile/lastscreen-inject.log");
}

static BOOL gLSEnabled = YES;
static BOOL gLSCaptureEnabled = YES;
static BOOL gLSShowButton = YES;
static BOOL gLSBlurThumbnails = NO;
static NSTimeInterval gLSCaptureInterval = 5.0;
static NSTimeInterval gLSRetentionHours = 24.0;
static NSSet *gLSExcluded = nil;


static void LSEnsureDataDirectory(void);
static BOOL LSLaunchViaFrontBoard(NSString *bundleID);
static NSString *LSSafeFileName(NSString *bundleID);
static dispatch_queue_t LSCaptureQueue(void);
static void LSCaptureWorker(void *context);
static void LSApplyCaptureResult(void *context);
static void LSForceCaptureOff(void);

#pragma mark - 日志

static void LSAppendFile(NSString *path, NSString *text) {
    @try {
        NSFileManager *manager = [NSFileManager defaultManager];
        if (![manager fileExistsAtPath:path]) {
            [text writeToFile:path atomically:YES
                     encoding:NSUTF8StringEncoding error:nil];
            return;
        }
        NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
        if (!handle) return;
        [handle seekToEndOfFile];
        [handle writeData:[text dataUsingEncoding:NSUTF8StringEncoding]];
        [handle closeFile];
    } @catch (__unused NSException *exception) {
    }
}

static NSString *LSStamp(NSString *text) {
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.dateFormat = LSSTR("MM-dd HH:mm:ss");
    return [NSString stringWithFormat:LSSTR("[%@] %@\n"),
            [formatter stringFromDate:[NSDate date]], text];
}

static void LSLog(NSString *format, ...) {
    @try {
        va_list args;
        va_start(args, format);
        NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
        va_end(args);
        NSFileManager *manager = [NSFileManager defaultManager];
        NSString *dir = LSDataDirectory();
        if (![manager fileExistsAtPath:dir]) {
            [manager createDirectoryAtPath:dir withIntermediateDirectories:YES
                                attributes:nil error:nil];
        }
        LSAppendFile([dir stringByAppendingPathComponent:LSSTR("debug.log")],
                     LSStamp(line));
    } @catch (__unused NSException *exception) {
    }
}

#pragma mark - 启动保护

// SpringBoard 反复崩溃时自动停用，避免一直注销
static NSString *LSBootStatePath(void) {
    return [LSDataDirectory() stringByAppendingPathComponent:LSSTR("boot.plist")];
}

static int gLSBootStreak = 0;

static BOOL LSBootGuardAllowsRun(void) {
    @try {
        NSFileManager *manager = [NSFileManager defaultManager];
        NSString *dir = LSDataDirectory();
        if (![manager fileExistsAtPath:dir]) {
            [manager createDirectoryAtPath:dir withIntermediateDirectories:YES
                                attributes:nil error:nil];
        }
        NSDictionary *state = [NSDictionary dictionaryWithContentsOfFile:LSBootStatePath()];
        double last = 0.0;
        int count = 0;
        BOOL sameVersion = NO;
        if ([state isKindOfClass:[NSDictionary class]]) {
            id ver = [state objectForKey:LSSTR("ver")];
            sameVersion = [ver isKindOfClass:[NSString class]] &&
                          [ver isEqualToString:LSVersionString()];
            if (sameVersion) {
                last = [[state objectForKey:LSSTR("last")] doubleValue];
                count = [[state objectForKey:LSSTR("count")] intValue];
            }
        }
        double now = [[NSDate date] timeIntervalSince1970];
        count = (now - last < 60.0) ? count + 1 : 1;
        NSDictionary *next = [NSDictionary dictionaryWithObjectsAndKeys:
            [NSNumber numberWithInt:count], LSSTR("count"),
            [NSNumber numberWithDouble:now], LSSTR("last"),
            LSVersionString(), LSSTR("ver"), nil];
        [next writeToFile:LSBootStatePath() atomically:YES];
        gLSBootStreak = count;
        return count <= 2;
    } @catch (__unused NSException *exception) {
        return YES;
    }
}

static void LSMarkHealthy(void) {
    @try {
        NSDictionary *next = [NSDictionary dictionaryWithObjectsAndKeys:
            [NSNumber numberWithInt:0], LSSTR("count"),
            [NSNumber numberWithDouble:[[NSDate date] timeIntervalSince1970]],
            LSSTR("last"), LSVersionString(), LSSTR("ver"), nil];
        [next writeToFile:LSBootStatePath() atomically:YES];
    } @catch (__unused NSException *exception) {
    }
}

#pragma mark - 偏好

static id LSPrefValue(NSDictionary *filePrefs, NSString *key) {
    CFPropertyListRef value = NULL;
    @try {
        value = CFPreferencesCopyAppValue((__bridge CFStringRef)key,
                                         (__bridge CFStringRef)LSDomain());
    } @catch (__unused NSException *exception) {
        value = NULL;
    }
    if (value) return (__bridge_transfer id)value;
    return [filePrefs objectForKey:key];
}

static NSSet *LSParseExcluded(NSString *text) {
    NSMutableSet *set = [NSMutableSet set];
    if (![text isKindOfClass:[NSString class]]) return set;
    NSCharacterSet *separators =
        [NSCharacterSet characterSetWithCharactersInString:LSSTR(",;\n\r\t ")];
    NSArray *parts = [text componentsSeparatedByCharactersInSet:separators];
    NSUInteger i = 0;
    for (i = 0; i < [parts count]; i++) {
        NSString *part = [parts objectAtIndex:i];
        NSString *trimmed = [part stringByTrimmingCharactersInSet:
                             [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if ([trimmed length]) [set addObject:trimmed];
    }
    return set;
}

static NSString *LSDefaultExcluded(void) {
    return LSSTR("com.alipay.iphoneclient,com.unionpay.chsp,"
                 "com.agilebits.onepassword-ios,com.8bit.bitwarden,"
                 "com.google.Authenticator,com.microsoft.Authenticator,"
                 "com.apple.Passbook,com.apple.Preferences,com.apple.camera,"
                 "com.apple.springboard");
}

static void LSReloadPreferences(void) {
    @try {
        NSDictionary *filePrefs =
            [NSDictionary dictionaryWithContentsOfFile:LSPrefsFilePath()];
        if (![filePrefs isKindOfClass:[NSDictionary class]]) filePrefs = [NSDictionary dictionary];

        id enabled = LSPrefValue(filePrefs, LSSTR("enabled"));
        id showButton = LSPrefValue(filePrefs, LSSTR("showButton"));
        id blur = LSPrefValue(filePrefs, LSSTR("blurThumbnails"));
        id interval = LSPrefValue(filePrefs, LSSTR("captureInterval"));
        id retention = LSPrefValue(filePrefs, LSSTR("retentionHours"));
        id excluded = LSPrefValue(filePrefs, LSSTR("excludedBundleIDs"));
        id captureEnabled = LSPrefValue(filePrefs, LSSTR("captureEnabled"));

        gLSEnabled = [enabled isKindOfClass:[NSNumber class]] ? [enabled boolValue] : YES;
        gLSShowButton = [showButton isKindOfClass:[NSNumber class]] ? [showButton boolValue] : YES;
        gLSBlurThumbnails = [blur isKindOfClass:[NSNumber class]] ? [blur boolValue] : NO;
        gLSCaptureEnabled = [captureEnabled isKindOfClass:[NSNumber class]]
            ? [captureEnabled boolValue] : YES;

        double iv = [interval isKindOfClass:[NSNumber class]] ? [interval doubleValue] : 10.0;
        if (iv < 10.0) iv = 10.0;
        if (iv > 20.0) iv = 20.0;
        gLSCaptureInterval = iv;

        double rv = [retention isKindOfClass:[NSNumber class]] ? [retention doubleValue] : 24.0;
        if (rv < 1.0) rv = 1.0;
        if (rv > 72.0) rv = 72.0;
        gLSRetentionHours = rv;

        NSString *text = [excluded isKindOfClass:[NSString class]] ? excluded : LSDefaultExcluded();
        if (![text length]) text = LSDefaultExcluded();
        gLSExcluded = LSParseExcluded(text);
        if (!gLSExcluded) gLSExcluded = [NSSet set];
    } @catch (__unused NSException *exception) {
    }
}

#pragma mark - 锁屏状态（darwin notify，不碰 SBBacklightController）

static int LSLockToken(void) {
    static int token = 0;
    static int looked = 0;
    if (!looked) {
        looked = 1;
        int (*registerCheck)(const char *, int *) =
            (int (*)(const char *, int *))dlsym(RTLD_DEFAULT, "notify_register_check");
        if (registerCheck) registerCheck("com.apple.springboard.lockstate", &token);
    }
    return token;
}

static BOOL LSIsLocked(void) {
    @try {
        int token = LSLockToken();
        if (token == 0) return NO;
        uint64_t state = 0;
        int (*getState)(int, uint64_t *) =
            (int (*)(int, uint64_t *))dlsym(RTLD_DEFAULT, "notify_get_state");
        if (!getState) return NO;
        if (getState(token, &state) != 0) return NO;
        return state != 0;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

#pragma mark - 图片处理（不用 block）

static BOOL LSImageIsBlank(UIImage *image) {
    CGImageRef cgImage = [image CGImage];
    if (!cgImage) return YES;
    if (CGImageGetWidth(cgImage) < 2 || CGImageGetHeight(cgImage) < 2) return YES;
    uint32_t pixels[8 * 8];
    memset(pixels, 0, sizeof(pixels));
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (!space) return NO;
    CGContextRef context = CGBitmapContextCreate(pixels, 8, 8, 8, 8 * 4, space,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(space);
    if (!context) return NO;
    @try {
        CGContextDrawImage(context, CGRectMake(0, 0, 8, 8), cgImage);
    } @catch (__unused NSException *exception) {
    }
    CGContextRelease(context);
    uint64_t total = 0;
    int i = 0;
    for (i = 0; i < 64; i++) total += (pixels[i] & 0xFFFFFFu);
    return total < (uint64_t)(64 * 6);
}

static UIImage *LSDownscale(UIImage *image, CGFloat targetWidth) {
    if (!image) return nil;
    CGSize size = [image size];
    if (size.width < 1.0 || size.height < 1.0) return nil;
    CGFloat scale = targetWidth / size.width;
    if (scale >= 1.0) return image;
    CGSize target = CGSizeMake(targetWidth, size.height * scale);
    if (target.height < 1.0) return nil;
    UIImage *result = nil;
    UIGraphicsBeginImageContextWithOptions(target, YES, 1.0);
    @try {
        [image drawInRect:CGRectMake(0, 0, target.width, target.height)];
        result = UIGraphicsGetImageFromCurrentImageContext();
    } @catch (__unused NSException *exception) {
        result = nil;
    }
    UIGraphicsEndImageContext();
    return result;
}

static UIImage *LSPixelate(UIImage *image) {
    if (!image) return nil;
    UIImage *tiny = LSDownscale(image, 24.0);
    if (!tiny) return image;
    CGSize size = [image size];
    UIImage *result = nil;
    UIGraphicsBeginImageContextWithOptions(size, YES, 1.0);
    @try {
        CGContextRef ctx = UIGraphicsGetCurrentContext();
        if (ctx) CGContextSetInterpolationQuality(ctx, kCGInterpolationNone);
        [tiny drawInRect:CGRectMake(0, 0, size.width, size.height)];
        result = UIGraphicsGetImageFromCurrentImageContext();
    } @catch (__unused NSException *exception) {
        result = nil;
    }
    UIGraphicsEndImageContext();
    return result ? result : image;
}

static UIImage *LSCaptureScreen(void) {
    static void *symbol;
    static int looked = 0;
    if (!looked) {
        looked = 1;
        symbol = dlsym(RTLD_DEFAULT, "_UICreateScreenUIImage");
    }
    if (!symbol) return nil;
    UIImage *image = nil;
    @try {
        image = ((id (*)(void))symbol)();
    } @catch (__unused NSException *exception) {
        image = nil;
    }
    if (![image isKindOfClass:[UIImage class]]) return nil;
    return image;
}

#pragma mark - 透传容器

@interface LSPassthroughView : UIView
@end

@implementation LSPassthroughView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    @try {
        NSArray *subviews = [self subviews];
        NSInteger i = (NSInteger)[subviews count] - 1;
        for (; i >= 0; i--) {
            UIView *subview = [subviews objectAtIndex:(NSUInteger)i];
            if ([subview isHidden] || [subview alpha] < 0.01) continue;
            CGPoint local = [subview convertPoint:point fromView:self];
            if (![subview pointInside:local withEvent:event]) continue;
            UIView *hit = [subview hitTest:local withEvent:event];
            if (hit) return hit;
        }
    } @catch (__unused NSException *exception) {
    }
    return nil;
}
@end

/// 自建覆盖层窗口：只有命中按钮/面板才吃触摸，其余返回 nil 让事件落下去
@interface LSOverlayWindow : UIWindow
@end

@implementation LSOverlayWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    @try {
        NSArray *subviews = [self subviews];
        NSInteger i = (NSInteger)[subviews count] - 1;
        for (; i >= 0; i--) {
            UIView *subview = [subviews objectAtIndex:(NSUInteger)i];
            if ([subview isHidden] || [subview alpha] < 0.01) continue;
            CGPoint local = [subview convertPoint:point fromView:self];
            if (![subview pointInside:local withEvent:event]) continue;
            UIView *hit = [subview hitTest:local withEvent:event];
            if (hit) return hit;
        }
    } @catch (__unused NSException *exception) {
    }
    return nil;
}
@end

#pragma mark - 管理器

@interface LSManager : NSObject
+ (LSManager *)sharedManager;
- (void)start;
- (void)applyPreferences;
- (void)openPanel;
- (void)tick;
@end

@interface LSManager ()
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, strong) LSPassthroughView *buttonHostView;
@property (nonatomic, strong) LSOverlayWindow *overlayWindow;
@property (nonatomic, strong) UIButton *floatingButton;
@property (nonatomic, strong) UIView *panelContainer;
@property (nonatomic, strong) UIScrollView *panelScrollView;
@property (nonatomic, strong) UIView *panelGridView;
@property (nonatomic, strong) UILabel *panelEmptyLabel;
@property (nonatomic, strong) NSMutableDictionary *entries;
@property (nonatomic, strong) NSMutableDictionary *lastHashes;
@property (nonatomic, strong) NSArray *panelEntries;
@property (nonatomic, assign) NSTimeInterval lastCaptureAt;
@property (nonatomic, assign) BOOL panelOpen;
@property (nonatomic, assign) BOOL capturing;
@property (nonatomic, copy) NSString *pendingBundleID;
@property (nonatomic, copy) NSString *pendingName;
@property (nonatomic, assign) NSUInteger tickCount;
@property (nonatomic, assign) BOOL placedButton;
@property (nonatomic, assign) CGPoint buttonCenter;

- (BOOL)ensureOverlayWindow;
- (UIWindowScene *)mainWindowScene;
- (CGRect)screenBounds;
- (void)layoutOverlay;
- (void)ensureButtonViews;
- (void)attachOverlays;
- (CGRect)buttonBounds;
- (CGPoint)savedButtonCenter;
- (void)saveButtonCenter;
- (void)buttonTapped;
- (void)buttonPanned:(UIPanGestureRecognizer *)pan;
- (NSString *)entriesPath;
- (void)loadEntries;
- (void)saveEntries;
- (void)cleanupExpiredEntries;
- (void)deleteEntry:(NSString *)bundleID save:(BOOL)save;
- (NSArray *)sortedEntries;
- (NSString *)appDisplayName:(NSString *)bundleID;
- (NSString *)frontmostBundleID;
- (void)captureCurrentScreen;
- (void)performCapture;
- (void)rebuildPanelGrid;
- (void)backgroundTapped:(UITapGestureRecognizer *)gesture;
- (void)entryTapped:(UIButton *)sender;
- (void)entryLongPressed:(UILongPressGestureRecognizer *)gesture;
- (void)clearAllTapped;
- (void)closePanel;
- (void)hidePanelFast;
- (void)openAppPending;
- (void)restartTimer;
@end

@implementation LSManager

+ (LSManager *)sharedManager {
    static LSManager *manager = nil;
    if (!manager) manager = [[LSManager alloc] init];
    return manager;
}

- (id)init {
    self = [super init];
    if (self) {
        _entries = [[NSMutableDictionary alloc] init];
        _lastHashes = [[NSMutableDictionary alloc] init];
        _panelEntries = [NSArray array];
    }
    return self;
}

- (void)start {
    @try {
        LSEnsureDataDirectory();
        [self loadEntries];
        [self cleanupExpiredEntries];
        [self applyPreferences];
        [self.timer invalidate];
        self.timer = [[NSTimer alloc]
            initWithFireDate:[NSDate dateWithTimeIntervalSinceNow:5.0]
                    interval:1.0
                      target:self
                    selector:@selector(tick)
                    userInfo:nil
                     repeats:YES];
        [[NSRunLoop mainRunLoop] addTimer:self.timer forMode:NSRunLoopCommonModes];
        LSLog(LSSTR("start ok, interval %.0f retention %.0f"),
              gLSCaptureInterval, gLSRetentionHours);
    } @catch (__unused NSException *exception) {
        LSLog(LSSTR("start failed"));
    }
}

- (void)tick {
    @try {
        self.tickCount = self.tickCount + 1;
        if (self.tickCount == 30) LSMarkHealthy();
        if (self.tickCount == 20 || self.tickCount % 30 == 0) [self applyPreferences];
        [self attachOverlays];
        if (!gLSEnabled || !gLSCaptureEnabled || self.panelOpen || self.capturing) return;
        if (self.tickCount < 20) return;
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if (now - self.lastCaptureAt < gLSCaptureInterval) return;
        self.lastCaptureAt = now;
        [self captureCurrentScreen];
    } @catch (__unused NSException *exception) {
        LSLog(LSSTR("tick exception"));
    }
}

#pragma mark 宿主窗口

- (NSArray *)allWindows {
    NSMutableArray *list = [NSMutableArray array];
    @try {
        NSArray *appWindows = [[UIApplication sharedApplication] windows];
        NSUInteger i = 0;
        for (i = 0; i < [appWindows count]; i++) {
            UIWindow *window = [appWindows objectAtIndex:i];
            if (window && ![list containsObject:window]) [list addObject:window];
        }
        NSSet *scenes = [[UIApplication sharedApplication] connectedScenes];
        NSArray *sceneList = [scenes allObjects];
        for (i = 0; i < [sceneList count]; i++) {
            id scene = [sceneList objectAtIndex:i];
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            NSArray *windows = [(UIWindowScene *)scene windows];
            NSUInteger j = 0;
            for (j = 0; j < [windows count]; j++) {
                UIWindow *window = [windows objectAtIndex:j];
                if (window && ![list containsObject:window]) [list addObject:window];
            }
        }
    } @catch (__unused NSException *exception) {
    }
    return list;
}

- (UIWindow *)hostWindow {
    UIWindow *best = nil;
    @try {
        CGRect screen = [[UIScreen mainScreen] bounds];
        CGFloat screenArea = CGRectGetWidth(screen) * CGRectGetHeight(screen);
        if (screenArea < 1.0) screenArea = 1.0;
        NSArray *windows = [self allWindows];
        CGFloat bestScore = -1.0;
        NSUInteger i = 0;
        for (i = 0; i < [windows count]; i++) {
            UIWindow *window = [windows objectAtIndex:i];
            if (!window || [window isHidden]) continue;
            if ([window alpha] <= 0.01) continue;
            CGFloat level = [window windowLevel];
            if (!isfinite(level) || level > 10000.0 || level < -1.0) continue;
            NSString *className = NSStringFromClass([window class]);
            if (!className) continue;
            if ([className rangeOfString:LSSTR("TouchVisualizer")].location != NSNotFound) continue;
            if ([className rangeOfString:LSSTR("TextEffects")].location != NSNotFound) continue;
            if ([className rangeOfString:LSSTR("Keyboard")].location != NSNotFound) continue;
            CGRect bounds = [window bounds];
            CGFloat area = CGRectGetWidth(bounds) * CGRectGetHeight(bounds);
            if (area < 1.0) continue;
            CGFloat score = (area / screenArea) * 1000.0 + level;
            if (score > bestScore) {
                bestScore = score;
                best = window;
            }
        }
    } @catch (__unused NSException *exception) {
        best = nil;
    }
    return best;
}

#pragma mark 覆盖层窗口

- (UIWindowScene *)mainWindowScene {
    UIWindowScene *fallback = nil;
    @try {
        UIScreen *screen = [UIScreen mainScreen];
        NSArray *scenes = [[[UIApplication sharedApplication] connectedScenes] allObjects];
        NSUInteger i = 0;
        for (i = 0; i < [scenes count]; i++) {
            id scene = [scenes objectAtIndex:i];
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            NSString *sceneName = NSStringFromClass([scene class]);
            if ([sceneName rangeOfString:LSSTR("Aperture")].location != NSNotFound) continue;
            if ([sceneName rangeOfString:LSSTR("Curtain")].location != NSNotFound) continue;
            UIWindowScene *windowScene = (UIWindowScene *)scene;
            id sceneScreen = [windowScene screen];
            if (!sceneScreen || sceneScreen != screen) continue;
            if (!fallback) fallback = windowScene;
            if ([scene activationState] == UISceneActivationStateForegroundActive) {
                return windowScene;
            }
        }
    } @catch (__unused NSException *exception) {
        fallback = nil;
    }
    return fallback;
}

- (BOOL)ensureOverlayWindow {
    @try {
        if (self.overlayWindow && [self.overlayWindow windowScene] &&
            ![self.overlayWindow isHidden]) {
            return YES;
        }
        UIWindowScene *scene = [self mainWindowScene];
        if (!scene) {
            LSLog(LSSTR("no main window scene yet"));
            return NO;
        }
        LSOverlayWindow *window = [[LSOverlayWindow alloc] initWithWindowScene:scene];
        [window setWindowLevel:100.0];
        [window setBackgroundColor:[UIColor clearColor]];
        [window setOpaque:NO];
        [window setHidden:NO];
        UIViewController *root = [[UIViewController alloc] init];
        [[root view] setBackgroundColor:[UIColor clearColor]];
        [window setRootViewController:root];
        self.overlayWindow = window;
        [self layoutOverlay];
        LSLog(LSSTR("overlay window scene=%@ frame=%@"),
              NSStringFromClass([scene class]), NSStringFromCGRect([window frame]));
        return YES;
    } @catch (__unused NSException *exception) {
        LSLog(LSSTR("overlay window exception"));
        return NO;
    }
}

- (CGRect)screenBounds {
    CGRect bounds = [[UIScreen mainScreen] bounds];
    if (CGRectGetWidth(bounds) < 1.0 || CGRectGetHeight(bounds) < 1.0) {
        UIWindowScene *scene = [self mainWindowScene];
        if (scene) bounds = [[scene coordinateSpace] bounds];
    }
    return bounds;
}

/// 关键：窗口平时只有按钮那么大，不做全屏，屏幕其余位置的触摸才不会被吞掉
- (void)layoutOverlay {
    @try {
        UIWindow *window = self.overlayWindow;
        if (!window) return;
        CGRect screen = [self screenBounds];
        if (CGRectGetWidth(screen) < 1.0) return;
        UIViewController *root = [window rootViewController];
        if (self.panelOpen && self.panelContainer) {
            [window setWindowLevel:2000.0];
            [window setFrame:screen];
            if (root) [[root view] setFrame:screen];
            if ([self.panelContainer superview] != window) {
                [self.panelContainer removeFromSuperview];
                [window addSubview:self.panelContainer];
            }
            [self.panelContainer setFrame:screen];
            [window bringSubviewToFront:self.panelContainer];
            return;
        }
        if (self.panelContainer && [self.panelContainer superview]) {
            [self.panelContainer removeFromSuperview];
        }
        if ([window windowLevel] > 200.0) [window setWindowLevel:100.0];
        CGFloat side = 58.0;
        CGPoint center = self.buttonCenter;
        center.x = MIN(MAX(center.x, side / 2.0), CGRectGetWidth(screen) - side / 2.0);
        center.y = MIN(MAX(center.y, side / 2.0 + 10.0), CGRectGetHeight(screen) - side / 2.0);
        self.buttonCenter = center;
        CGRect frame = CGRectMake(center.x - side / 2.0, center.y - side / 2.0, side, side);
        if (!CGRectEqualToRect([window frame], frame)) {
            [window setFrame:frame];
            if (root) [[root view] setFrame:CGRectMake(0, 0, side, side)];
        }
        if (self.buttonHostView) {
            [self.buttonHostView setFrame:CGRectMake(0, 0, side, side)];
            if ([self.buttonHostView superview] != window) {
                [self.buttonHostView removeFromSuperview];
                [window addSubview:self.buttonHostView];
            }
            [window bringSubviewToFront:self.buttonHostView];
        }
        if (self.floatingButton) {
            [self.floatingButton setCenter:CGPointMake(side / 2.0, side / 2.0)];
        }
    } @catch (__unused NSException *exception) {
        LSLog(LSSTR("layout exception"));
    }
}

#pragma mark 存储

- (NSString *)entriesPath {
    return [LSDataDirectory() stringByAppendingPathComponent:LSSTR("entries.plist")];
}

- (void)loadEntries {
    @try {
        NSDictionary *saved = [NSDictionary dictionaryWithContentsOfFile:[self entriesPath]];
        [self.entries removeAllObjects];
        if (![saved isKindOfClass:[NSDictionary class]]) return;
        NSArray *keys = [saved allKeys];
        NSUInteger i = 0;
        for (i = 0; i < [keys count]; i++) {
            NSString *bundleID = [keys objectAtIndex:i];
            id entry = [saved objectForKey:bundleID];
            if (![entry isKindOfClass:[NSDictionary class]]) continue;
            if (![[entry objectForKey:LSSTR("file")] isKindOfClass:[NSString class]]) continue;
            [self.entries setObject:entry forKey:bundleID];
        }
    } @catch (__unused NSException *exception) {
    }
}

- (void)saveEntries {
    @try {
        LSEnsureDataDirectory();
        [self.entries writeToFile:[self entriesPath] atomically:YES];
    } @catch (__unused NSException *exception) {
    }
}

- (void)cleanupExpiredEntries {
    NSTimeInterval cutoff = [[NSDate date] timeIntervalSince1970] - gLSRetentionHours * 3600.0;
    NSArray *keys = [self.entries allKeys];
    NSMutableArray *expired = [NSMutableArray array];
    NSUInteger i = 0;
    for (i = 0; i < [keys count]; i++) {
        NSString *bundleID = [keys objectAtIndex:i];
        NSDictionary *entry = [self.entries objectForKey:bundleID];
        NSNumber *timestamp = [entry objectForKey:LSSTR("timestamp")];
        if (![timestamp isKindOfClass:[NSNumber class]] || [timestamp doubleValue] < cutoff) {
            [expired addObject:bundleID];
        }
    }
    if (![expired count]) return;
    for (i = 0; i < [expired count]; i++) {
        [self deleteEntry:[expired objectAtIndex:i] save:NO];
    }
    [self saveEntries];
}

- (void)deleteEntry:(NSString *)bundleID save:(BOOL)save {
    NSDictionary *entry = [self.entries objectForKey:bundleID];
    NSString *file = [entry objectForKey:LSSTR("file")];
    if ([file isKindOfClass:[NSString class]]) {
        [[NSFileManager defaultManager]
            removeItemAtPath:[LSDataDirectory() stringByAppendingPathComponent:file]
                       error:nil];
    }
    [self.entries removeObjectForKey:bundleID];
    [self.lastHashes removeObjectForKey:bundleID];
    if (save) [self saveEntries];
}

static NSInteger LSCompareEntry(id left, id right, void *context) {
    double a = [[left objectForKey:LSSTR("timestamp")] doubleValue];
    double b = [[right objectForKey:LSSTR("timestamp")] doubleValue];
    if (a < b) return NSOrderedDescending;
    if (a > b) return NSOrderedAscending;
    return NSOrderedSame;
}

- (NSArray *)sortedEntries {
    NSMutableArray *list = [NSMutableArray array];
    NSArray *keys = [self.entries allKeys];
    NSUInteger i = 0;
    for (i = 0; i < [keys count]; i++) {
        NSString *bundleID = [keys objectAtIndex:i];
        NSMutableDictionary *entry =
            [NSMutableDictionary dictionaryWithDictionary:[self.entries objectForKey:bundleID]];
        [entry setObject:bundleID forKey:LSSTR("bundleID")];
        [list addObject:entry];
    }
    return [list sortedArrayUsingFunction:LSCompareEntry context:NULL];
}

#pragma mark 前台 App

static id LSCallObject(id target, NSString *selectorName, id argument) {
    if (!target) return nil;
    SEL selector = NSSelectorFromString(selectorName);
    if (![target respondsToSelector:selector]) return nil;
    id result = nil;
    @try {
        result = ((id (*)(id, SEL, id))[target methodForSelector:selector])(target, selector, argument);
    } @catch (__unused NSException *exception) {
        result = nil;
    }
    return result;
}

- (NSString *)appDisplayName:(NSString *)bundleID {
    NSString *name = nil;
    @try {
        Class proxyClass = NSClassFromString(LSSTR("LSApplicationProxy"));
        id proxy = LSCallObject(proxyClass, LSSTR("applicationProxyForIdentifier:"), bundleID);
        if (proxy) name = [proxy valueForKey:LSSTR("localizedName")];
    } @catch (__unused NSException *exception) {
        name = nil;
    }
    if ([name isKindOfClass:[NSString class]] && [name length]) return name;
    return bundleID;
}

- (NSString *)frontmostBundleID {
    @try {
        UIApplication *application = [UIApplication sharedApplication];
        SEL selector = NSSelectorFromString(LSSTR("_accessibilityFrontMostApplication"));
        if ([application respondsToSelector:selector]) {
            id front = ((id (*)(id, SEL))[application methodForSelector:selector])(application, selector);
            if (front) {
                NSString *bundleID = [front valueForKey:LSSTR("bundleIdentifier")];
                if ([bundleID isKindOfClass:[NSString class]] && [bundleID length]) return bundleID;
            }
        }
    } @catch (__unused NSException *exception) {
    }

    void *symbol = dlsym(RTLD_DEFAULT, "SBFrontmostApplicationDisplayIdentifier");
    if (symbol) {
        @try {
            CFStringRef value = ((CFStringRef (*)(void))symbol)();
            if (value) {
                NSString *bundleID = [(__bridge NSString *)value copy];
                if ([bundleID length]) return bundleID;
            }
        } @catch (__unused NSException *exception) {
        }
    }

    symbol = dlsym(RTLD_DEFAULT, "SBSCopyFrontmostApplicationDisplayIdentifier");
    if (symbol) {
        @try {
            CFStringRef value = ((CFStringRef (*)(void))symbol)();
            if (value) {
                NSString *bundleID = (__bridge_transfer NSString *)value;
                if ([bundleID length]) return bundleID;
            }
        } @catch (__unused NSException *exception) {
        }
    }
    return nil;
}

#pragma mark 抓图

- (void)captureCurrentScreen {
    @try {
        BOOL verbose = self.tickCount <= 12;
        if (LSIsLocked()) {
            if (verbose) LSLog(LSSTR("capture skip locked"));
            return;
        }
        NSString *bundleID = [self frontmostBundleID];
        if (![bundleID length]) {
            if (verbose) LSLog(LSSTR("capture skip no-bundle"));
            return;
        }
        if ([bundleID isEqualToString:LSSTR("com.apple.springboard")]) {
            if (verbose) LSLog(LSSTR("capture skip springboard"));
            return;
        }
        if ([gLSExcluded containsObject:bundleID]) {
            if (verbose) LSLog(LSSTR("capture skip excluded %@"), bundleID);
            return;
        }
        LSLog(LSSTR("capture start %@"), bundleID);

        self.capturing = YES;
        self.pendingBundleID = bundleID;
        self.pendingName = [self appDisplayName:bundleID];
        [self.buttonHostView setHidden:YES];
        [NSObject cancelPreviousPerformRequestsWithTarget:self
                                                 selector:@selector(performCapture)
                                                   object:nil];
        [self performSelector:@selector(performCapture) withObject:nil afterDelay:0.15];
    } @catch (__unused NSException *exception) {
        self.capturing = NO;
    }
}

- (void)performCapture {
    NSString *bundleID = self.pendingBundleID;
    NSString *name = self.pendingName;
    self.pendingBundleID = nil;
    self.pendingName = nil;
    self.capturing = NO;
    @try {
        UIImage *screenshot = LSCaptureScreen();
        LSLog(LSSTR("capture end %@ size=%.0fx%.0f"), bundleID,
              screenshot ? [screenshot size].width : 0.0,
              screenshot ? [screenshot size].height : 0.0);
        [self.buttonHostView setHidden:!gLSShowButton];
        if (!bundleID || !screenshot) return;
        NSDictionary *job = [[NSDictionary alloc] initWithObjectsAndKeys:
            screenshot, LSSTR("shot"),
            bundleID, LSSTR("bundle"),
            name ? name : bundleID, LSSTR("name"), nil];
        dispatch_async_f(LSCaptureQueue(), (void *)CFBridgingRetain(job), LSCaptureWorker);
    } @catch (__unused NSException *exception) {
        LSLog(LSSTR("capture exception"));
    }
}

#pragma mark 按钮

- (void)ensureButtonViews {
    if (!self.buttonHostView) {
        LSPassthroughView *host =
            [[LSPassthroughView alloc] initWithFrame:[[UIScreen mainScreen] bounds]];
        [host setBackgroundColor:[UIColor clearColor]];
        [host setUserInteractionEnabled:YES];
        self.buttonHostView = host;

        UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
        [button setFrame:CGRectMake(0, 0, 48, 48)];
        [button setBackgroundColor:[UIColor colorWithWhite:0 alpha:0.55]];
        [[button layer] setCornerRadius:24.0];
        [[button layer] setBorderWidth:1.0];
        [[button layer] setBorderColor:[UIColor colorWithWhite:1 alpha:0.35].CGColor];
        UIImage *icon = [UIImage systemImageNamed:LSSTR("arrow.uturn.backward")];
        if (icon) {
            [button setImage:icon forState:UIControlStateNormal];
            [button setTintColor:[UIColor whiteColor]];
        }
        [button addTarget:self action:@selector(buttonTapped)
         forControlEvents:UIControlEventTouchUpInside];
        UIPanGestureRecognizer *pan =
            [[UIPanGestureRecognizer alloc] initWithTarget:self
                                                    action:@selector(buttonPanned:)];
        [button addGestureRecognizer:pan];
        self.floatingButton = button;
    }
    if ([self.floatingButton superview] != self.buttonHostView) {
        [self.floatingButton removeFromSuperview];
        [self.buttonHostView addSubview:self.floatingButton];
    }
    if (!self.placedButton) {
        self.buttonCenter = [self savedButtonCenter];
        self.placedButton = YES;
    }
}

- (void)attachOverlays {
    @try {
        [self ensureButtonViews];
        BOOL ready = [self ensureOverlayWindow];
        BOOL shouldShow = gLSEnabled && gLSShowButton && !self.panelOpen && !self.capturing;
        if (self.buttonHostView) [self.buttonHostView setHidden:!shouldShow];
        [self layoutOverlay];
        if (self.tickCount <= 6) {
            UIWindow *window = self.overlayWindow;
            LSLog(LSSTR("attach tick=%lu ready=%d show=%d frame=%@"),
                  (unsigned long)self.tickCount, ready ? 1 : 0, shouldShow ? 1 : 0,
                  window ? NSStringFromCGRect([window frame]) : LSSTR("nil"));
        }
    } @catch (__unused NSException *exception) {
        LSLog(LSSTR("attach exception"));
    }
}

- (CGRect)buttonBounds {
    return [self screenBounds];
}

- (CGPoint)savedButtonCenter {
    CGRect bounds = [self buttonBounds];
    NSDictionary *saved = [NSDictionary dictionaryWithContentsOfFile:
        [LSDataDirectory() stringByAppendingPathComponent:LSSTR("button.plist")]];
    NSNumber *x = [saved objectForKey:LSSTR("x")];
    NSNumber *y = [saved objectForKey:LSSTR("y")];
    if ([x isKindOfClass:[NSNumber class]] && [y isKindOfClass:[NSNumber class]]) {
        CGFloat px = [x doubleValue];
        CGFloat py = [y doubleValue];
        px = MIN(MAX(px, 28.0), CGRectGetWidth(bounds) - 28.0);
        py = MIN(MAX(py, 70.0), CGRectGetHeight(bounds) - 50.0);
        return CGPointMake(px, py);
    }
    return CGPointMake(CGRectGetWidth(bounds) - 34.0, CGRectGetHeight(bounds) * 0.62);
}

- (void)saveButtonCenter {
    LSEnsureDataDirectory();
    NSDictionary *saved = [NSDictionary dictionaryWithObjectsAndKeys:
        [NSNumber numberWithDouble:self.buttonCenter.x], LSSTR("x"),
        [NSNumber numberWithDouble:self.buttonCenter.y], LSSTR("y"), nil];
    [saved writeToFile:[LSDataDirectory() stringByAppendingPathComponent:LSSTR("button.plist")]
            atomically:YES];
}

- (void)buttonTapped {
    [self openPanel];
}

- (void)buttonPanned:(UIPanGestureRecognizer *)pan {
    @try {
        if (self.panelOpen || !self.overlayWindow) return;
        CGPoint translation = [pan translationInView:self.overlayWindow];
        [pan setTranslation:CGPointZero inView:self.overlayWindow];
        CGRect screen = [self screenBounds];
        CGFloat side = 58.0;
        CGPoint center = self.buttonCenter;
        center.x += translation.x;
        center.y += translation.y;
        center.x = MIN(MAX(center.x, side / 2.0), CGRectGetWidth(screen) - side / 2.0);
        center.y = MIN(MAX(center.y, side / 2.0 + 10.0), CGRectGetHeight(screen) - side / 2.0);
        BOOL ended = ([pan state] == UIGestureRecognizerStateEnded ||
                      [pan state] == UIGestureRecognizerStateCancelled);
        if (ended) {
            center.x = center.x < CGRectGetWidth(screen) / 2.0
                ? 34.0 : CGRectGetWidth(screen) - 34.0;
        }
        self.buttonCenter = center;
        [self layoutOverlay];
        if (ended) [self saveButtonCenter];
    } @catch (__unused NSException *exception) {
    }
}

#pragma mark 面板

static NSString *LSRelativeTime(NSTimeInterval timestamp) {
    NSTimeInterval delta = [[NSDate date] timeIntervalSince1970] - timestamp;
    if (delta < 60) return LSSTR("刚刚");
    if (delta < 3600) {
        return [NSString stringWithFormat:LSSTR("%d 分钟前"), (int)(delta / 60)];
    }
    if (delta < 86400) {
        return [NSString stringWithFormat:LSSTR("%d 小时前"), (int)(delta / 3600)];
    }
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.dateFormat = LSSTR("M月d日 HH:mm");
    return [formatter stringFromDate:[NSDate dateWithTimeIntervalSince1970:timestamp]];
}

- (void)openPanel {
    if (!gLSEnabled || self.panelOpen) return;
    @try {
        [self loadEntries];
        [self cleanupExpiredEntries];
        self.panelOpen = YES;

        [self ensureOverlayWindow];
        UIWindow *host = self.overlayWindow;
        CGRect bounds = [self screenBounds];
        if (host) [host setFrame:bounds];

        UIView *container = [[UIView alloc] initWithFrame:bounds];
        [container setBackgroundColor:[UIColor colorWithWhite:0 alpha:0.45]];
        [container setAutoresizingMask:UIViewAutoresizingFlexibleWidth |
                                       UIViewAutoresizingFlexibleHeight];
        UITapGestureRecognizer *tap =
            [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(backgroundTapped:)];
        [container addGestureRecognizer:tap];

        CGFloat screenW = CGRectGetWidth(bounds);
        CGFloat screenH = CGRectGetHeight(bounds);
        CGFloat cardW = screenW * 0.92;
        if (cardW > 406.0) cardW = 406.0;
        CGFloat cardH = screenH * 0.68;
        if (cardH > 620.0) cardH = 620.0;
        UIView *card = [[UIView alloc] initWithFrame:CGRectMake(
            (screenW - cardW) / 2.0, (screenH - cardH) / 2.0, cardW, cardH)];
        [card setBackgroundColor:[UIColor systemBackgroundColor]];
        [[card layer] setCornerRadius:24.0];
        [card setClipsToBounds:YES];
        [container addSubview:card];

        CGFloat cardWidth = CGRectGetWidth([card bounds]);

        UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(20, 14, cardWidth - 160, 30)];
        [title setText:LSSTR("回到刚才")];
        [title setFont:[UIFont boldSystemFontOfSize:22]];
        [title setTextColor:[UIColor labelColor]];
        [card addSubview:title];

        UIButton *clear = [UIButton buttonWithType:UIButtonTypeSystem];
        [clear setFrame:CGRectMake(cardWidth - 128, 12, 64, 34)];
        [clear setTitle:LSSTR("清空") forState:UIControlStateNormal];
        [clear addTarget:self action:@selector(clearAllTapped) forControlEvents:UIControlEventTouchUpInside];
        [card addSubview:clear];

        UIButton *close = [UIButton buttonWithType:UIButtonTypeSystem];
        [close setFrame:CGRectMake(cardWidth - 56, 12, 44, 34)];
        [close setTitle:LSSTR("✕") forState:UIControlStateNormal];
        [close addTarget:self action:@selector(closePanel) forControlEvents:UIControlEventTouchUpInside];
        [card addSubview:close];

        UILabel *hint = [[UILabel alloc] initWithFrame:CGRectMake(20, 46, cardWidth - 40, 20)];
        [hint setText:LSSTR("点图回到那个 App · 长按删除 · 截图只存本机")];
        [hint setFont:[UIFont systemFontOfSize:12]];
        [hint setTextColor:[UIColor secondaryLabelColor]];
        [card addSubview:hint];

        UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:CGRectMake(
            0, 74, cardWidth, CGRectGetHeight([card bounds]) - 74)];
        [scroll setAlwaysBounceVertical:YES];
        [card addSubview:scroll];
        self.panelScrollView = scroll;

        UIView *grid = [[UIView alloc] initWithFrame:[scroll bounds]];
        [scroll addSubview:grid];
        self.panelGridView = grid;

        UILabel *empty = [[UILabel alloc] initWithFrame:CGRectMake(24, 60, cardWidth - 48, 80)];
        [empty setText:gLSCaptureEnabled
            ? LSSTR("还没有记录。\n打开任意 App 用几秒，再回来点这里。")
            : LSSTR("自动截屏现在是关着的，所以没有记录。\n设置 → 回到刚才 → 排障 → 打开「自动截屏」")];
        [empty setNumberOfLines:0];
        [empty setTextAlignment:NSTextAlignmentCenter];
        [empty setTextColor:[UIColor secondaryLabelColor]];
        [empty setFont:[UIFont systemFontOfSize:15]];
        [scroll addSubview:empty];
        self.panelEmptyLabel = empty;

        self.panelContainer = container;
        [self rebuildPanelGrid];

        if (host) {
            [host addSubview:container];
            [container setFrame:[host bounds]];
            [self layoutOverlay];
        }
        [self.buttonHostView setHidden:YES];
        LSLog(LSSTR("panel open, entries=%lu host=%@"),
              (unsigned long)[self.entries count],
              host ? NSStringFromClass([host class]) : LSSTR("nil"));
    } @catch (__unused NSException *exception) {
        self.panelOpen = NO;
        LSLog(LSSTR("panel open exception"));
    }
}

- (void)backgroundTapped:(UITapGestureRecognizer *)gesture {
    @try {
        CGPoint point = [gesture locationInView:self.panelContainer];
        NSArray *subviews = [self.panelContainer subviews];
        NSUInteger i = 0;
        for (i = 0; i < [subviews count]; i++) {
            UIView *subview = [subviews objectAtIndex:i];
            if (CGRectContainsPoint([subview frame], point)) return;
        }
    } @catch (__unused NSException *exception) {
    }
    [self closePanel];
}

- (void)rebuildPanelGrid {
    @try {
        NSArray *old = [[self.panelGridView subviews] copy];
        NSUInteger i = 0;
        for (i = 0; i < [old count]; i++) [[old objectAtIndex:i] removeFromSuperview];

        self.panelEntries = [self sortedEntries];
        [self.panelEmptyLabel setHidden:[self.panelEntries count] > 0];

        CGFloat width = CGRectGetWidth([self.panelScrollView bounds]);
        if (width < 1.0) width = CGRectGetWidth([self screenBounds]) - 64.0;
        CGFloat padding = 14.0;
        CGFloat spacing = 10.0;
        CGFloat columns = 3.0;
        CGFloat cellWidth = (width - padding * 2.0 - spacing * (columns - 1.0)) / columns;
        CGFloat imageHeight = cellWidth * 1.45;
        CGFloat cellHeight = imageHeight + 38.0;
        NSUInteger total = [self.panelEntries count];

        for (i = 0; i < total; i++) {
            NSDictionary *entry = [self.panelEntries objectAtIndex:i];
            NSUInteger row = i / 3;
            NSUInteger column = i % 3;
            NSUInteger inRow = total - row * 3;
            if (inRow > 3) inRow = 3;
            CGFloat rowWidth = inRow * cellWidth + (inRow - 1) * spacing;
            CGFloat x = (width - rowWidth) / 2.0 + column * (cellWidth + spacing);
            CGFloat y = padding + row * (cellHeight + spacing);

            UIView *cell = [[UIView alloc] initWithFrame:CGRectMake(x, y, cellWidth, cellHeight)];
            [cell setTag:(NSInteger)i];

            UIImageView *imageView = [[UIImageView alloc] initWithFrame:
                CGRectMake(0, 0, cellWidth, imageHeight)];
            [imageView setContentMode:UIViewContentModeScaleAspectFill];
            [imageView setClipsToBounds:YES];
            [[imageView layer] setCornerRadius:10.0];
            [imageView setBackgroundColor:[UIColor secondarySystemBackgroundColor]];
            NSString *path = [LSDataDirectory()
                stringByAppendingPathComponent:[entry objectForKey:LSSTR("file")]];
            UIImage *image = [UIImage imageWithContentsOfFile:path];
            [imageView setImage:gLSBlurThumbnails ? LSPixelate(image) : image];
            [cell addSubview:imageView];

            UIButton *tap = [UIButton buttonWithType:UIButtonTypeCustom];
            [tap setFrame:[imageView frame]];
            [tap setTag:(NSInteger)i];
            [tap addTarget:self action:@selector(entryTapped:) forControlEvents:UIControlEventTouchUpInside];
            [cell addSubview:tap];

            UILabel *name = [[UILabel alloc] initWithFrame:
                CGRectMake(2, imageHeight + 4, cellWidth - 4, 16)];
            id entryName = [entry objectForKey:LSSTR("name")];
            [name setText:[entryName isKindOfClass:[NSString class]] ? entryName : [entry objectForKey:LSSTR("bundleID")]];
            [name setFont:[UIFont boldSystemFontOfSize:11.5]];
            [name setTextColor:[UIColor labelColor]];
            [name setLineBreakMode:NSLineBreakByTruncatingTail];
            [cell addSubview:name];

            UILabel *time = [[UILabel alloc] initWithFrame:
                CGRectMake(2, imageHeight + 20, cellWidth - 4, 14)];
            [time setText:LSRelativeTime([[entry objectForKey:LSSTR("timestamp")] doubleValue])];
            [time setFont:[UIFont systemFontOfSize:9.5]];
            [time setTextColor:[UIColor secondaryLabelColor]];
            [cell addSubview:time];

            UILongPressGestureRecognizer *press =
                [[UILongPressGestureRecognizer alloc] initWithTarget:self
                                                              action:@selector(entryLongPressed:)];
            [cell addGestureRecognizer:press];
            [self.panelGridView addSubview:cell];
        }

        NSUInteger rows = (total + 2) / 3;
        CGFloat contentHeight = padding * 2.0 +
            (rows ? rows * cellHeight + (rows - 1) * spacing : 0);
        [self.panelGridView setFrame:CGRectMake(0, 0, width, contentHeight)];
        [self.panelScrollView setContentSize:CGSizeMake(width, contentHeight)];
    } @catch (__unused NSException *exception) {
        LSLog(LSSTR("grid exception"));
    }
}

- (void)entryTapped:(UIButton *)sender {
    @try {
        NSInteger index = [sender tag];
        if (index < 0 || (NSUInteger)index >= [self.panelEntries count]) return;
        NSString *bundleID = [[self.panelEntries objectAtIndex:(NSUInteger)index]
                              objectForKey:LSSTR("bundleID")];
        self.pendingBundleID = bundleID;
        LSLog(LSSTR("tap %@"), bundleID);
        [self hidePanelFast];
        [self openAppPending];
    } @catch (__unused NSException *exception) {
    }
}

- (void)openAppPending {
    NSString *bundleID = self.pendingBundleID;
    self.pendingBundleID = nil;
    if (![bundleID length]) return;
    @try {
        [self.timer invalidate];
        self.timer = nil;
        if (self.overlayWindow) {
            [self.overlayWindow setWindowLevel:100.0];
            [self.overlayWindow setHidden:YES];
        }
        LSLog(LSSTR("open start %@"), bundleID);
        BOOL viaFrontBoard = LSLaunchViaFrontBoard(bundleID);
        LSLog(LSSTR("open frontboard=%d %@"), viaFrontBoard ? 1 : 0, bundleID);
        if (!viaFrontBoard) {
            Class workspaceClass = NSClassFromString(LSSTR("LSApplicationWorkspace"));
            id workspace = LSCallObject(workspaceClass, LSSTR("defaultWorkspace"), nil);
            LSCallObject(workspace, LSSTR("openApplicationWithBundleID:"), bundleID);
        }
        LSLog(LSSTR("open dispatched %@"), bundleID);
        [self performSelector:@selector(restartTimer) withObject:nil afterDelay:3.0];
    } @catch (__unused NSException *exception) {
        LSLog(LSSTR("open exception %@"), bundleID);
    }
}

- (void)restartTimer {
    if (self.timer) return;
    self.overlayWindow = nil;
    [self start];
}

- (void)entryLongPressed:(UILongPressGestureRecognizer *)gesture {
    if ([gesture state] != UIGestureRecognizerStateBegan) return;
    @try {
        NSInteger index = [[gesture view] tag];
        if (index < 0 || (NSUInteger)index >= [self.panelEntries count]) return;
        NSString *bundleID = [[self.panelEntries objectAtIndex:(NSUInteger)index]
                              objectForKey:LSSTR("bundleID")];
        [self deleteEntry:bundleID save:YES];
        [self rebuildPanelGrid];
    } @catch (__unused NSException *exception) {
    }
}

- (void)clearAllTapped {
    @try {
        NSArray *keys = [[self.entries allKeys] copy];
        NSUInteger i = 0;
        for (i = 0; i < [keys count]; i++) {
            [self deleteEntry:[keys objectAtIndex:i] save:NO];
        }
        [self saveEntries];
        [self rebuildPanelGrid];
    } @catch (__unused NSException *exception) {
    }
}

- (void)hidePanelFast {
    @try {
        self.panelOpen = NO;
        self.capturing = NO;
        [self.panelContainer removeFromSuperview];
        self.panelContainer = nil;
        self.panelScrollView = nil;
        self.panelGridView = nil;
        self.panelEmptyLabel = nil;
        self.panelEntries = [NSArray array];
        if (self.overlayWindow) [self.overlayWindow setWindowLevel:100.0];
        [self layoutOverlay];
    } @catch (__unused NSException *exception) {
        self.panelOpen = NO;
    }
}

- (void)closePanel {
    if (!self.panelOpen) return;
    @try {
        self.panelOpen = NO;
        [self.panelContainer removeFromSuperview];
        self.panelContainer = nil;
        self.panelScrollView = nil;
        self.panelGridView = nil;
        self.panelEmptyLabel = nil;
        self.panelEntries = [NSArray array];
        [self applyPreferences];
        [self layoutOverlay];
    } @catch (__unused NSException *exception) {
        self.panelOpen = NO;
    }
}

- (void)applyPreferences {
    @try {
        LSReloadPreferences();
        [self ensureButtonViews];
        [self attachOverlays];
        if (!gLSEnabled && self.panelOpen) [self closePanel];
    } @catch (__unused NSException *exception) {
    }
}

@end

#pragma mark - 文件名

static NSString *LSSafeFileName(NSString *bundleID) {
    NSMutableString *name = [NSMutableString string];
    NSUInteger i = 0;
    for (i = 0; i < [bundleID length]; i++) {
        unichar c = [bundleID characterAtIndex:i];
        BOOL ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                  (c >= '0' && c <= '9') || c == '.' || c == '-' || c == '_';
        [name appendFormat:LSSTR("%C"), ok ? c : (unichar)'_'];
    }
    return [name stringByAppendingString:LSSTR(".jpg")];
}

static void LSEnsureDataDirectory(void) {
    @try {
        [[NSFileManager defaultManager] createDirectoryAtPath:LSDataDirectory()
                                 withIntermediateDirectories:YES
                                                  attributes:nil error:nil];
    } @catch (__unused NSException *exception) {
    }
}

#pragma mark - 入口

// SpringBoard 里同步调用 openApplicationWithBundleID: 会把主线程堵住十秒然后被 watchdog 杀掉，
// 所以优先走 FrontBoard（FBSSystemService）的异步 open，失败再回落到旧 API。
static BOOL LSLaunchViaFrontBoard(NSString *bundleID) {
    @try {
        Class serviceClass = NSClassFromString(LSSTR("FBSSystemService"));
        if (!serviceClass) return NO;
        SEL sharedSelector = NSSelectorFromString(LSSTR("sharedService"));
        if (![serviceClass respondsToSelector:sharedSelector]) return NO;
        id service = ((id (*)(id, SEL))[serviceClass methodForSelector:sharedSelector])
            (serviceClass, sharedSelector);
        if (!service) return NO;
        SEL openSelector = NSSelectorFromString(LSSTR("openApplication:options:withResult:"));
        if (![service respondsToSelector:openSelector]) return NO;
        NSDictionary *options = [NSDictionary dictionary];
        ((void (*)(id, SEL, id, id, id))[service methodForSelector:openSelector])
            (service, openSelector, bundleID, options, nil);
        return YES;
    } @catch (__unused NSException *exception) {
        return NO;
    }
}

static dispatch_queue_t LSCaptureQueue(void) {
    static dispatch_queue_t queue = NULL;
    if (!queue) {
        queue = dispatch_queue_create("com.jiboteng.lastscreen.capture", DISPATCH_QUEUE_SERIAL);
    }
    return queue;
}

// 后台：判黑、缩放、JPEG、写盘都在这里做，主线程只负责收结果
static void LSCaptureWorker(void *context) {
    @autoreleasepool {
        NSDictionary *job = (NSDictionary *)CFBridgingRelease(context);
        UIImage *shot = [job objectForKey:LSSTR("shot")];
        NSString *bundleID = [job objectForKey:LSSTR("bundle")];
        NSString *name = [job objectForKey:LSSTR("name")];
        if (![shot isKindOfClass:[UIImage class]] || ![bundleID length]) return;
        LSLog(LSSTR("cap work %@"), bundleID);
        if (LSImageIsBlank(shot)) {
            LSLog(LSSTR("blank frame for %@"), bundleID);
            return;
        }
        if ([gLSExcluded containsObject:bundleID]) return;
        UIImage *thumb = LSDownscale(shot, 360.0);
        if (!thumb) return;
        NSData *jpeg = UIImageJPEGRepresentation(thumb, 0.6);
        if (![jpeg length]) return;
        LSEnsureDataDirectory();
        NSString *file = LSSafeFileName(bundleID);
        NSString *path = [LSDataDirectory() stringByAppendingPathComponent:file];
        if (![jpeg writeToFile:path atomically:YES]) {
            LSLog(LSSTR("cap write failed %@"), bundleID);
            return;
        }
        NSDictionary *result = [[NSDictionary alloc] initWithObjectsAndKeys:
            bundleID, LSSTR("bundle"), name ? name : bundleID, LSSTR("name"),
            file, LSSTR("file"), nil];
        dispatch_async_f(dispatch_get_main_queue(), (void *)CFBridgingRetain(result),
                         LSApplyCaptureResult);
    }
}

static void LSApplyCaptureResult(void *context) {
    NSDictionary *result = (NSDictionary *)CFBridgingRelease(context);
    @try {
        LSManager *manager = [LSManager sharedManager];
        NSString *bundleID = [result objectForKey:LSSTR("bundle")];
        NSString *file = [result objectForKey:LSSTR("file")];
        if (![bundleID length] || ![file length]) return;
        if ([manager.entries objectForKey:bundleID] == nil) {
            NSString *path = [LSDataDirectory() stringByAppendingPathComponent:file];
            NSDictionary *attrs = [[NSFileManager defaultManager]
                attributesOfItemAtPath:path error:nil];
            if (![[attrs objectForKey:NSFileSize] isKindOfClass:[NSNumber class]]) return;
        }
        NSDictionary *entry = [NSDictionary dictionaryWithObjectsAndKeys:
            [result objectForKey:LSSTR("name")], LSSTR("name"),
            file, LSSTR("file"),
            [NSNumber numberWithDouble:[[NSDate date] timeIntervalSince1970]], LSSTR("timestamp"),
            nil];
        [manager.entries setObject:entry forKey:bundleID];
        [manager cleanupExpiredEntries];
        [manager saveEntries];
        LSLog(LSSTR("saved %@"), bundleID);
    } @catch (__unused NSException *exception) {
        LSLog(LSSTR("apply exception"));
    }
}

static void LSForceCaptureOff(void) {
    @try {
        CFPreferencesSetAppValue((__bridge CFStringRef)LSSTR("captureEnabled"),
                                 kCFBooleanFalse,
                                 (__bridge CFStringRef)LSDomain());
        CFPreferencesAppSynchronize((__bridge CFStringRef)LSDomain());
        NSMutableDictionary *prefs = [NSMutableDictionary dictionaryWithContentsOfFile:
            LSPrefsFilePath()];
        if (![prefs isKindOfClass:[NSMutableDictionary class]]) prefs = [NSMutableDictionary dictionary];
        [prefs setObject:[NSNumber numberWithBool:NO] forKey:LSSTR("captureEnabled")];
        [prefs writeToFile:LSPrefsFilePath() atomically:YES];
        gLSCaptureEnabled = NO;
        LSLog(LSSTR("auto capture off after repeated crashes"));
    } @catch (__unused NSException *exception) {
    }
}

static void LSStartMain(void *context) {
    @try {
        [[LSManager sharedManager] start];
    } @catch (__unused NSException *exception) {
        LSLog(LSSTR("start main exception"));
    }
}

static void LSOpenPanelMain(void *context) {
    @try {
        [[LSManager sharedManager] openPanel];
    } @catch (__unused NSException *exception) {
    }
}

static void LSRefreshMain(void *context) {
    @try {
        [[LSManager sharedManager] applyPreferences];
    } @catch (__unused NSException *exception) {
    }
}

static void LSPrefsChangedCallback(CFNotificationCenterRef center,
                                   void *observer,
                                   CFStringRef name,
                                   const void *object,
                                   CFDictionaryRef userInfo) {
    dispatch_async_f(dispatch_get_main_queue(), NULL, LSRefreshMain);
}

static void LSOpenPanelCallback(CFNotificationCenterRef center,
                                void *observer,
                                CFStringRef name,
                                const void *object,
                                CFDictionaryRef userInfo) {
    dispatch_async_f(dispatch_get_main_queue(), NULL, LSOpenPanelMain);
}

static CFStringRef LSCFString(const char *text) {
    return CFStringCreateWithCString(NULL, text, kCFStringEncodingUTF8);
}

%ctor {
    @autoreleasepool {
        NSString *bundleID = [[NSBundle mainBundle] bundleIdentifier];
        if (![bundleID length]) bundleID = LSSTR("unknown");

        LSAppendFile(LSProbeLogPath(), LSStamp([NSString stringWithFormat:
            LSSTR("dylib loaded into %@ (iOS %@)"), bundleID,
            [[UIDevice currentDevice] systemVersion]]));
        LSLog(LSSTR("loaded via %@"), bundleID);

        if (![bundleID isEqualToString:LSSTR("com.apple.springboard")]) return;

        if (!LSBootGuardAllowsRun()) {
            LSLog(LSSTR("safety mode: disabled after repeated crashes"));
            return;
        }

        LSReloadPreferences();
        if (gLSBootStreak >= 2 && gLSCaptureEnabled) {
            LSForceCaptureOff();
        }

        static CFStringRef prefsName;
        static CFStringRef openName;
        if (!prefsName) prefsName = LSCFString("com.jiboteng.lastscreen/preferences.changed");
        if (!openName) openName = LSCFString("com.jiboteng.lastscreen/openPanel");
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        NULL, LSPrefsChangedCallback, prefsName, NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        NULL, LSOpenPanelCallback, openName, NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);

        dispatch_async_f(dispatch_get_main_queue(), NULL, LSStartMain);
    }
}
