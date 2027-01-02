// LunaProbe v3 — runtime hook probe for 汽水音乐 CSJ reward / splash ads
//
// v2 proved method_setImplementation works on this device ([P]/[T] fired).
// v3 waits (on a background queue) for the late-loaded CSJ classes, installs
// real ObjC runtime hooks, logs type encodings + raw argument values, and
// attempts to compress the reward duration at the source.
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
#define LP_SCAN_INTERVAL 2.0
#define LP_SCAN_MAX      30
#define LP_MAX_HOOKS     40

typedef void (*LPOrig4)(id, SEL, uint64_t, uint64_t, uint64_t, uint64_t);

static pthread_mutex_t gLock = PTHREAD_MUTEX_INITIALIZER;
static char gLogPath[1024] = {0};
static FILE *gLogFile = NULL;
static NSMutableSet<NSString *> *gSeen = nil;
static NSMutableString *gClip = nil;
static int gClipLines = 0;
static int gScanCount = 0;
static int gTotalHits = 0;
static BOOL gClipEnabled = NO;
static BOOL gRewardReady = NO;
static BOOL gRewardFastFired = NO;

typedef struct { Class cls; SEL sel; IMP orig; } LPEntry;
static LPEntry gEntries[LP_MAX_HOOKS];
static int gHookCount = 0;

static const char *kKeywords[] = {
    "bda", "ad", "reward", "incentive", "inspire", "splash", "video",
    "promo", "duration", "cloud", "config", "luna", "ttad",
    "权益", "广告", "跳过", "领取", "观看", "开通", "免广告", NULL
};

static int lp_lower(int c) { return (c >= 'A' && c <= 'Z') ? (c + 32) : c; }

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

static const char *lp_full_image_of_imp(IMP imp) {
    if (!imp) return "";
    Dl_info info;
    memset(&info, 0, sizeof(info));
    if (dladdr((const void *)imp, &info) && info.dli_fname) return info.dli_fname;
    return "";
}

