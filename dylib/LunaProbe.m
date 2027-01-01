// LunaProbe v2 — arm64/arm64e safe runtime probe for 汽水音乐 / libluna.dylib
//
// v1 froze the first screen because it scanned every class and installed a
// UIView didMoveToWindow hook inside a dyld constructor (main-thread block).
// v2 does ZERO work in constructor: it only schedules a 3-second background
// dispatch, uses pure-C logging, and hooks only low-frequency methods.
//
// Logs to Documents/LunaProbe.log + rolling UIPasteboard summary.

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <dlfcn.h>
#import <mach-o/dyld.h>
#import <pthread.h>
#import <stdarg.h>
#import <stdint.h>
#import <stdio.h>
#import <stdlib.h>
#import <string.h>
#import <dispatch/dispatch.h>

#define LP_START_DELAY   3.0
#define LP_SCAN_INTERVAL 5.0
#define LP_SCAN_MAX      12

static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static char gLogPath[1024] = {0};
static NSMutableSet<NSString *> *gSeen = nil;
static NSMutableString *gClip = nil;
static int gClipLines = 0;
static int gScanCount = 0;
static int gTotalHits = 0;
static BOOL gClipEnabled = NO;

static const char *kKeywords[] = {
    "bda", "ad", "reward", "incentive", "inspire", "splash", "video",
    "promo", "duration", "cloud", "config", "luna", "ttad",
    "权益", "广告", "跳过", "领取", "观看", "开通", "免广告", NULL
};

static int lp_lower(int c) {
    return (c >= 'A' && c <= 'Z') ? (c + 32) : c;
}

static BOOL lp_contains_ci(const char *hay, const char *needle) {
    if (!hay || !needle || !*needle) return NO;
    size_t nl = strlen(needle);
    for (const char *p = hay; *p; p++) {
        size_t k = 0;
        while (k < nl && p[k] && lp_lower((unsigned char)p[k]) == lp_lower((unsigned char)needle[k])) k++;
        if (k == nl) return YES;
    }
    return NO;
}

static BOOL lp_name_hit(const char *s) {
    if (!s) return NO;
    for (int i = 0; kKeywords[i] != NULL; i++) {
        if (lp_contains_ci(s, kKeywords[i])) return YES;
    }
    return NO;
}

static const char *lp_image_of_imp(IMP imp) {
    if (!imp) return "(null)";
    Dl_info info;
    memset(&info, 0, sizeof(info));
    if (dladdr((const void *)imp, &info) && info.dli_fname) {
        const char *slash = strrchr(info.dli_fname, '/');
        return slash ? slash + 1 : info.dli_fname;
    }
    return "(unknown)";
}

static BOOL lp_is_plugin_imp(IMP imp) {
    if (!imp) return NO;
    const char *img = lp_image_of_imp(imp);
    if (lp_contains_ci(img, "lunaprobe")) return NO;  // exclude our own hooks
    return lp_contains_ci(img, "luna") || lp_contains_ci(img, "plugin");
}

// Caller holds gLock.
static BOOL lp_add_once(NSMutableSet *set, NSString *key) {
    if (!set || !key) return NO;
    if ([set containsObject:key]) return NO;
    [set addObject:key];
    return YES;
}

static void lp_flush_clip_locked(void) {
    if (!gClipEnabled || !gClip || gClip.length == 0) return;
    NSString *text = [gClip copy];
    if (text.length > 3600) text = [text substringFromIndex:text.length - 3600];
    dispatch_async(dispatch_get_main_queue(), ^{
        @try { [UIPasteboard generalPasteboard].string = text; } @catch (NSException *e) {}
    });
}

static void lp_write(const char *tag, const char *fmt, ...) {
    char buf[1024];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);

    BOOL toClip = strcmp(tag, "LUNA") == 0 || strcmp(tag, "NEW") == 0 ||
                  strcmp(tag, "P") == 0 || strcmp(tag, "T") == 0 ||
                  strcmp(tag, "DONE") == 0;

    pthread_mutex_lock(&gLock);
    if (gLogPath[0]) {
        FILE *f = fopen(gLogPath, "a");
        if (f) {
            fprintf(f, "[LP][%s] %s\n", tag, buf);
            fclose(f);
        }
    }
    if (toClip && gClip) {
        [gClip appendFormat:@"[LP][%s] %s\n", tag, buf];
        if (gClip.length > 8000) {
            [gClip deleteCharactersInRange:NSMakeRange(0, gClip.length - 6000)];
        }
        gClipLines++;
        if (gClipLines % 10 == 0) lp_flush_clip_locked();
    }
    pthread_mutex_unlock(&gLock);
}

static void lp_inspect(Class cls, BOOL isMeta) {
    const char *cname = class_getName(cls);
    if (!cname) return;

    unsigned int count = 0;
    Method *methods = class_copyMethodList(cls, &count);
    if (!methods) return;

    for (unsigned int i = 0; i < count; i++) {
        SEL sel = method_getName(methods[i]);
        const char *sname = sel ? sel_getName(sel) : NULL;
        if (!sname) continue;
        IMP imp = method_getImplementation(methods[i]);
        BOOL plugin = lp_is_plugin_imp(imp);
        BOOL hit = lp_name_hit(cname) || lp_name_hit(sname);
        if (!plugin && !hit) continue;

        char dkey[768];
        snprintf(dkey, sizeof(dkey), "%s %s%s", cname, isMeta ? "+" : "-", sname);

        pthread_mutex_lock(&gLock);
        BOOL first = lp_add_once(gSeen, [NSString stringWithUTF8String:dkey]);
        pthread_mutex_unlock(&gLock);
        if (!first) continue;

        gTotalHits++;
        lp_write(plugin ? "LUNA" : "HIT",
                 "%s%c%s -> %s | %s %p",
                 isMeta ? "+" : "-", ' ', cname, sname, lp_image_of_imp(imp), (void *)imp);
    }
    free(methods);
}

