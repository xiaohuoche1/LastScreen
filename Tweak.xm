#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <math.h>
#import <stdarg.h>

// 回到刚才（LastScreen）
// 只注入 SpringBoard。App 在前台时，按间隔把它最后的画面缩小存一份（只存本机）。
// 点屏幕边的悬浮按钮，看每个 App 上次的样子，点图直接跳回去。
//
// 覆盖层不再自己建 UIWindow —— 早期在 %ctor 里建窗，SpringBoard 还没有
// windowScene，窗口建出来不显示，表现就是「开了没有悬浮按钮、点面板没反应」。
// 现在改成把透明视图挂到 SpringBoard 现成的宿主窗口上，每秒校正一次。

static NSString * const kLSPreferencesDomain = @"com.jiboteng.lastscreen";
static NSString * const kLSPreferencesPath =
    @"/var/mobile/Library/Preferences/com.jiboteng.lastscreen.plist";
static NSString * const kLSPreferencesNotification =
    @"com.jiboteng.lastscreen/preferences.changed";
static NSString * const kLSOpenPanelNotification =
    @"com.jiboteng.lastscreen/openPanel";
static NSString * const kLSDataDirectory = @"/var/mobile/Library/LastScreen";
static NSString * const kLSDefaultExcluded =
    @"com.alipay.iphoneclient,com.unionpay.chsp,"
     "com.agilebits.onepassword-ios,com.8bit.bitwarden,"
     "com.google.Authenticator,com.microsoft.Authenticator,"
     "com.apple.Passbook,com.apple.Preferences,com.apple.camera,"
     "com.apple.springboard";

static NSString *LSDebugLogPath(void) {
    return [kLSDataDirectory stringByAppendingPathComponent:@"debug.log"];
}

// 轻量日志：写文件，方便真机上出问题时直接看
static void LSLog(NSString *format, ...) {
    va_list args;
    va_start(args, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:args];
    va_end(args);
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.dateFormat = @"MM-dd HH:mm:ss";
    NSString *stamped = [NSString stringWithFormat:@"[%@] %@\n",
        [formatter stringFromDate:[NSDate date]], line];
    NSFileManager *manager = [NSFileManager defaultManager];
    if (![manager fileExistsAtPath:kLSDataDirectory]) {
        [manager createDirectoryAtPath:kLSDataDirectory
           withIntermediateDirectories:YES attributes:nil error:nil];
    }
    NSString *path = LSDebugLogPath();
    NSDictionary *attributes = [manager attributesOfItemAtPath:path error:nil];
    if ([attributes fileSize] > 65536) {
        [stamped writeToFile:path atomically:YES encoding:NSUTF8StringEncoding
                       error:nil];
        return;
    }
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!handle) {
        [stamped writeToFile:path atomically:YES encoding:NSUTF8StringEncoding
                       error:nil];
        return;
    }
    @try {
        [handle seekToEndOfFile];
        [handle writeData:[stamped dataUsingEncoding:NSUTF8StringEncoding]];
        [handle closeFile];
    } @catch (__unused NSException *exception) {
    }
}

static BOOL gLSEnabled = YES;
static BOOL gLSShowButton = YES;
static BOOL gLSBlurThumbnails = NO;
static NSTimeInterval gLSCaptureInterval = 4.0;
static NSTimeInterval gLSRetentionHours = 24.0;
static NSSet<NSString *> *gLSExcluded = nil;

#pragma mark - Preferences

// 优先走 cfprefsd，读不到再退回直接读 plist：
// 设置 App 通过 cfprefsd 写盘有延迟，直接读文件常常读到空值，
// 表现为开关关不掉、滑杆改了没反应。
static id LSPrefValue(NSDictionary *filePrefs, NSString *key) {
    CFPropertyListRef value = CFPreferencesCopyAppValue(
        (__bridge CFStringRef)key, (__bridge CFStringRef)kLSPreferencesDomain);
    if (value) return (__bridge_transfer id)value;
    return filePrefs[key];
}