// Any injected dylib other than LunaProbe itself is the "original plugin".
static BOOL lp_is_plugin_imp(IMP imp) {
    if (!imp) return NO;
    const char *p = lp_full_image_of_imp(imp);
    if (!p || !*p) return NO;
    if (strstr(p, "LunaProbe")) return NO;
    if (strstr(p, "/System/") || strstr(p, "/usr/lib/") ||
        strstr(p, "/private/preboot/") || strstr(p, "/Library/Frameworks/")) return NO;
    if (strstr(p, "SchubertAppStore.app/SchubertAppStore")) return NO;
    return strstr(p, ".dylib") != NULL;
}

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

    BOOL toClip = strcmp(tag, "LUNA") == 0 || strcmp(tag, "REWARD") == 0 ||
                  strcmp(tag, "SPLASH") == 0 || strcmp(tag, "T") == 0 ||
                  strcmp(tag, "DONE") == 0;

    pthread_mutex_lock(&gLock);
    if (gLogFile) {
        fprintf(gLogFile, "[LP][%s] %s\n", tag, buf);
        fflush(gLogFile);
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

static double lp_as_double(uint64_t v) { double d = 0; memcpy(&d, &v, sizeof(d)); return d; }

static BOOL lp_is_kind(Class c, Class target) {
    for (Class x = c; x; x = class_getSuperclass(x)) if (x == target) return YES;
    return NO;
}

static IMP lp_orig_for(id self, SEL sel) {
    Class c = object_getClass(self);
    IMP best = NULL;
    Class bestCls = NULL;
    for (int i = 0; i < gHookCount; i++) {
        if (gEntries[i].sel != sel) continue;
        if (!lp_is_kind(c, gEntries[i].cls)) continue;
        if (!best || gEntries[i].cls == c ||
            (bestCls && lp_is_kind(gEntries[i].cls, bestCls))) {
            best = gEntries[i].orig;
            bestCls = gEntries[i].cls;
        }
    }
    return best;
}

static Method lp_find_own_method(Class c, SEL sel) {
    unsigned int n = 0;
    Method *ms = class_copyMethodList(c, &n);
    Method found = NULL;
    for (unsigned int i = 0; i < n; i++) {
        if (method_getName(ms[i]) == sel) { found = ms[i]; break; }
    }
    free(ms);
    return found;
}

#pragma mark - Exact-signature reward hooks (verified via v4 type encodings)

typedef void (*LPOrigV)(id, SEL);
typedef void (*LPOrigD)(id, SEL, double);
typedef void (*LPOrigQ)(id, SEL, long long);
typedef void (*LPOrigID)(id, SEL, id, double);
typedef void (*LPOrigDQ)(id, SEL, double, long long);
typedef void (*LPOrigDBB)(id, SEL, double, long long, id, id);

#define LP_TARGET_SEC 1.0
#define LP_TARGET_INT 1

// v24@0:8q16 -> void, long long seconds
static void lp_hook_timerUpdate(id self, SEL _cmd, long long sec) {
    lp_write("REWARD", "FIRED onRewardTimerUpdate: sec=%lld -> 1", sec);
    IMP orig = lp_orig_for(self, _cmd);
    if (orig) ((LPOrigQ)orig)(self, _cmd, LP_TARGET_INT);
    if (!gRewardFastFired && sec > 2) {
        gRewardFastFired = YES;
        SEL outSel = sel_registerName("onRewardTimerOut");
        IMP outImp = lp_orig_for(self, outSel);
        lp_write("REWARD", "FASTFIRE onRewardTimerOut at %lld", sec);
        if (outImp) ((LPOrigV)outImp)(self, outSel);
    }
}

// v16@0:8
static void lp_hook_timerOut(id self, SEL _cmd) {
    lp_write("REWARD", "FIRED onRewardTimerOut");
    IMP orig = lp_orig_for(self, _cmd);
    if (orig) ((LPOrigV)orig)(self, _cmd);
}

// v32@0:8@16d24 -> void, id, double duration
static void lp_hook_playedRewardTime(id self, SEL _cmd, id rewardObj, double duration) {
    const char *objStr = rewardObj ? ([[rewardObj description] UTF8String] ?: "?") : "nil";
    lp_write("REWARD", "FIRED playerDidPlayedRewardTime:duration: obj=%s dur=%.3f -> 1.0", objStr, duration);
    IMP orig = lp_orig_for(self, _cmd);
    if (orig) ((LPOrigID)orig)(self, _cmd, rewardObj, LP_TARGET_SEC);
}

// v32@0:8d16q24 -> void, double duration, long long type
static void lp_hook_sendVerified(id self, SEL _cmd, double duration, long long type) {
    lp_write("REWARD", "FIRED %s dur=%.3f type=%lld -> 1.0", sel_getName(_cmd), duration, type);
    IMP orig = lp_orig_for(self, _cmd);
    if (orig) ((LPOrigDQ)orig)(self, _cmd, LP_TARGET_SEC, type);
}

// v48@0:8d16q24@?32@?40 -> void, double duration, long long type, block, block
static void lp_hook_verifyReward(id self, SEL _cmd, double duration, long long type, id succ, id fail) {
    lp_write("REWARD", "FIRED verifyRewardWithDurationTime: dur=%.3f type=%lld -> 1.0", duration, type);
    IMP orig = lp_orig_for(self, _cmd);
    if (orig) ((LPOrigDBB)orig)(self, _cmd, LP_TARGET_SEC, type, succ, fail);
}

// v24@0:8q16 -> void, long long
static void lp_hook_skipRewardDuration(id self, SEL _cmd, long long dur) {
    lp_write("REWARD", "FIRED skipRewardDuration: %lld -> 1", dur);
    IMP orig = lp_orig_for(self, _cmd);
    if (orig) ((LPOrigQ)orig)(self, _cmd, LP_TARGET_INT);
}

// v24@0:8d16 -> void, double
static void lp_hook_setShowDuration(id self, SEL _cmd, double dur) {
    lp_write("REWARD", "FIRED setShowDuration: %.3f -> 1.0", dur);
    IMP orig = lp_orig_for(self, _cmd);
    if (orig) ((LPOrigD)orig)(self, _cmd, LP_TARGET_SEC);
}

// Transparent 4-slot forwarding for id / id+BOOL methods
static void lp_hook_rewardGeneric(id self, SEL _cmd, uint64_t a, uint64_t b, uint64_t c, uint64_t d) {
    lp_write("REWARD", "FIRED %s a=%lld b=%lld", sel_getName(_cmd), (long long)a, (long long)b);
    IMP orig = lp_orig_for(self, _cmd);
    if (orig) ((LPOrig4)orig)(self, _cmd, a, b, c, d);
}

static void lp_hook_rewardClose(id self, SEL _cmd, uint64_t a, uint64_t b, uint64_t c, uint64_t d) {
    lp_write("REWARD", "FIRED rewardAdDidClose");
    gRewardFastFired = NO;
    IMP orig = lp_orig_for(self, _cmd);
    if (orig) ((LPOrig4)orig)(self, _cmd, a, b, c, d);
}

static void lp_hook_splashGeneric(id self, SEL _cmd, uint64_t a, uint64_t b, uint64_t c, uint64_t d) {
    lp_write("SPLASH", "FIRED %s on %s", sel_getName(_cmd), class_getName(object_getClass(self)));
    IMP orig = lp_orig_for(self, _cmd);
    if (orig) ((LPOrig4)orig)(self, _cmd, a, b, c, d);
}

typedef struct {
    const char *cls;
    const char *sel;
    IMP repl;
    const char *tag;
} LPHookSpec;

static void lp_install_spec(const LPHookSpec *sp) {
    if (gHookCount >= LP_MAX_HOOKS) return;
    Class c = objc_getClass(sp->cls);
    if (!c) {
        lp_write("REWARD", "WAIT class missing: %s", sp->cls);
        return;
    }
    SEL sel = sel_registerName(sp->sel);
    Method m = lp_find_own_method(c, sel);
    if (!m) {
        lp_write("REWARD", "WAIT method missing: %s -> %s", sp->cls, sp->sel);
        return;
    }
    IMP orig = method_getImplementation(m);
    const char *enc = method_getTypeEncoding(m);
    lp_write(sp->tag, "HOOK %s -> %s type=%s orig=%p", sp->cls, sp->sel, enc ? enc : "?", (void *)orig);
    gEntries[gHookCount].cls = c;
    gEntries[gHookCount].sel = sel;
    gEntries[gHookCount].orig = orig;
    gHookCount++;
    method_setImplementation(m, sp->repl);
}

static void lp_scan(void);

static void lp_install_reward_hooks(void) {
    static const LPHookSpec specs[] = {
        {"CSJWebViewControllerViewModel", "onRewardTimerUpdate:", (IMP)lp_hook_timerUpdate, "REWARD"},
        {"CSJWebViewControllerViewModel", "onRewardTimerOut", (IMP)lp_hook_timerOut, "REWARD"},
        {"CSJRewardFullScreenBaseVM", "playerDidPlayedRewardTime:duration:", (IMP)lp_hook_playedRewardTime, "REWARD"},
        {"CSJRewardFullScreenBaseVM", "sendVerifiedRewardWithDuration:type:", (IMP)lp_hook_sendVerified, "REWARD"},
        {"CSJExpressRewardFullScreenVM", "nativeExpressRewardedVideoDidPlayRewardTime:", (IMP)lp_hook_rewardGeneric, "REWARD"},
        {"CSJExpressRewardFullScreenVM", "sendVerifiedRewardWithDuration:type:", (IMP)lp_hook_sendVerified, "REWARD"},
        {"CSJExpressRewardFullScreenVM", "verifyRewardWithDurationTime:type:success:fail:", (IMP)lp_hook_verifyReward, "REWARD"},
        {"CSJRewardedVideoWebViewControllerVM", "skipRewardDuration:", (IMP)lp_hook_skipRewardDuration, "REWARD"},
        {"CSJNativeExpressRewardedVideoAd", "setShowDuration:", (IMP)lp_hook_setShowDuration, "REWARD"},
        {"CSJUgenAggregationAdapter", "countDownTopBarDidReachRewardTime:", (IMP)lp_hook_rewardGeneric, "REWARD"},
        {"STAd.RewardAdCsjBaseTask", "nativeExpressRewardedVideoAdServerRewardDidSucceed:verify:", (IMP)lp_hook_rewardGeneric, "REWARD"},
        {"STAd.RewardAdCsjBaseTask", "nativeExpressRewardedVideoAdDidClickSkip:", (IMP)lp_hook_rewardGeneric, "REWARD"},
        {"STAd.RewardAdCsjBaseTask", "nativeExpressRewardedVideoAdDidClose:", (IMP)lp_hook_rewardClose, "REWARD"},
        {"STAd.SplashAdCsjTask", "splashAdDidShow:", (IMP)lp_hook_splashGeneric, "SPLASH"},
        {"STAd.SplashAdCsjTask", "splashAdRenderSuccess:", (IMP)lp_hook_splashGeneric, "SPLASH"},
        {NULL, NULL, NULL, NULL}
    };
    for (int i = 0; specs[i].cls != NULL; i++) lp_install_spec(&specs[i]);
    gRewardReady = YES;
    lp_write("REWARD", "INSTALL DONE hooks=%d", gHookCount);
    lp_scan();
    pthread_mutex_lock(&gLock);
    lp_flush_clip_locked();
    pthread_mutex_unlock(&gLock);
}

#pragma mark - Passive scan + UI hooks (from v2)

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
        if (!plugin) continue;
        char dkey[768];
        snprintf(dkey, sizeof(dkey), "%s %s%s", cname, isMeta ? "+" : "-", sname);
        pthread_mutex_lock(&gLock);
        BOOL first = lp_add_once(gSeen, [NSString stringWithUTF8String:dkey]);
        pthread_mutex_unlock(&gLock);
        if (!first) continue;
        gTotalHits++;
        lp_write("PLUGIN", "HOOKED %s%c%s -> %s | %s %p",
                 isMeta ? "+" : "-", ' ', cname, sname, lp_full_image_of_imp(imp), (void *)imp);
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
        lp_inspect(buf[i], NO);
        lp_inspect(object_getClass((id)buf[i]), YES);
    }
    free(buf);
    gScanCount++;
    lp_write("DONE", "scan=%d totalHits=%d classes=%d", gScanCount, gTotalHits, n);
    pthread_mutex_lock(&gLock);
    if (gScanCount % 3 == 0) lp_flush_clip_locked();
    pthread_mutex_unlock(&gLock);
}