static void lp_scan(void) {
    int n = objc_getClassList(NULL, 0);
    if (n <= 0) return;
    Class *buf = (Class *)malloc(sizeof(Class) * (size_t)n);
    if (!buf) return;
    n = objc_getClassList(buf, n);

    for (int i = 0; i < n; i++) {
        Class cls = buf[i];
        lp_inspect(cls, NO);
        Class meta = object_getClass((id)cls);
        lp_inspect(meta, YES);
    }
    free(buf);

    gScanCount++;
    lp_write("DONE", "scan=%d totalHits=%d classes=%d", gScanCount, gTotalHits, n);
    pthread_mutex_lock(&gLock);
    if (gScanCount % 3 == 0) lp_flush_clip_locked();
    pthread_mutex_unlock(&gLock);
}

#pragma mark - Low-frequency UI hooks

static void (*orig_present)(id, SEL, UIViewController *, BOOL, void (^)(void));

static void lp_present(id self, SEL _cmd, UIViewController *vc, BOOL animated, void (^completion)(void)) {
    const char *from = class_getName(object_getClass(self));
    const char *to = vc ? class_getName(object_getClass(vc)) : "(nil)";
    lp_write("P", "%s -> %s", from ? from : "?", to ? to : "?");
    if (orig_present) orig_present(self, _cmd, vc, animated, completion);
}

static void (*orig_title)(id, SEL, NSString *, UIControlState);

static void lp_setTitle(id self, SEL _cmd, NSString *title, UIControlState state) {
    if (title) {
        const char *s = [title UTF8String];
        if (s && lp_name_hit(s)) {
            char dkey[768];
            snprintf(dkey, sizeof(dkey), "T:%s", s);
            pthread_mutex_lock(&gLock);
            BOOL first = lp_add_once(gSeen, [NSString stringWithUTF8String:dkey]);
            pthread_mutex_unlock(&gLock);
            if (first) {
                lp_write("T", "%s [%s]", s, class_getName(object_getClass(self)));
            }
        }
    }
    if (orig_title) orig_title(self, _cmd, title, state);
}

static void lp_install_hooks(void) {
    Method m = class_getInstanceMethod([UIViewController class],
                                       @selector(presentViewController:animated:completion:));
    if (m) {
        orig_present = (void (*)(id, SEL, UIViewController *, BOOL, void (^)(void)))method_getImplementation(m);
        method_setImplementation(m, (IMP)lp_present);
    }
    Method t = class_getInstanceMethod([UIButton class], @selector(setTitle:forState:));
    if (t) {
        orig_title = (void (*)(id, SEL, NSString *, UIControlState))method_getImplementation(t);
        method_setImplementation(t, (IMP)lp_setTitle);
    }
    lp_write("INIT", "UI hooks installed (present + setTitle only)");
}

#pragma mark - Delayed start

static void lp_start(void) {
    @autoreleasepool {
        NSString *docs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
        snprintf(gLogPath, sizeof(gLogPath), "%s/LunaProbe.log", [docs UTF8String]);
        remove(gLogPath);

        gSeen = [NSMutableSet set];
        gClip = [NSMutableString string];
        gClipEnabled = YES;

        lp_write("INIT", "LunaProbe v2 started (background, delayed)");
        lp_write("INIT", "bundle=%s",
                 [[[NSBundle mainBundle] bundleIdentifier] UTF8String] ?: "?");

        uint32_t ic = _dyld_image_count();
        for (uint32_t i = 0; i < ic; i++) {
            const char *nm = _dyld_get_image_name(i);
            if (!nm) continue;
            if (strncmp(nm, "/System/", 8) == 0 ||
                strncmp(nm, "/usr/lib/", 9) == 0 ||
                strncmp(nm, "/Developer/", 11) == 0) continue;
            lp_write("IMAGE", "%u %s", i, nm);
        }

        lp_install_hooks();
        lp_scan();

        dispatch_queue_t q = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0);
        __block dispatch_source_t timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
        dispatch_source_set_timer(timer,
                                  dispatch_time(DISPATCH_TIME_NOW, (int64_t)(LP_SCAN_INTERVAL * NSEC_PER_SEC)),
                                  (uint64_t)(LP_SCAN_INTERVAL * NSEC_PER_SEC),
                                  (uint64_t)(0.5 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(timer, ^{
            @autoreleasepool {
                if (gScanCount >= LP_SCAN_MAX) {
                    dispatch_source_cancel(timer);
                    lp_write("INIT", "scan limit reached, stopped");
                    return;
                }
                lp_scan();
            }
        });
        dispatch_resume(timer);

        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                            object:nil
                                                             queue:[NSOperationQueue mainQueue]
                                                        usingBlock:^(NSNotification *note) {
            dispatch_async(q, ^{
                @autoreleasepool {
                    lp_write("ACTIVE", "app did become active");
                    lp_scan();
                }
            });
        }];
    }
}

__attribute__((constructor)) static void lp_ctor(void) {
    // ZERO ObjC / Foundation work here. Only schedule a delayed background start.
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(LP_START_DELAY * NSEC_PER_SEC)),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^{
        @autoreleasepool {
            @try { lp_start(); } @catch (NSException *e) {
                fprintf(stderr, "[LP] start exception: %s\n", [[e reason] UTF8String] ?: "?");
            }
        }
    });
}