static NSSet<NSString *> *LSParseExcluded(NSString *text) {
    NSMutableSet *set = [NSMutableSet set];
    NSCharacterSet *separators =
        [NSCharacterSet characterSetWithCharactersInString:@",;\n\r\t "];
    for (NSString *part in [text componentsSeparatedByCharactersInSet:separators]) {
        NSString *trimmed =
            [part stringByTrimmingCharactersInSet:
                [NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (trimmed.length) [set addObject:trimmed];
    }
    return [set copy];
}

static void LSReloadPreferences(void) {
    NSDictionary *filePrefs =
        [NSDictionary dictionaryWithContentsOfFile:kLSPreferencesPath];
    if (![filePrefs isKindOfClass:[NSDictionary class]]) filePrefs = @{};

    id enabled = LSPrefValue(filePrefs, @"enabled");
    id showButton = LSPrefValue(filePrefs, @"showButton");
    id blur = LSPrefValue(filePrefs, @"blurThumbnails");
    id interval = LSPrefValue(filePrefs, @"captureInterval");
    id retention = LSPrefValue(filePrefs, @"retentionHours");
    id excluded = LSPrefValue(filePrefs, @"excludedBundleIDs");

    gLSEnabled = [enabled isKindOfClass:[NSNumber class]] ? [enabled boolValue] : YES;
    gLSShowButton =
        [showButton isKindOfClass:[NSNumber class]] ? [showButton boolValue] : YES;
    gLSBlurThumbnails = [blur isKindOfClass:[NSNumber class]] ? [blur boolValue] : NO;
    gLSCaptureInterval = [interval isKindOfClass:[NSNumber class]]
        ? MIN(MAX([interval doubleValue], 2.0), 15.0) : 4.0;
    gLSRetentionHours = [retention isKindOfClass:[NSNumber class]]
        ? MIN(MAX([retention doubleValue], 1.0), 72.0) : 24.0;
    gLSExcluded = LSParseExcluded(
        [excluded isKindOfClass:[NSString class]] && [excluded length]
            ? excluded : kLSDefaultExcluded);
}

#pragma mark - Small runtime helpers

static id LSCallObject(id target, NSString *selectorName, id argument) {
    if (!target) return nil;
    SEL selector = NSSelectorFromString(selectorName);
    if (![target respondsToSelector:selector]) return nil;
    @try {
        return ((id (*)(id, SEL, id))[target methodForSelector:selector])(
            target, selector, argument);
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

static id LSCallObject0(id target, NSString *selectorName) {
    if (!target) return nil;
    SEL selector = NSSelectorFromString(selectorName);
    if (![target respondsToSelector:selector]) return nil;
    @try {
        return ((id (*)(id, SEL))[target methodForSelector:selector])(target, selector);
    } @catch (__unused NSException *exception) {
        return nil;
    }
}

static BOOL LSBoolValue(id object, NSString *selectorName, BOOL fallback) {
    if (!object) return fallback;
    SEL selector = NSSelectorFromString(selectorName);
    if (![object respondsToSelector:selector]) return fallback;
    @try {
        BOOL (*imp)(id, SEL) =
            (BOOL (*)(id, SEL))[object methodForSelector:selector];
        return imp(object, selector);
    } @catch (__unused NSException *exception) {
        return fallback;
    }
}

#pragma mark - Lock state (darwin notify, 不碰 SBBacklightController)

// 启动期过早初始化 SBBacklightController 会把 SpringBoard 一起带走，
// 锁屏状态改用 darwin notify token 读，拿不到就当作没锁。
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
    int token = LSLockToken();
    if (token == 0) return NO;
    uint64_t state = 0;
    int (*getState)(int, uint64_t *) =
        (int (*)(int, uint64_t *))dlsym(RTLD_DEFAULT, "notify_get_state");
    if (!getState) return NO;
    if (getState(token, &state) != 0) return NO;
    return state != 0;
}

#pragma mark - Storage helpers

static NSString *LSEntriesPath(void) {
    return [kLSDataDirectory stringByAppendingPathComponent:@"entries.plist"];
}

static void LSEnsureDataDirectory(void) {
    [[NSFileManager defaultManager]
        createDirectoryAtPath:kLSDataDirectory
        withIntermediateDirectories:YES
        attributes:nil
        error:nil];
}

static NSString *LSSafeFileName(NSString *bundleID) {
    NSMutableString *name = [NSMutableString string];
    for (NSUInteger i = 0; i < bundleID.length; i++) {
        unichar c = [bundleID characterAtIndex:i];
        BOOL ok = (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') ||
                  (c >= '0' && c <= '9') || c == '.' || c == '-' || c == '_';
        [name appendFormat:@"%C", ok ? c : (unichar)'_'];
    }
    return [name stringByAppendingString:@".jpg"];
}

static NSString *LSRelativeTime(NSTimeInterval timestamp) {
    NSTimeInterval delta = [[NSDate date] timeIntervalSince1970] - timestamp;
    if (delta < 60) return @"刚刚";
    if (delta < 3600) return [NSString stringWithFormat:@"%d 分钟前",
                              (int)(delta / 60)];
    if (delta < 86400) return [NSString stringWithFormat:@"%d 小时前",
                               (int)(delta / 3600)];
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.dateFormat = @"M月d日 HH:mm";
    return [formatter stringFromDate:
        [NSDate dateWithTimeIntervalSince1970:timestamp]];
}

static UIImage *LSDownscaledImage(UIImage *image, CGFloat targetWidth) {
    if (!image || image.size.width <= 0) return nil;
    CGFloat scale = targetWidth / (image.size.width * image.scale);
    if (scale >= 1.0) return image;
    CGSize size = CGSizeMake(targetWidth,
        image.size.height * image.scale * scale);
    if (size.width < 1.0 || size.height < 1.0) return nil;
    UIGraphicsImageRendererFormat *format =
        [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1.0;
    format.opaque = YES;
    return [[[UIGraphicsImageRenderer alloc] initWithSize:size format:format]
        imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            [image drawInRect:CGRectMake(0, 0, size.width, size.height)];
        }];
}

static UIImage *LSPixelatedImage(UIImage *image) {
    if (!image) return nil;
    UIImage *tiny = LSDownscaledImage(image, 24.0);
    if (!tiny) return image;
    CGSize size = image.size;
    UIGraphicsImageRendererFormat *format =
        [UIGraphicsImageRendererFormat defaultFormat];
    format.scale = 1.0;
    format.opaque = YES;
    return [[[UIGraphicsImageRenderer alloc] initWithSize:size format:format]
        imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            CGContextSetInterpolationQuality(ctx.CGContext,
                                             kCGInterpolationNone);
            [tiny drawInRect:CGRectMake(0, 0, size.width, size.height)];
        }];
}

#pragma mark - Screen capture

// 判断画面是不是全黑（银行 / 视频 DRM 页面系统会给纯黑画面），
// 全黑就当这一帧没拿到，不要覆盖掉之前那张好画面。
static BOOL LSImageIsBlank(UIImage *image) {
    CGImageRef cgImage = image.CGImage;
    if (!cgImage) return YES;
    if (CGImageGetWidth(cgImage) < 2 || CGImageGetHeight(cgImage) < 2) return YES;
    uint32_t pixels[8 * 8] = {0};
    CGColorSpaceRef space = CGColorSpaceCreateDeviceRGB();
    if (!space) return NO;
    CGContextRef context = CGBitmapContextCreate(
        pixels, 8, 8, 8, 8 * 4, space,
        kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
    CGColorSpaceRelease(space);
    if (!context) return NO;
    CGContextSetInterpolationQuality(context, kCGInterpolationLow);
    @try {
        CGContextDrawImage(context, CGRectMake(0, 0, 8, 8), cgImage);
    } @catch (__unused NSException *exception) {
    }
    CGContextRelease(context);
    uint64_t total = 0;
    for (int i = 0; i < 8 * 8; i++) total += (pixels[i] & 0xFFFFFFu);
    return total < (uint64_t)(8 * 8 * 6);
}

static UIImage *LSCaptureViaUIKit(void) {
    typedef UIImage *(*LSCreateScreenImageFunc)(void);
    static LSCreateScreenImageFunc function;
    static int looked = 0;
    if (!looked) {
        looked = 1;
        function = (LSCreateScreenImageFunc)dlsym(RTLD_DEFAULT,
                                                 "_UICreateScreenUIImage");
    }
    if (!function) return nil;
    UIImage *image = nil;
    @try {
        image = function();
    } @catch (__unused NSException *exception) {
        image = nil;
    }
    return image;
}

typedef struct __LSIOSurface *LSIOSurfaceRef;

static LSIOSurfaceRef LSCreateSurface(size_t width, size_t height) {
    typedef LSIOSurfaceRef (*LSCreateSurfaceFunc)(CFDictionaryRef);
    static LSCreateSurfaceFunc createSurface;
    static int looked = 0;
    if (!looked) {
        looked = 1;
        createSurface = (LSCreateSurfaceFunc)dlsym(RTLD_DEFAULT, "IOSurfaceCreate");
        if (!createSurface) {
            void *handle = dlopen("/System/Library/PrivateFrameworks/IOSurface.framework/IOSurface",
                                  RTLD_LAZY);
            if (handle) {
                createSurface = (LSCreateSurfaceFunc)dlsym(handle, "IOSurfaceCreate");
            }
        }
    }
    if (!createSurface) return NULL;

    LSIOSurfaceRef surface = NULL;
    CFMutableDictionaryRef properties = CFDictionaryCreateMutable(
        NULL, 6, &kCFTypeDictionaryKeyCallBacks, &kCFTypeDictionaryValueCallBacks);
    if (!properties) return NULL;
    int64_t widthValue64 = (int64_t)width;
    int64_t heightValue64 = (int64_t)height;
    int64_t bytesPerElement = 4;
    int64_t bytesPerRow = (int64_t)(width * 4);
    int64_t allocSize = (int64_t)(width * height * 4);
    uint32_t pixelFormat = 0x42475241; // 'BGRA'
    CFNumberRef widthValue = CFNumberCreate(NULL, kCFNumberSInt64Type, &widthValue64);
    CFNumberRef heightValue = CFNumberCreate(NULL, kCFNumberSInt64Type, &heightValue64);
    CFNumberRef elementValue = CFNumberCreate(NULL, kCFNumberSInt64Type, &bytesPerElement);
    CFNumberRef rowValue = CFNumberCreate(NULL, kCFNumberSInt64Type, &bytesPerRow);
    CFNumberRef sizeValue = CFNumberCreate(NULL, kCFNumberSInt64Type, &allocSize);
    CFNumberRef formatValue = CFNumberCreate(NULL, kCFNumberSInt32Type, &pixelFormat);

    if (widthValue) CFDictionarySetValue(properties, CFSTR("IOSurfaceWidth"), widthValue);
    if (heightValue) CFDictionarySetValue(properties, CFSTR("IOSurfaceHeight"), heightValue);
    if (elementValue) CFDictionarySetValue(properties, CFSTR("IOSurfaceBytesPerElement"), elementValue);
    if (rowValue) CFDictionarySetValue(properties, CFSTR("IOSurfaceBytesPerRow"), rowValue);
    if (sizeValue) CFDictionarySetValue(properties, CFSTR("IOSurfaceAllocSize"), sizeValue);
    if (formatValue) CFDictionarySetValue(properties, CFSTR("IOSurfacePixelFormat"), formatValue);

    @try {
        surface = createSurface(properties);
    } @catch (__unused NSException *exception) {
        surface = NULL;
    }

    if (widthValue) CFRelease(widthValue);
    if (heightValue) CFRelease(heightValue);
    if (elementValue) CFRelease(elementValue);
    if (rowValue) CFRelease(rowValue);
    if (sizeValue) CFRelease(sizeValue);
    if (formatValue) CFRelease(formatValue);
    CFRelease(properties);
    return surface;
}

static UIImage *LSCaptureViaRenderServer(void) {
    typedef int (*LSRenderDisplayFunc)(unsigned int, CFStringRef, LSIOSurfaceRef,
                                       int, int);
    typedef CGImageRef (*LSCreateImageFunc)(LSIOSurfaceRef, CFDictionaryRef, int);
    static LSRenderDisplayFunc renderDisplay;
    static LSCreateImageFunc createImage;
    static int looked = 0;
    if (!looked) {
        looked = 1;
        renderDisplay = (LSRenderDisplayFunc)dlsym(RTLD_DEFAULT,
                                                   "CARenderServerRenderDisplay");
        createImage = (LSCreateImageFunc)dlsym(RTLD_DEFAULT,
                                               "CGImageCreateWithIOSurface");
    }
    if (!renderDisplay || !createImage) return nil;

    CGSize points = [UIScreen mainScreen].bounds.size;
    CGFloat screenScale = [UIScreen mainScreen].scale;
    if (screenScale <= 0) screenScale = 2.0;
    size_t width = (size_t)llround(points.width * screenScale);
    size_t height = (size_t)llround(points.height * screenScale);
    if (width < 2 || height < 2 || width > 8192 || height > 8192) return nil;

    UIImage *image = nil;
    LSIOSurfaceRef surface = LSCreateSurface(width, height);
    if (!surface) return nil;
    CGImageRef cgImage = NULL;
    @try {
        renderDisplay(0, CFSTR("LCD"), surface, 0, 0);
        cgImage = createImage(surface, NULL, 1);
        if (cgImage) {
            image = [UIImage imageWithCGImage:cgImage
                                        scale:screenScale
                                  orientation:UIImageOrientationUp];
        }
    } @catch (__unused NSException *exception) {
        image = nil;
    }
    if (cgImage) CGImageRelease(cgImage);
    CFRelease((CFTypeRef)surface);
    return image;
}

static UIImage *LSCaptureScreen(void) {
    // 只用 UIKit 私有截屏。IOSurface + CARenderServerRenderDisplay 那条路
    // 一旦参数或时机不对会让 SpringBoard 直接崩溃（表现为无限注销），
    // 拿不到画面就跳过这一帧，宁可少记一次也不要拖死桌面。
    UIImage *image = nil;
    @try {
        image = LSCaptureViaUIKit();
    } @catch (__unused NSException *exception) {
        image = nil;
    }
    if (!image) return nil;
    @try {
        if (LSImageIsBlank(image)) return nil;
    } @catch (__unused NSException *exception) {
        return nil;
    }
    return image;
}

#pragma mark - Passthrough overlay view (只有按钮吃触摸)


// 注入探针：所有进程都能写的一条记录，用来确认 dylib 到底有没有被加载
static void LSAppendLine(NSString *path, NSString *text) {
    NSFileManager *manager = [NSFileManager defaultManager];
    if (![manager fileExistsAtPath:path]) {
        [text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding
                    error:nil];
        [manager setAttributes:@{NSFilePosixPermissions: @0644}
                  ofItemAtPath:path error:nil];
        return;
    }
    NSFileHandle *handle = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!handle) return;
    @try {
        [handle seekToEndOfFile];
        [handle writeData:[text dataUsingEncoding:NSUTF8StringEncoding]];
        [handle closeFile];
    } @catch (__unused NSException *exception) {
    }
}

static NSString *LSStampedLine(NSString *text) {
    NSDateFormatter *formatter = [[NSDateFormatter alloc] init];
    formatter.dateFormat = @"MM-dd HH:mm:ss";
    return [NSString stringWithFormat:@"[%@] %@\n",
        [formatter stringFromDate:[NSDate date]], text];
}

@interface LSPassthroughView : UIView
@end

@implementation LSPassthroughView
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    for (UIView *subview in self.subviews) {
        if (subview.hidden || subview.alpha < 0.01) continue;
        CGPoint local = [subview convertPoint:point fromView:self];
        if ([subview pointInside:local withEvent:event]) {
            return [subview hitTest:local withEvent:event];
        }
    }
    return nil;
}
@end

/// 自己建的透明窗口：命中不到子视图时返回 nil，
/// 这样按钮之外的区域触摸会继续落到下面（不会挡住 App / 桌面）
@interface LSOverlayWindow : UIWindow
@end

@implementation LSOverlayWindow
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    if (self.hidden || !self.isUserInteractionEnabled) return nil;
    for (UIView *subview in [self.subviews reverseObjectEnumerator]) {
        if (subview.hidden || subview.alpha < 0.01) continue;
        CGPoint local = [subview convertPoint:point fromView:self];
        if (![subview pointInside:local withEvent:event]) continue;
        UIView *hit = [subview hitTest:local withEvent:event];
        if (hit) return hit;
    }
    return nil;
}
@end

#pragma mark - Manager

@interface LSManager : NSObject
+ (instancetype)sharedManager;
- (void)start;
- (void)applyPreferences;
- (void)openPanel;
@end

@interface LSManager ()
@property (nonatomic, strong) NSTimer *timer;
@property (nonatomic, strong) LSPassthroughView *buttonHostView;
@property (nonatomic, strong) UIButton *floatingButton;
@property (nonatomic, strong) LSOverlayWindow *overlayWindow;
@property (nonatomic, strong) UIView *panelHostView;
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
@end

@implementation LSManager

+ (instancetype)sharedManager {
    static LSManager *manager;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ manager = [[LSManager alloc] init]; });
    return manager;
}

