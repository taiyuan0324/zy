// LunaProbe.m — arm64e safe runtime probe for 汽水音乐 / libluna.dylib
// Inject into the decrypted + resigned IPA. Logs to Documents/LunaProbe.log,
// NSLog, and a rolling UIPasteboard summary.
//
// Why ObjC runtime enumeration instead of fishhook:
// libluna.dylib imports class_addMethod / NSClassFromString / NSSelectorFromString
// through __DATA_CONST,__auth_got (arm64e pointer-authenticated GOT). Rebinding
// __la_symbol_ptr cannot intercept those calls. Enumerating class method lists
// plus dladdr() on each IMP observes the exact same result with zero PAC risk.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <pthread.h>
#import <stdarg.h>
#import <stdint.h>
#import <stdio.h>
#import <string.h>
#import <dispatch/dispatch.h>

static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static NSString *gLogPath = nil;
static NSMutableSet<NSString *> *gBaseline = nil;   // "Class -> sel" seen at +load
static NSMutableSet<NSString *> *gReported = nil;   // already logged
static NSMutableSet<NSString *> *gLunaSeen = nil;   // already logged libluna IMPs
static NSMutableString *gClipboard = nil;
static NSUInteger gLogLines = 0;
static NSUInteger gClipLines = 0;
static NSUInteger gScanCount = 0;
static NSUInteger gNewCount = 0;
static BOOL gStarted = NO;