static void (*orig_present)(id, SEL, UIViewController *, BOOL, void (^)(void));
static void lp_present(id self, SEL _cmd, UIViewController *vc, BOOL animated, void (^completion)(void)) {
    lp_write("P", "%s -> %s",
             class_getName(object_getClass(self)) ?: "?",
             vc ? (class_getName(object_getClass(vc)) ?: "?") : "(nil)");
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
            const char *cn = class_getName(object_getClass(self)) ?: "?";
            if (first) lp_write("T", "%s [%s]", s, cn);
        }
    }
    if (orig_title) orig_title(self, _cmd, title, state);
}

static void lp_install_ui_hooks(void) {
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
}

#pragma mark - Entry

static void lp_start(void) {
    @autoreleasepool {
        NSString *docs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
        snprintf(gLogPath, sizeof(gLogPath), "%s/LunaProbe.log", [docs UTF8String]);
        remove(gLogPath);
        gLogFile = fopen(gLogPath, "w");

        gSeen = [NSMutableSet set];
        gClip = [NSMutableString string];
        gClipEnabled = YES;

        lp_write("INIT", "LunaProbe v7 started (harvest original plugin hooks)");
        uint32_t ic2 = _dyld_image_count();
        for (uint32_t i = 0; i < ic2; i++) {
            const char *nm2 = _dyld_get_image_name(i);
            if (!nm2) continue;
            if (strstr(nm2, "/Frameworks/") && (strstr(nm2, ".dylib") || strstr(nm2, ".framework/"))) {
                lp_write("IMAGE", "%u %s", i, nm2);
            }
        }
        lp_install_ui_hooks();

        // Dedicated serial queue: never blocked by class scanning.
        dispatch_queue_t rq = dispatch_queue_create("lp.reward.queue", DISPATCH_QUEUE_SERIAL);
        dispatch_async(rq, ^{
            @autoreleasepool {
                lp_write("REWARD", "WAIT started csj=%d stad=%d",
                         objc_getClass("CSJWebViewControllerViewModel") ? 1 : 0,
                         objc_getClass("STAd.RewardAdCsjBaseTask") ? 1 : 0);
            }
        });

        dispatch_source_t wt = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, rq);
        __block dispatch_source_t waitTimer = wt;
        static int waitTicks = 0;
        dispatch_source_set_timer(wt, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                                  (uint64_t)(0.5 * NSEC_PER_SEC), (uint64_t)(0.1 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(wt, ^{
            @autoreleasepool {
                waitTicks++;
                if (gRewardReady || waitTicks > 120) {
                    dispatch_source_cancel(waitTimer);
                    if (!gRewardReady) lp_write("REWARD", "WAIT timeout: CSJ classes never appeared");
                    return;
                }
                if (objc_getClass("CSJWebViewControllerViewModel")) {
                    lp_install_reward_hooks();
                } else if (waitTicks % 10 == 0) {
                    lp_write("REWARD", "WAIT csj=%d stad=%d ticks=%d",
                             objc_getClass("CSJWebViewControllerViewModel") ? 1 : 0,
                             objc_getClass("STAd.RewardAdCsjBaseTask") ? 1 : 0, waitTicks);
                }
            }
        });
        dispatch_resume(wt);

        dispatch_queue_t q = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0);
        dispatch_async(q, ^{ @autoreleasepool { lp_scan(); } });

        dispatch_source_t st = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
        dispatch_source_set_timer(st, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(LP_SCAN_INTERVAL * NSEC_PER_SEC)),
                                  (uint64_t)(LP_SCAN_INTERVAL * NSEC_PER_SEC), (uint64_t)(0.5 * NSEC_PER_SEC));
        dispatch_source_set_event_handler(st, ^{
            @autoreleasepool {
                if (gScanCount >= LP_SCAN_MAX) { dispatch_source_cancel(st); return; }
                lp_scan();
            }
        });
        dispatch_resume(st);
    }
}

__attribute__((constructor)) static void lp_ctor(void) {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(LP_START_DELAY * NSEC_PER_SEC)),
                   dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_BACKGROUND, 0), ^{
        @autoreleasepool {
            @try { lp_start(); } @catch (NSException *e) {
                fprintf(stderr, "[LP] start exception: %s\n", [[e reason] UTF8String] ?: "?");
            }
        }
    });
}