- (instancetype)init {
    self = [super init];
    if (self) {
        _entries = [NSMutableDictionary dictionary];
        _lastHashes = [NSMutableDictionary dictionary];
        _panelEntries = @[];
    }
    return self;
}

- (void)start {
    @try {
    LSEnsureDataDirectory();
    [self loadEntries];
    [self cleanupExpiredEntries];
    [self applyPreferences];

    // 第一次触发延后，等 SpringBoard 起来、窗口就绪
    [self.timer invalidate];
    self.timer = [[NSTimer alloc]
        initWithFireDate:[NSDate dateWithTimeIntervalSinceNow:2.5]
                interval:1.0
                  target:self
                selector:@selector(tick)
                userInfo:nil
                 repeats:YES];
    [[NSRunLoop mainRunLoop] addTimer:self.timer forMode:NSRunLoopCommonModes];
    } @catch (NSException *exception) {
        LSLog(@"start exception: %@", exception.reason);
    }
}

#pragma mark Host window

- (NSArray<UIWindow *> *)allWindows {
    NSMutableArray *list = [NSMutableArray array];
    @try {
        for (UIWindow *window in [UIApplication sharedApplication].windows) {
            if (window && ![list containsObject:window]) [list addObject:window];
        }
        for (UIScene *scene in [[UIApplication sharedApplication] connectedScenes]) {
            if (![scene isKindOfClass:[UIWindowScene class]]) continue;
            for (UIWindow *window in ((UIWindowScene *)scene).windows) {
                if (window && ![list containsObject:window]) [list addObject:window];
            }
        }
    } @catch (__unused NSException *exception) {
    }
    return list;
}