static BOOL isInterestingName(const char *s) {
    if (!s) return NO;
    NSString *n = [NSString stringWithUTF8String:s];
    if (!n) return NO;
    return [n rangeOfString:@"ad" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [n rangeOfString:@"reward" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [n rangeOfString:@"incentive" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [n rangeOfString:@"inspire" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [n rangeOfString:@"splash" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [n rangeOfString:@"promo" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [n rangeOfString:@"video" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [n rangeOfString:@"duration" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [n rangeOfString:@"cloud" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [n rangeOfString:@"config" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [n rangeOfString:@"libs" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [n rangeOfString:@"luna" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [n rangeOfString:@"权益" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [n rangeOfString:@"广告" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [n rangeOfString:@"跳过" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [n rangeOfString:@"领取" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [n rangeOfString:@"观看" options:NSCaseInsensitiveSearch].location != NSNotFound;
}

static NSString *imageOfIMP(IMP imp) {
    if (!imp) return @"(null)";
    Dl_info info;
    memset(&info, 0, sizeof(info));
    if (dladdr((const void *)imp, &info) && info.dli_fname) {
        return [[NSString stringWithUTF8String:info.dli_fname] lastPathComponent];
    }
    return @"(unknown)";
}

static BOOL isPluginIMP(IMP imp) {
    NSString *img = imageOfIMP(imp);
    return [img rangeOfString:@"luna" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [img rangeOfString:@"plugin" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [img rangeOfString:@"hook" options:NSCaseInsensitiveSearch].location != NSNotFound;
}

static void flushClipboardLocked(void) {
    if (!gClipboard || gClipboard.length == 0) return;
    NSString *text = [gClipboard copy];
    if (text.length > 3800) {
        text = [text substringFromIndex:text.length - 3800];
    }
    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            [UIPasteboard generalPasteboard].string = text;
        } @catch (NSException *e) {
            // ignore pasteboard failure
        }
    });
}

// Caller holds gLock. Returns YES only on the first insertion.
static BOOL lp_add_once(NSMutableSet *set, NSString *key) {
    if ([set containsObject:key]) return NO;
    [set addObject:key];
    return YES;
}

static void lp_log(NSString *tag, NSString *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    NSString *body = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);

    NSString *line = [NSString stringWithFormat:@"[LP][%@] %@", tag, body];
    BOOL toClip = [tag isEqualToString:@"NEW"] ||
                  [tag isEqualToString:@"LUNA"] ||
                  [tag isEqualToString:@"P"] ||
                  [tag isEqualToString:@"T"] ||
                  [tag isEqualToString:@"CLOUD"] ||
                  [tag isEqualToString:@"DONE"];

    pthread_mutex_lock(&gLock);
    gLogLines++;
    if (gLogPath) {
        FILE *f = fopen([gLogPath UTF8String], "a");
        if (f) {
            fprintf(f, "%s\n", [line UTF8String]);
            fclose(f);
        }
    }
    if (toClip && gClipboard) {
        [gClipboard appendFormat:@"%@\n", line];
        if (gClipboard.length > 8000) {
            [gClipboard deleteCharactersInRange:NSMakeRange(0, gClipboard.length - 6000)];
        }
        gClipLines++;
        if (gClipLines % 10 == 0) flushClipboardLocked();
    }
    pthread_mutex_unlock(&gLock);

    NSLog(@"%@", line);
}

static void inspectClass(Class cls, BOOL isMeta, BOOL baselineMode) {
    if (!cls) return;
    const char *cname = class_getName(cls);
    if (!cname) return;

    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    if (!methods) return;

    for (unsigned int i = 0; i < count; i++) {
        Method m = methods[i];
        SEL sel = method_getName(m);
        const char *sname = sel ? sel_getName(sel) : NULL;
        if (!sname) continue;
        IMP imp = method_getImplementation(m);

        NSString *key = [NSString stringWithFormat:@"%s %s%@", cname, sname, isMeta ? @" +" : @" -"];
        BOOL hitName = isInterestingName(cname) || isInterestingName(sname);
        BOOL hitIMP = isPluginIMP(imp);

        pthread_mutex_lock(&gLock);
        BOOL isNew = gBaseline && ![gBaseline containsObject:key] && ![gReported containsObject:key];
        BOOL atBaseline = !gBaseline;
        pthread_mutex_unlock(&gLock);

        if (baselineMode) {
            pthread_mutex_lock(&gLock);
            [gBaseline addObject:key];
            pthread_mutex_unlock(&gLock);
            if (hitName || hitIMP) {
                lp_log(@"BASE", @"%@%s -> %s | %@ %p",
                       isMeta ? @"+" : @"-", cname, sname, imageOfIMP(imp), (void *)imp);
            }
            continue;
        }

        if (hitIMP) {
            NSString *lkey = [NSString stringWithFormat:@"%@|%p", key, (void *)imp];
            pthread_mutex_lock(&gLock);
            BOOL first = lp_add_once(gLunaSeen, lkey);
            pthread_mutex_unlock(&gLock);
            if (first) {
                gNewCount++;
                lp_log(@"LUNA", @"%@%s -> %s | %@ %p",
                       isMeta ? @"+" : @"-", cname, sname, imageOfIMP(imp), (void *)imp);
                continue;
            }
        }

        if (isNew) {
            pthread_mutex_lock(&gLock);
            [gReported addObject:key];
            pthread_mutex_unlock(&gLock);
            gNewCount++;
            lp_log(@"NEW", @"%@%s -> %s | %@ %p",
                   isMeta ? @"+" : @"-", cname, sname, imageOfIMP(imp), (void *)imp);
        } else if (hitName) {
            NSString *onceKey = [@"HIT:" stringByAppendingString:key];
            pthread_mutex_lock(&gLock);
            BOOL first = lp_add_once(gReported, onceKey);
            pthread_mutex_unlock(&gLock);
            if (first) {
                lp_log(@"HIT", @"%@%s -> %s | %@ %p",
                       isMeta ? @"+" : @"-", cname, sname, imageOfIMP(imp), (void *)imp);
            }
        }
    }
    free(methods);
}

static void scanAllClasses(BOOL baselineMode) {
    int n = objc_getClassList(NULL, 0);
    if (n <= 0) return;
    Class *buf = (Class *)malloc(sizeof(Class) * (size_t)n);
    if (!buf) return;
    n = objc_getClassList(buf, n);

    for (int i = 0; i < n; i++) {
        Class cls = buf[i];
        inspectClass(cls, NO, baselineMode);
        Class meta = object_getClass((id)cls);
        inspectClass(meta, YES, baselineMode);
    }
    free(buf);

    if (!baselineMode) {
        gScanCount++;
        lp_log(@"DONE", @"scan=%lu totalNew=%lu classes=%d",
               (unsigned long)gScanCount, (unsigned long)gNewCount, n);
        if (gScanCount % 4 == 0) {
            pthread_mutex_lock(&gLock);
            flushClipboardLocked();
            pthread_mutex_unlock(&gLock);
        }
    }
}

#pragma mark - UI event probes

static void (*origPresent)(id, SEL, UIViewController *, BOOL, void (^)(void));

static void hook_present(id self, SEL _cmd, UIViewController *vc, BOOL animated, void (^completion)(void)) {
    NSString *from = NSStringFromClass([self class]);
    NSString *to = vc ? NSStringFromClass([vc class]) : @"(nil)";
    lp_log(@"P", @"%@ -> %@", from, to);
    if (origPresent) origPresent(self, _cmd, vc, animated, completion);
}

static void (*origDidMoveToWindow)(id, SEL);

static void hook_didMoveToWindow(id self, SEL _cmd) {
    NSString *cname = NSStringFromClass([self class]);
    NSString *key = [@"V:" stringByAppendingString:cname];
    pthread_mutex_lock(&gLock);
    BOOL first = lp_add_once(gReported, key);
    NSUInteger seen = gLogLines;
    pthread_mutex_unlock(&gLock);
    if (first && (isInterestingName([cname UTF8String]) || seen < 120)) {
        lp_log(@"V", @"%@", cname);
    }
    if (origDidMoveToWindow) origDidMoveToWindow(self, _cmd);
}

static void (*origSetTitle)(id, SEL, NSString *, UIControlState);

static void hook_setTitle(id self, SEL _cmd, NSString *title, UIControlState state) {
    if (title.length > 0 && isInterestingName([title UTF8String])) {
        NSString *key = [@"T:" stringByAppendingString:title];
        pthread_mutex_lock(&gLock);
        BOOL first = lp_add_once(gReported, key);
        pthread_mutex_unlock(&gLock);
        if (first) {
            lp_log(@"T", @"%@ [%@]", title, NSStringFromClass([self class]));
        }
    }
    if (origSetTitle) origSetTitle(self, _cmd, title, state);
}

static void installUIHooks(void) {
    Class vc = [UIViewController class];
    Method mPresent = class_getInstanceMethod(vc, @selector(presentViewController:animated:completion:));
    if (mPresent) {
        origPresent = (void (*)(id, SEL, UIViewController *, BOOL, void (^)(void)))method_getImplementation(mPresent);
        method_setImplementation(mPresent, (IMP)hook_present);
    }

    Class view = [UIView class];
    Method mMove = class_getInstanceMethod(view, @selector(didMoveToWindow));
    if (mMove) {
        origDidMoveToWindow = (void (*)(id, SEL))method_getImplementation(mMove);
        method_setImplementation(mMove, (IMP)hook_didMoveToWindow);
    }

    Class btn = [UIButton class];
    Method mTitle = class_getInstanceMethod(btn, @selector(setTitle:forState:));
    if (mTitle) {
        origSetTitle = (void (*)(id, SEL, NSString *, UIControlState))method_getImplementation(mTitle);
        method_setImplementation(mTitle, (IMP)hook_setTitle);
    }
}

#pragma mark - Entry

static void probeStart(void) {
    @autoreleasepool {
        NSString *docs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
        gLogPath = [docs stringByAppendingPathComponent:@"LunaProbe.log"];
        [[NSFileManager defaultManager] createDirectoryAtPath:docs
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
        [@"[LP][INIT] LunaProbe arm64e runtime probe started\n" writeToFile:gLogPath
                                                                 atomically:NO
                                                                   encoding:NSUTF8StringEncoding
                                                                      error:nil];

        lp_log(@"INIT", @"bundle=%@ version=%@",
               [[NSBundle mainBundle] bundleIdentifier],
               [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"] ?: @"?");

        uint32_t images = _dyld_image_count();
        for (uint32_t i = 0; i < images; i++) {
            const char *nm = _dyld_get_image_name(i);
            if (!nm) continue;
            BOOL isSystem = strncmp(nm, "/System/", 8) == 0 ||
                            strncmp(nm, "/usr/lib/", 9) == 0 ||
                            strncmp(nm, "/Developer/", 11) == 0;
            if (!isSystem) {
                lp_log(@"IMAGE", @"%d %s", i, nm);
            }
        }

        installUIHooks();
        lp_log(@"INIT", @"UI hooks installed (present / didMoveToWindow / setTitle)");

        // Baseline is captured in +load before other dylibs finish initializing.
        scanAllClasses(NO);
        gStarted = YES;
    }
}

__attribute__((constructor)) static void luna_probe_ctor(void) {
    @autoreleasepool {
        gBaseline = [NSMutableSet set];
        gReported = [NSMutableSet set];
        gLunaSeen = [NSMutableSet set];
        gClipboard = [NSMutableString string];

        NSString *docs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
        gLogPath = [docs stringByAppendingPathComponent:@"LunaProbe.log"];
        [[NSFileManager defaultManager] createDirectoryAtPath:docs
                                  withIntermediateDirectories:YES
                                                   attributes:nil
                                                        error:nil];
        [@"" writeToFile:gLogPath atomically:NO encoding:NSUTF8StringEncoding error:nil];

        // Snapshot the pre-hook runtime state immediately.
        scanAllClasses(YES);

        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            probeStart();
        });

        // Periodic rescans catch lazy class registration and reward-video pages.
        dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, dispatch_get_main_queue());
        dispatch_source_set_timer(timer, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                                  (uint64_t)(2.0 * NSEC_PER_SEC), (uint64_t)(0.5 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(timer, ^{
            if (!gStarted) return;
            @autoreleasepool { scanAllClasses(NO); }
        });
        dispatch_resume(timer);

        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                            object:nil
                                                             queue:[NSOperationQueue mainQueue]
                                                        usingBlock:^(NSNotification *note) {
            if (!gStarted) return;
            lp_log(@"ACTIVE", @"app did become active");
            scanAllClasses(NO);
        }];
    }
}
