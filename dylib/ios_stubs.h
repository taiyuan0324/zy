// Minimal Darwin/iOS headers for cross-compiling LunaProbe with clang + lld on Linux.
// No Apple SDK required; all symbols are dynamically looked up at runtime on iOS.
#ifndef LP_IOS_STUBS_H
#define LP_IOS_STUBS_H

// Self-contained: no system headers (Apple target would pick up Linux glibc).
#define NULL ((void *)0)
typedef unsigned char uint8_t;
typedef unsigned short uint16_t;
typedef unsigned int uint32_t;
typedef unsigned long long uint64_t;
typedef signed char int8_t;
typedef signed short int16_t;
typedef signed int int32_t;
typedef signed long long int64_t;
typedef long long intptr_t;
typedef unsigned long long uintptr_t;
typedef unsigned long size_t;
typedef __builtin_va_list va_list;
#define va_start(ap, v) __builtin_va_start(ap, v)
#define va_end(ap) __builtin_va_end(ap)
typedef struct __sFILE FILE;
extern FILE *stderr;
FILE *fopen(const char *path, const char *mode);
int fprintf(FILE *f, const char *fmt, ...);
int fflush(FILE *f);
int fclose(FILE *f);
int remove(const char *path);
int snprintf(char *buf, size_t n, const char *fmt, ...);
int vsnprintf(char *buf, size_t n, const char *fmt, va_list ap);
void *malloc(size_t n);
void free(void *p);
size_t strlen(const char *s);
char *strrchr(const char *s, int c);
int strncmp(const char *a, const char *b, size_t n);
int strcmp(const char *a, const char *b);
char *strstr(const char *h, const char *n);
void *memset(void *p, int c, size_t n);
void *memcpy(void *dst, const void *src, size_t n);

typedef signed char BOOL;
#define YES 1
#define NO 0
#define nil ((id)0)
typedef unsigned long UIControlState;

typedef unsigned long NSUInteger;
typedef struct { NSUInteger location; NSUInteger length; } NSRange;
#define NSMakeRange(loc, len) ((NSRange){ (loc), (len) })

typedef struct objc_object *id;
typedef struct objc_class *Class;
typedef struct objc_selector *SEL;
typedef struct objc_method *Method;
typedef void (*IMP)(void *, SEL, ...);

Class objc_getClass(const char *name);
int objc_getClassList(Class *buffer, int bufferCount);
Method class_getInstanceMethod(Class cls, SEL name);
SEL sel_registerName(const char *name);
const char *sel_getName(SEL sel);
const char *class_getName(Class cls);
Class class_getSuperclass(Class cls);
Class object_getClass(id obj);
Method *class_copyMethodList(Class cls, unsigned int *outCount);
SEL method_getName(Method m);
IMP method_getImplementation(Method m);
const char *method_getTypeEncoding(Method m);
IMP method_setImplementation(Method m, IMP imp);

typedef struct {
    int __lp_mutex_opaque[16];
} pthread_mutex_t;
#define PTHREAD_MUTEX_INITIALIZER {{0}}
int pthread_mutex_lock(pthread_mutex_t *);
int pthread_mutex_unlock(pthread_mutex_t *);

typedef struct {
    const char *dli_fname;
    void *dli_fbase;
    const char *dli_sname;
    void *dli_saddr;
} Dl_info;
int dladdr(const void *addr, Dl_info *info);

typedef void *dispatch_queue_t;
typedef void *dispatch_source_t;
typedef uint64_t dispatch_time_t;
#define NSEC_PER_SEC 1000000000ULL
#define DISPATCH_QUEUE_PRIORITY_BACKGROUND 0
#define DISPATCH_SOURCE_TYPE_TIMER 0
#define DISPATCH_QUEUE_SERIAL NULL
#define DISPATCH_TIME_NOW 0ULL
dispatch_queue_t dispatch_get_global_queue(long identifier, unsigned long flags);
dispatch_queue_t dispatch_get_main_queue(void);
dispatch_queue_t dispatch_queue_create(const char *label, void *attr);
void dispatch_async(dispatch_queue_t queue, void (^block)(void));
void dispatch_after(dispatch_time_t when, dispatch_queue_t queue, void (^block)(void));
dispatch_time_t dispatch_time(dispatch_time_t when, int64_t delta);
dispatch_source_t dispatch_source_create(long type, uintptr_t handle, uintptr_t mask, dispatch_queue_t queue);
void dispatch_source_set_timer(dispatch_source_t source, dispatch_time_t start, uint64_t interval, uint64_t leeway);
void dispatch_source_set_event_handler(dispatch_source_t source, void (^handler)(void));
void dispatch_resume(dispatch_source_t source);
void dispatch_source_cancel(dispatch_source_t source);

@class NSString;

@interface NSObject
+ (instancetype)alloc;
+ (Class)class;
- (NSString *)description;
@end

@interface NSString : NSObject
+ (instancetype)string;
+ (instancetype)stringWithUTF8String:(const char *)s;
- (NSString *)stringByAppendingPathComponent:(NSString *)s;
- (const char *)UTF8String;
- (NSUInteger)length;
- (NSString *)substringFromIndex:(NSUInteger)idx;
- (id)copy;
@end

@interface NSMutableString : NSString
- (void)appendFormat:(NSString *)fmt, ...;
- (void)deleteCharactersInRange:(NSRange)range;
@end

@interface NSSet : NSObject
+ (instancetype)set;
- (BOOL)containsObject:(id)obj;
- (void)addObject:(id)obj;
@end
@interface NSMutableSet : NSSet
@end

@interface NSBundle : NSObject
+ (instancetype)mainBundle;
- (NSString *)bundleIdentifier;
@end

@interface NSFileManager : NSObject
+ (instancetype)defaultManager;
- (BOOL)createDirectoryAtPath:(NSString *)path withIntermediateDirectories:(BOOL)create attributes:(id)attrs error:(id *)err;
@end

NSString *NSHomeDirectory(void);

@interface NSException : NSObject
- (NSString *)reason;
@end

@interface UIPasteboard : NSObject
+ (instancetype)generalPasteboard;
@property (nonatomic, copy) NSString *string;
@end

@interface UIControl : NSObject
- (void)sendActionsForControlEvents:(unsigned long long)events;
@end
#define UIControlEventTouchUpInside 64

@interface UIButton : UIControl
+ (Class)class;
@end

@interface UIViewController : NSObject
+ (Class)class;
@end

#endif