- (BOOL)isOverlayHostCandidate:(UIWindow *)window screen:(CGRect)screen {
    if (!window || window.hidden) return NO;
    if (!isfinite(window.alpha) || window.alpha <= 0.01) return NO;
    if (!isfinite(window.windowLevel)) return NO;
    if (window.windowLevel > 10000.0 || window.windowLevel < -1.0) return NO;
    NSString *className = NSStringFromClass([window class]);
    if (!className) return NO;
    if ([className containsString:@"TouchVisualizer"]) return NO;
    if ([className containsString:@"TextEffects"]) return NO;
    if ([className containsString:@"Keyboard"]) return NO;
    if (CGRectGetWidth(window.bounds) < 1.0 ||
        CGRectGetHeight(window.bounds) < 1.0) return NO;
    return YES;
}

- (UIWindow *)hostWindow {
    CGRect screen = [UIScreen mainScreen].bounds;
    NSArray<UIWindow *> *windows = [self allWindows];
    CGFloat screenArea = MAX(CGRectGetWidth(screen) * CGRectGetHeight(screen), 1.0);
    UIWindow *best = nil;
    CGFloat bestScore = -1.0;
    for (UIWindow *window in windows) {
        if (![self isOverlayHostCandidate:window screen:screen]) continue;
        CGFloat area = CGRectGetWidth(window.bounds) * CGRectGetHeight(window.bounds);
        // 面积为主（铺满屏幕的界面窗优先），层级作次
        CGFloat score = (area / screenArea) * 1000.0 + window.windowLevel;
        if (score > bestScore) {
            bestScore = score;
            best = window;
        }
    }
    return best;
}

- (UIWindowScene *)activeWindowScene {
    NSArray<UIScene *> *scenes = nil;
    @try {
        scenes = [[UIApplication sharedApplication] connectedScenes].allObjects;
    } @catch (__unused NSException *exception) {
        scenes = nil;
    }
    UIWindowScene *any = nil;
    for (UIScene *scene in scenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        if (!any) any = (UIWindowScene *)scene;
        if (scene.activationState == UISceneActivationStateForegroundActive) {
            return (UIWindowScene *)scene;
        }
    }
    return any;
}

/// 自建一层透明窗口挂在 SpringBoard 的场景上：层级盖过 App，但按钮之外不挡触摸
- (BOOL)ensureOverlayWindow {
    // 自建 UIWindow 在 SpringBoard 里不显示、还可能把桌面搞崩，
    // 统一走「挂到宿主窗口」，这里直接返回 NO。
    return NO;
}

- (BOOL)ls_unusedEnsureOverlayWindow {
    if (self.overlayWindow && self.overlayWindow.windowScene &&
        !self.overlayWindow.hidden) {
        return YES;
    }
    UIWindowScene *scene = [self activeWindowScene];
    if (!scene) {
        LSLog(@"no window scene yet");
        return NO;
    }
    CGRect bounds = scene.coordinateSpace.bounds;
    if (CGRectGetWidth(bounds) < 1.0 || CGRectGetHeight(bounds) < 1.0) {
        bounds = [UIScreen mainScreen].bounds;
    }
    LSOverlayWindow *window = [[LSOverlayWindow alloc] initWithWindowScene:scene];
    window.frame = bounds;
    window.windowLevel = 100.0;
    window.backgroundColor = [UIColor clearColor];
    window.opaque = NO;
    window.hidden = NO;
    UIViewController *root = [[UIViewController alloc] init];
    root.view.backgroundColor = [UIColor clearColor];
    root.view.frame = window.bounds;
    window.rootViewController = root;
    self.overlayWindow = window;
    LSLog(@"created overlay window level=100 bounds=%.0fx%.0f scene=%@",
          bounds.size.width, bounds.size.height, NSStringFromClass([scene class]));
    return YES;
}

#pragma mark Entries storage

- (void)loadEntries {
    NSDictionary *saved =
        [NSDictionary dictionaryWithContentsOfFile:LSEntriesPath()];
    [self.entries removeAllObjects];
    if (![saved isKindOfClass:[NSDictionary class]]) return;
    for (NSString *bundleID in saved) {
        NSDictionary *entry = saved[bundleID];
        if ([entry isKindOfClass:[NSDictionary class]] &&
            [entry[@"file"] isKindOfClass:[NSString class]]) {
            self.entries[bundleID] = [entry mutableCopy];
        }
    }
}

- (void)saveEntries {
    LSEnsureDataDirectory();
    [self.entries writeToFile:LSEntriesPath() atomically:YES];
}

- (void)cleanupExpiredEntries {
    NSTimeInterval cutoff = [[NSDate date] timeIntervalSince1970] -
                            gLSRetentionHours * 3600.0;
    NSMutableArray *expired = [NSMutableArray array];
    for (NSString *bundleID in self.entries) {
        NSNumber *timestamp = self.entries[bundleID][@"timestamp"];
        if (!timestamp || timestamp.doubleValue < cutoff) {
            [expired addObject:bundleID];
        }
    }
    if (!expired.count) return;
    for (NSString *bundleID in expired) {
        [self deleteEntryForBundleID:bundleID save:NO];
    }
    [self saveEntries];
}

- (void)deleteEntryForBundleID:(NSString *)bundleID save:(BOOL)save {
    NSDictionary *entry = self.entries[bundleID];
    NSString *file = entry[@"file"];
    if ([file isKindOfClass:[NSString class]]) {
        [[NSFileManager defaultManager]
            removeItemAtPath:[kLSDataDirectory
                                 stringByAppendingPathComponent:file]
                       error:nil];
    }
    [self.entries removeObjectForKey:bundleID];
    [self.lastHashes removeObjectForKey:bundleID];
    if (save) [self saveEntries];
}

- (NSArray *)sortedEntries {
    NSMutableArray *list = [NSMutableArray array];
    for (NSString *bundleID in self.entries) {
        NSMutableDictionary *entry = [self.entries[bundleID] mutableCopy];
        entry[@"bundleID"] = bundleID;
        [list addObject:entry];
    }
    [list sortUsingComparator:^NSComparisonResult(NSDictionary *a,
                                                  NSDictionary *b) {
        return [b[@"timestamp"] compare:a[@"timestamp"]];
    }];
    return [list copy];
}

#pragma mark Frontmost app

- (NSString *)appDisplayName:(NSString *)bundleID {
    Class proxyClass = NSClassFromString(@"LSApplicationProxy");
    id proxy = LSCallObject(proxyClass, @"applicationProxyForIdentifier:",
                            bundleID);
    NSString *name = nil;
    @try {
        name = [proxy valueForKey:@"localizedName"];
    } @catch (__unused NSException *exception) {
        name = nil;
    }
    return [name isKindOfClass:[NSString class]] && [name length]
        ? name : bundleID;
}

- (NSString *)frontmostBundleID {
    @try {
        UIApplication *application = [UIApplication sharedApplication];
        SEL selector = NSSelectorFromString(@"_accessibilityFrontMostApplication");
        if ([application respondsToSelector:selector]) {
            id front = ((id (*)(id, SEL))[application methodForSelector:selector])(
                application, selector);
            if (front) {
                NSString *bundleID = nil;
                @try {
                    bundleID = [front valueForKey:@"bundleIdentifier"];
                } @catch (__unused NSException *exception) {
                    bundleID = nil;
                }
                if ([bundleID isKindOfClass:[NSString class]] &&
                    [bundleID length]) {
                    return bundleID;
                }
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

#pragma mark Capture

- (void)tick {
    @try {
        self.tickCount += 1;
        if (self.tickCount % 3 == 0) [self applyPreferences];
        [self attachOverlays];
        if (!gLSEnabled || self.panelOpen || self.capturing) return;
        // 启动后头几秒不截图，等桌面完全就绪
        if (self.tickCount < 6) return;
        NSTimeInterval now = [[NSDate date] timeIntervalSince1970];
        if (now - self.lastCaptureAt < gLSCaptureInterval) return;
        self.lastCaptureAt = now;
        [self captureCurrentScreen];
    } @catch (NSException *exception) {
        LSLog(@"tick exception: %@", exception.reason);
    }
}

- (void)captureCurrentScreen {
    if (LSIsLocked()) return;
    NSString *bundleID = [self frontmostBundleID];
    if (!bundleID || [bundleID isEqualToString:@"com.apple.springboard"]) return;
    if ([gLSExcluded containsObject:bundleID]) return;

    self.capturing = YES;
    self.pendingBundleID = bundleID;
    self.pendingName = [self appDisplayName:bundleID];

    self.buttonHostView.hidden = YES;
    [CATransaction flush];
    [NSObject cancelPreviousPerformRequestsWithTarget:self
                                             selector:@selector(performCapture)
                                               object:nil];
    [self performSelector:@selector(performCapture)
               withObject:nil
               afterDelay:0.08];
}

- (void)performCapture {
    @try {
    NSString *bundleID = self.pendingBundleID;
    NSString *name = self.pendingName;
    self.pendingBundleID = nil;
    self.pendingName = nil;
    self.capturing = NO;

    UIImage *screenshot = LSCaptureScreen();
    [self applyPreferences];

    if (!bundleID || !screenshot) return;
    if ([bundleID isEqualToString:@"com.apple.springboard"]) return;
    if ([gLSExcluded containsObject:bundleID]) return;

    UIImage *thumbnail = LSDownscaledImage(screenshot, 360.0);
    if (!thumbnail) return;
    NSData *jpeg = UIImageJPEGRepresentation(thumbnail, 0.6);
    if (!jpeg.length) return;

    NSNumber *hash = @([jpeg hash]);
    if ([self.lastHashes[bundleID] isEqual:hash] && self.entries[bundleID]) {
        return; // 画面没变，保留旧时间戳
    }
    self.lastHashes[bundleID] = hash;

    LSEnsureDataDirectory();
    NSString *file = LSSafeFileName(bundleID);
    NSString *path = [kLSDataDirectory stringByAppendingPathComponent:file];
    if (![jpeg writeToFile:path atomically:YES]) return;
    self.entries[bundleID] = [@{
        @"name": [name length] ? name : bundleID,
        @"file": file,
        @"timestamp": @([[NSDate date] timeIntervalSince1970]),
    } mutableCopy];
    [self cleanupExpiredEntries];
    [self saveEntries];
    } @catch (NSException *exception) {
        self.capturing = NO;
        LSLog(@"capture exception: %@", exception.reason);
    }
}

#pragma mark Floating button

- (void)ensureButtonViews {
    if (!self.buttonHostView) {
        LSPassthroughView *host =
            [[LSPassthroughView alloc] initWithFrame:[UIScreen mainScreen].bounds];
        host.backgroundColor = [UIColor clearColor];
        host.userInteractionEnabled = YES;
        self.buttonHostView = host;

        UIButton *button = [UIButton buttonWithType:UIButtonTypeCustom];
        button.frame = CGRectMake(0, 0, 48, 48);
        button.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.55];
        button.layer.cornerRadius = 24.0;
        button.layer.borderWidth = 1.0;
        button.layer.borderColor =
            [[UIColor whiteColor] colorWithAlphaComponent:0.35].CGColor;
        UIImage *icon = [UIImage systemImageNamed:@"clock.arrow.circlepath"];
        if (icon) {
            [button setImage:icon forState:UIControlStateNormal];
            button.tintColor = [UIColor whiteColor];
        } else {
            [button setTitle:@"↩" forState:UIControlStateNormal];
            [button setTitleColor:[UIColor whiteColor]
                         forState:UIControlStateNormal];
        }
        [button addTarget:self
                   action:@selector(floatingButtonTapped:)
         forControlEvents:UIControlEventTouchUpInside];
        UIPanGestureRecognizer *pan =
            [[UIPanGestureRecognizer alloc] initWithTarget:self
                                                    action:@selector(floatingButtonPanned:)];
        [button addGestureRecognizer:pan];
        [host addSubview:button];
        self.floatingButton = button;
    }

    if (!self.floatingButton.superview) {
        [self.buttonHostView addSubview:self.floatingButton];
    }
    if (!self.placedButton) {
        self.floatingButton.center = [self savedButtonCenter];
        self.placedButton = YES;
    }
}

// 把覆盖层挂到当前宿主窗口上，并跟随窗口尺寸
- (void)attachOverlays {
    [self ensureButtonViews];

    UIView *parent = nil;
    BOOL ownWindow = [self ensureOverlayWindow];
    if (ownWindow) {
        parent = self.overlayWindow;
        // 自己建的窗口就是根，直接把按钮宿主放进去
        if (self.buttonHostView.superview != parent) {
            [self.buttonHostView removeFromSuperview];
            [parent addSubview:self.buttonHostView];
        }
        self.buttonHostView.frame = parent.bounds;
        if (self.panelOpen && self.panelHostView &&
            self.panelHostView.superview != parent) {
            [self.panelHostView removeFromSuperview];
            [parent addSubview:self.panelHostView];
            self.panelHostView.frame = parent.bounds;
        }
    } else {
        UIWindow *host = [self hostWindow];
        if (host) {
            parent = host;
            if (self.buttonHostView.superview != host) {
                [self.buttonHostView removeFromSuperview];
                [host addSubview:self.buttonHostView];
            }
            self.buttonHostView.frame = host.bounds;
            if (self.panelOpen && self.panelHostView &&
                self.panelHostView.superview != host) {
                [self.panelHostView removeFromSuperview];
                [host addSubview:self.panelHostView];
                self.panelHostView.frame = host.bounds;
            }
        }
    }

    if (parent) {
        [parent bringSubviewToFront:self.buttonHostView];
        if (self.panelOpen && self.panelHostView) {
            [parent bringSubviewToFront:self.panelHostView];
        }
    }

    BOOL shouldShow = gLSEnabled && gLSShowButton && !self.panelOpen && !self.capturing;
    self.buttonHostView.hidden = !shouldShow;

    if (self.tickCount <= 3) {
        LSLog(@"attach tick=%lu parent=%@ windows=%lu",
              (unsigned long)self.tickCount,
              parent ? NSStringFromClass([parent class]) : @"nil",
              (unsigned long)[self allWindows].count);
    }
}

- (CGRect)buttonBounds {
    if (self.buttonHostView) return self.buttonHostView.bounds;
    return [UIScreen mainScreen].bounds;
}

- (CGPoint)savedButtonCenter {
    CGRect bounds = [self buttonBounds];
    NSDictionary *saved = [NSDictionary dictionaryWithContentsOfFile:
        [kLSDataDirectory stringByAppendingPathComponent:@"button.plist"]];
    NSNumber *x = saved[@"x"];
    NSNumber *y = saved[@"y"];
    if (x && y) {
        return CGPointMake(MIN(MAX([x doubleValue], 28.0),
                               CGRectGetWidth(bounds) - 28.0),
                           MIN(MAX([y doubleValue], 70.0),
                               CGRectGetHeight(bounds) - 50.0));
    }
    return CGPointMake(CGRectGetWidth(bounds) - 34.0,
                       CGRectGetHeight(bounds) * 0.62);
}

- (void)saveButtonCenter {
    LSEnsureDataDirectory();
    NSDictionary *saved = @{
        @"x": @(self.floatingButton.center.x),
        @"y": @(self.floatingButton.center.y),
    };
    [saved writeToFile:[kLSDataDirectory
                           stringByAppendingPathComponent:@"button.plist"]
            atomically:YES];
}

- (void)floatingButtonTapped:(UIButton *)sender {
    [self openPanel];
}

- (void)floatingButtonPanned:(UIPanGestureRecognizer *)pan {
    CGPoint translation = [pan translationInView:self.buttonHostView];
    CGPoint center = self.floatingButton.center;
    center.x += translation.x;
    center.y += translation.y;
    CGRect bounds = [self buttonBounds];
    center.x = MIN(MAX(center.x, 28.0), CGRectGetWidth(bounds) - 28.0);
    center.y = MIN(MAX(center.y, 70.0), CGRectGetHeight(bounds) - 50.0);
    self.floatingButton.center = center;
    [pan setTranslation:CGPointZero inView:self.buttonHostView];
    if (pan.state == UIGestureRecognizerStateEnded ||
        pan.state == UIGestureRecognizerStateCancelled) {
        CGFloat targetX = center.x < CGRectGetWidth(bounds) / 2.0
            ? 34.0 : CGRectGetWidth(bounds) - 34.0;
        [UIView animateWithDuration:0.2 animations:^{
            CGPoint snapped = self.floatingButton.center;
            snapped.x = targetX;
            self.floatingButton.center = snapped;
        } completion:^(__unused BOOL finished) {
            [self saveButtonCenter];
        }];
    }
}

#pragma mark Panel

- (void)openPanel {
    if (!gLSEnabled || self.panelOpen) return;
    [self loadEntries];
    [self cleanupExpiredEntries];
    self.panelOpen = YES;

    [self ensureOverlayWindow];
    UIView *containerParent = self.overlayWindow;
    if (!containerParent) containerParent = [self hostWindow];
    CGRect bounds = containerParent ? containerParent.bounds : [UIScreen mainScreen].bounds;
    LSLog(@"openPanel parent=%@ entries=%lu", containerParent ? NSStringFromClass([containerParent class]) : @"nil", (unsigned long)self.entries.count);

    UIView *container = [[UIView alloc] initWithFrame:bounds];
    container.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.45];
    container.autoresizingMask = UIViewAutoresizingFlexibleWidth |
                                 UIViewAutoresizingFlexibleHeight;
    UITapGestureRecognizer *backgroundTap =
        [[UITapGestureRecognizer alloc] initWithTarget:self
                                                action:@selector(backgroundTapped:)];
    [container addGestureRecognizer:backgroundTap];

    CGFloat cardMargin = 16.0;
    CGFloat cardTop = 70.0;
    CGFloat cardHeight = CGRectGetHeight(bounds) - cardTop - 40.0;
    UIView *card = [[UIView alloc] initWithFrame:CGRectMake(
        cardMargin, cardTop,
        CGRectGetWidth(bounds) - cardMargin * 2.0, cardHeight)];
    card.backgroundColor = [UIColor systemBackgroundColor];
    card.layer.cornerRadius = 24.0;
    card.clipsToBounds = YES;
    [container addSubview:card];

    UILabel *title = [[UILabel alloc] initWithFrame:CGRectMake(
        20, 16, CGRectGetWidth(card.bounds) - 160, 30)];
    title.text = @"回到刚才";
    title.font = [UIFont boldSystemFontOfSize:22];
    title.textColor = [UIColor labelColor];
    [card addSubview:title];

    UIButton *clearButton = [UIButton buttonWithType:UIButtonTypeSystem];
    clearButton.frame = CGRectMake(CGRectGetWidth(card.bounds) - 128, 14, 64, 34);
    [clearButton setTitle:@"清空" forState:UIControlStateNormal];
    [clearButton addTarget:self
                    action:@selector(clearAllTapped:)
          forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:clearButton];

    UIButton *closeButton = [UIButton buttonWithType:UIButtonTypeSystem];
    closeButton.frame = CGRectMake(CGRectGetWidth(card.bounds) - 56, 14, 44, 34);
    [closeButton setTitle:@"✕" forState:UIControlStateNormal];
    closeButton.titleLabel.font = [UIFont systemFontOfSize:18];
    [closeButton addTarget:self
                    action:@selector(closePanel)
          forControlEvents:UIControlEventTouchUpInside];
    [card addSubview:closeButton];

    UILabel *hint = [[UILabel alloc] initWithFrame:CGRectMake(
        20, 48, CGRectGetWidth(card.bounds) - 40, 20)];
    hint.text = @"点图回到那个 App · 长按删除 · 截图只存本机";
    hint.font = [UIFont systemFontOfSize:12];
    hint.textColor = [UIColor secondaryLabelColor];
    [card addSubview:hint];

    UIScrollView *scroll = [[UIScrollView alloc] initWithFrame:CGRectMake(
        0, 76, CGRectGetWidth(card.bounds),
        CGRectGetHeight(card.bounds) - 76)];
    scroll.alwaysBounceVertical = YES;
    [card addSubview:scroll];
    self.panelScrollView = scroll;

    UIView *grid = [[UIView alloc] initWithFrame:scroll.bounds];
    [scroll addSubview:grid];
    self.panelGridView = grid;

    UILabel *empty = [[UILabel alloc] initWithFrame:CGRectMake(
        24, 60, CGRectGetWidth(card.bounds) - 48, 80)];
    empty.text = @"还没有记录。\n打开任意 App 用几秒，再回来点这里。";
    empty.numberOfLines = 0;
    empty.textAlignment = NSTextAlignmentCenter;
    empty.textColor = [UIColor secondaryLabelColor];
    empty.font = [UIFont systemFontOfSize:15];
    [scroll addSubview:empty];
    self.panelEmptyLabel = empty;

    self.panelHostView = container;
    [self rebuildPanelGrid];

    if (containerParent) {
        container.frame = containerParent.bounds;
        [containerParent addSubview:container];
        [containerParent bringSubviewToFront:container];
    }
    self.buttonHostView.hidden = YES;

    card.alpha = 0.0;
    card.transform = CGAffineTransformMakeScale(0.96, 0.96);
    [UIView animateWithDuration:0.22 animations:^{
        card.alpha = 1.0;
        card.transform = CGAffineTransformIdentity;
    }];
}

- (void)backgroundTapped:(UITapGestureRecognizer *)gesture {
    CGPoint point = [gesture locationInView:self.panelHostView];
    for (UIView *subview in self.panelHostView.subviews) {
        if (CGRectContainsPoint(subview.frame, point)) return;
    }
    [self closePanel];
}

- (void)rebuildPanelGrid {
    for (UIView *subview in [self.panelGridView.subviews copy]) {
        [subview removeFromSuperview];
    }
    self.panelEntries = [self sortedEntries];
    self.panelEmptyLabel.hidden = self.panelEntries.count > 0;

    CGFloat width = CGRectGetWidth(self.panelScrollView.bounds);
    if (width < 1.0) width = CGRectGetWidth([UIScreen mainScreen].bounds) - 64.0;
    CGFloat padding = 16.0;
    CGFloat spacing = 14.0;
    CGFloat cellWidth = (width - padding * 2.0 - spacing) / 2.0;
    CGFloat imageHeight = cellWidth * 1.55;
    CGFloat cellHeight = imageHeight + 44.0;

    for (NSUInteger i = 0; i < self.panelEntries.count; i++) {
        NSDictionary *entry = self.panelEntries[i];
        NSUInteger column = i % 2;
        NSUInteger row = i / 2;
        CGFloat x = padding + column * (cellWidth + spacing);
        CGFloat y = padding + row * (cellHeight + spacing);
        UIView *cell = [[UIView alloc] initWithFrame:CGRectMake(
            x, y, cellWidth, cellHeight)];
        cell.tag = (NSInteger)i;

        UIImageView *imageView = [[UIImageView alloc] initWithFrame:CGRectMake(
            0, 0, cellWidth, imageHeight)];
        imageView.contentMode = UIViewContentModeScaleAspectFill;
        imageView.clipsToBounds = YES;
        imageView.layer.cornerRadius = 14.0;
        imageView.backgroundColor = [UIColor secondarySystemBackgroundColor];
        NSString *path = [kLSDataDirectory
            stringByAppendingPathComponent:entry[@"file"]];
        UIImage *image = [UIImage imageWithContentsOfFile:path];
        imageView.image = gLSBlurThumbnails ? LSPixelatedImage(image) : image;
        [cell addSubview:imageView];

        UIButton *tapButton = [UIButton buttonWithType:UIButtonTypeCustom];
        tapButton.frame = imageView.frame;
        tapButton.tag = (NSInteger)i;
        [tapButton addTarget:self
                      action:@selector(entryTapped:)
            forControlEvents:UIControlEventTouchUpInside];
        [cell addSubview:tapButton];

        UILabel *nameLabel = [[UILabel alloc] initWithFrame:CGRectMake(
            2, imageHeight + 6, cellWidth - 4, 18)];
        nameLabel.text = entry[@"name"] ?: entry[@"bundleID"];
        nameLabel.font = [UIFont boldSystemFontOfSize:13];
        nameLabel.textColor = [UIColor labelColor];
        nameLabel.lineBreakMode = NSLineBreakByTruncatingTail;
        [cell addSubview:nameLabel];

        UILabel *timeLabel = [[UILabel alloc] initWithFrame:CGRectMake(
            2, imageHeight + 24, cellWidth - 4, 16)];
        timeLabel.text = LSRelativeTime([entry[@"timestamp"] doubleValue]);
        timeLabel.font = [UIFont systemFontOfSize:11];
        timeLabel.textColor = [UIColor secondaryLabelColor];
        [cell addSubview:timeLabel];

        UILongPressGestureRecognizer *longPress =
            [[UILongPressGestureRecognizer alloc]
                initWithTarget:self
                        action:@selector(entryLongPressed:)];
        [cell addGestureRecognizer:longPress];
        [self.panelGridView addSubview:cell];
    }

    NSUInteger rows = (self.panelEntries.count + 1) / 2;
    CGFloat contentHeight = padding * 2.0 +
        (rows ? rows * cellHeight + (rows - 1) * spacing : 0);
    self.panelGridView.frame = CGRectMake(0, 0, width, contentHeight);
    self.panelScrollView.contentSize = CGSizeMake(width, contentHeight);
}

- (void)entryTapped:(UIButton *)sender {
    if (sender.tag < 0 ||
        (NSUInteger)sender.tag >= self.panelEntries.count) return;
    NSString *bundleID = self.panelEntries[sender.tag][@"bundleID"];
    [self closePanel];
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW,
                                 (int64_t)(0.18 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        Class workspaceClass = NSClassFromString(@"LSApplicationWorkspace");
        id workspace = LSCallObject(workspaceClass, @"defaultWorkspace", nil);
        LSCallObject(workspace, @"openApplicationWithBundleID:", bundleID);
    });
}

- (void)entryLongPressed:(UILongPressGestureRecognizer *)gesture {
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    NSInteger index = gesture.view.tag;
    if (index < 0 || (NSUInteger)index >= self.panelEntries.count) return;
    NSString *bundleID = self.panelEntries[index][@"bundleID"];
    [self deleteEntryForBundleID:bundleID save:YES];
    UIImpactFeedbackGenerator *feedback =
        [[UIImpactFeedbackGenerator alloc]
            initWithStyle:UIImpactFeedbackStyleMedium];
    [feedback impactOccurred];
    [self rebuildPanelGrid];
}

- (void)clearAllTapped:(UIButton *)sender {
    for (NSString *bundleID in [self.entries.allKeys copy]) {
        [self deleteEntryForBundleID:bundleID save:NO];
    }
    [self saveEntries];
    [self rebuildPanelGrid];
}

- (void)closePanel {
    if (!self.panelOpen) return;
    self.panelOpen = NO;
    [self.panelHostView removeFromSuperview];
    self.panelHostView = nil;
    self.panelScrollView = nil;
    self.panelGridView = nil;
    self.panelEmptyLabel = nil;
    self.panelEntries = @[];
    [self applyPreferences];
}

#pragma mark Preferences

- (void)applyPreferences {
    LSReloadPreferences();
    [self ensureButtonViews];
    [self attachOverlays];
    if (!gLSEnabled && self.panelOpen) [self closePanel];
}

@end

static void LSPreferencesChanged(CFNotificationCenterRef center,
                                 void *observer,
                                 CFStringRef name,
                                 const void *object,
                                 CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            [[LSManager sharedManager] applyPreferences];
        } @catch (NSException *exception) {
            LSLog(@"prefs exception: %@", exception.reason);
        }
    });
}

static void LSOpenPanelRequested(CFNotificationCenterRef center,
                                 void *observer,
                                 CFStringRef name,
                                 const void *object,
                                 CFDictionaryRef userInfo) {
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            [[LSManager sharedManager] openPanel];
        } @catch (NSException *exception) {
            LSLog(@"openPanel exception: %@", exception.reason);
        }
    });
}

%ctor {
    @try {
    @autoreleasepool {
        NSString *bundleID = [NSBundle mainBundle].bundleIdentifier;
        if (![bundleID length]) bundleID = @"unknown";

        // 探针：先写日志再判断，任何进程加载都会留下这一行
        NSString *probe = LSStampedLine([NSString stringWithFormat:
            @"dylib loaded into %@ (iOS %@)", bundleID,
            [[UIDevice currentDevice] systemVersion]]);
        LSAppendLine(@"/var/mobile/lastscreen-inject.log", probe);
        LSLog(@"%@", [probe stringByTrimmingCharactersInSet:
                      [NSCharacterSet whitespaceAndNewlineCharacterSet]]);

        // 手动停用开关：存在这个空文件就什么都不做（出事时不用卸载插件）
        if ([[NSFileManager defaultManager]
                fileExistsAtPath:@"/var/mobile/Library/LastScreen/disable"]) {
            LSLog(@"disabled by flag file");
            return;
        }

        if (![bundleID isEqualToString:@"com.apple.springboard"]) return;

        LSReloadPreferences();
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), NULL,
            LSPreferencesChanged,
            (__bridge CFStringRef)kLSPreferencesNotification, NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(), NULL,
            LSOpenPanelRequested,
            (__bridge CFStringRef)kLSOpenPanelNotification, NULL,
            CFNotificationSuspensionBehaviorDeliverImmediately);

        dispatch_async(dispatch_get_main_queue(), ^{
            @try {
                [[LSManager sharedManager] start];
            } @catch (NSException *exception) {
                LSLog(@"start dispatch exception: %@", exception.reason);
            }
        });
    }
    } @catch (NSException *exception) {
        LSLog(@"ctor exception: %@", exception.reason);
    }
}
