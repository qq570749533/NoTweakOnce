// NoTweakOnce —— 长按主屏应用图标，本次启动不加载任何插件（一次性）。
// 链路：长按菜单追加「无插件启动」→ 点击挂内存标记并结束旧进程 →
// 进程创建时 hook FBProcessManager，往命中应用的启动环境注入 _MSSafeMode/_SafeMode，
// 注入器识别后跳过全部插件。标记带 TTL 且延迟释放，下次启动自动恢复。

#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <os/lock.h>

// ---- 私有类型前置声明（只声明用到的部分） ----
@interface SBIconView : NSObject
- (NSString *)applicationBundleIdentifier;
- (NSString *)applicationBundleIdentifierForShortcuts;
@end

@interface FBProcessManager : NSObject
@end

@interface FBProcessExecutionContext : NSObject
@property (nonatomic, copy) NSDictionary *environment;
@property (nonatomic, copy) id identity;
@end

@interface RBSProcessIdentity : NSObject
@property (readonly, copy, nonatomic) NSString *embeddedApplicationIdentifier;
@end

@interface SBSApplicationShortcutItem : NSObject
@property (nonatomic, copy) NSString *type;
@property (nonatomic, copy) NSString *localizedTitle;
@property (nonatomic, copy) NSString *bundleIdentifierToLaunch;
@end

extern void BKSTerminateApplicationForReasonAndReportWithDescription(NSString *bundleID, int reason,
                                                                    BOOL report, NSString *description);

static NSString *const kNTShortcutType = @"com.notweakonce.launchWithoutTweaks";
static const NSTimeInterval kNTMarkTTL = 45.0;        // 标记最长存活，防止点了没启动一直挂着
static const NSTimeInterval kNTReleaseDelay = 20.0;   // 注入后延迟释放，覆盖 bootstrap/create 两条路径

// ---- 一次性标记：同进程内存态即可（FBProcessManager 就在 SpringBoard 里），不落盘 ----
static os_unfair_lock gNTLock = OS_UNFAIR_LOCK_INIT;
static NSString *gNTBundleID = nil;
static NSTimeInterval gNTSince = 0;
static NSInteger gNTGeneration = 0;

static NSTimeInterval nt_now(void) { return [NSDate timeIntervalSinceReferenceDate]; }

static void nt_clearLocked(void) {
    gNTBundleID = nil;
    gNTSince = 0;
    gNTGeneration++;
}

static NSString *nt_iconBundleID(SBIconView *iconView) {
    if ([iconView respondsToSelector:@selector(applicationBundleIdentifier)]) {
        return [iconView applicationBundleIdentifier];
    }
    if ([iconView respondsToSelector:@selector(applicationBundleIdentifierForShortcuts)]) {
        return [iconView applicationBundleIdentifierForShortcuts];
    }
    return nil;
}

// 1) 挂标记：记下目标 bundle id 与时间戳，TTL 到点自动失效
static void nt_armMark(NSString *bundleID) {
    if (!bundleID.length) return;
    os_unfair_lock_lock(&gNTLock);
    gNTBundleID = [bundleID copy];
    gNTSince = nt_now();
    NSInteger gen = ++gNTGeneration;
    os_unfair_lock_unlock(&gNTLock);

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kNTMarkTTL * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        os_unfair_lock_lock(&gNTLock);
        if (gNTGeneration == gen) nt_clearLocked();
        os_unfair_lock_unlock(&gNTLock);
    });
}

// 2) 消费标记：命中即返回 YES；延迟释放而不是立刻删，避免 bootstrap 与 create 只命中一次
static BOOL nt_consumeMark(NSString *bundleID) {
    if (!bundleID.length) return NO;
    BOOL hit = NO;
    NSInteger gen = 0;
    os_unfair_lock_lock(&gNTLock);
    if (gNTBundleID) {
        if (nt_now() - gNTSince > kNTMarkTTL) {
            nt_clearLocked();
        } else if ([gNTBundleID isEqualToString:bundleID]) {
            hit = YES;
            gen = gNTGeneration;
        }
    }
    os_unfair_lock_unlock(&gNTLock);

    if (!hit) return NO;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(kNTReleaseDelay * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        os_unfair_lock_lock(&gNTLock);
        if (gNTGeneration == gen) nt_clearLocked();
        os_unfair_lock_unlock(&gNTLock);
    });
    return YES;
}

static void nt_applySafeMode(FBProcessExecutionContext *ctx) {
    NSString *bid = [ctx.identity embeddedApplicationIdentifier];
    if (!nt_consumeMark(bid)) return;
    NSMutableDictionary *env = [ctx.environment mutableCopy] ?: [NSMutableDictionary dictionary];
    env[@"_MSSafeMode"] = @"1";
    env[@"_SafeMode"] = @"1";
    ctx.environment = env;
}

// ---- 原始 IMP ----
static IMP origShortcutItems = NULL;
static IMP origActivate = NULL;
static IMP origBootstrap = NULL;
static IMP origCreate = NULL;

@interface SBIconView (NT)
- (NSArray *)nt_applicationShortcutItems;
+ (void)nt_activateShortcut:(SBSApplicationShortcutItem *)item
        withBundleIdentifier:(NSString *)bundleID
                forIconView:(id)iconView;
@end

@implementation SBIconView (NT)

- (NSArray *)nt_applicationShortcutItems {
    if (!origShortcutItems) return nil;
    NSArray *items = ((NSArray *(*)(id, SEL))origShortcutItems)(self, _cmd);
    NSString *bid = nt_iconBundleID(self);
    if (!bid.length) return items;

    for (SBSApplicationShortcutItem *existing in items) {
        if ([existing.type isEqualToString:kNTShortcutType]) return items;   // 已在，不重复追加
    }

    SBSApplicationShortcutItem *item = [[SBSApplicationShortcutItem alloc] init];
    if (!item) return items;
    item.type = kNTShortcutType;
    item.localizedTitle = @"无插件启动";
    item.bundleIdentifierToLaunch = bid;

    NSMutableArray *out = [items mutableCopy] ?: [NSMutableArray array];
    [out addObject:item];
    return out;
}

+ (void)nt_activateShortcut:(SBSApplicationShortcutItem *)item
        withBundleIdentifier:(NSString *)bundleID
                forIconView:(id)iconView {
    if ([item.type isEqualToString:kNTShortcutType]) {
        nt_armMark(bundleID);
        // 结束在跑的旧实例，随后的启动才会新建进程、吃到环境变量
        BKSTerminateApplicationForReasonAndReportWithDescription(bundleID, 5, NO,
                                                                 @"NoTweakOnce - launch without tweaks");
    }
    if (origActivate) {
        ((void (*)(id, SEL, id, NSString *, id))origActivate)(self, _cmd, item, bundleID, iconView);
    }
}

@end

@interface FBProcessManager (NT)
- (id)nt_bootstrapProcessWithExecutionContext:(FBProcessExecutionContext *)ctx
                                synchronously:(BOOL)sync
                                        error:(id *)error;
- (id)nt_createProcessWithExecutionContext:(FBProcessExecutionContext *)ctx;
@end

@implementation FBProcessManager (NT)

- (id)nt_bootstrapProcessWithExecutionContext:(FBProcessExecutionContext *)ctx
                                synchronously:(BOOL)sync
                                        error:(id *)error {
    nt_applySafeMode(ctx);
    return ((id (*)(id, SEL, id, BOOL, id *))origBootstrap)(self, _cmd, ctx, sync, error);
}

- (id)nt_createProcessWithExecutionContext:(FBProcessExecutionContext *)ctx {
    nt_applySafeMode(ctx);
    return ((id (*)(id, SEL, id))origCreate)(self, _cmd, ctx);
}

@end

@interface NTHooks : NSObject
@end

@implementation NTHooks

static void nt_swapInstance(Class cls, SEL original, SEL replacement, IMP *origOut) {
    if (!cls) return;
    Method m = class_getInstanceMethod(cls, original);
    Method r = class_getInstanceMethod(cls, replacement);
    if (!m || !r) return;
    if (origOut) *origOut = method_getImplementation(m);
    method_exchangeImplementations(m, r);
}

static void nt_swapClass(Class cls, SEL original, SEL replacement, IMP *origOut) {
    if (!cls) return;
    Method m = class_getClassMethod(cls, original);
    Method r = class_getClassMethod(cls, replacement);
    if (!m || !r) return;
    if (origOut) *origOut = method_getImplementation(m);
    method_exchangeImplementations(m, r);
}

+ (void)load {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class iconView = objc_getClass("SBIconView");
        if (iconView) {
            nt_swapInstance(iconView, @selector(applicationShortcutItems),
                            @selector(nt_applicationShortcutItems), &origShortcutItems);
            nt_swapClass(iconView, @selector(activateShortcut:withBundleIdentifier:forIconView:),
                         @selector(nt_activateShortcut:withBundleIdentifier:forIconView:), &origActivate);
        }

        Class procMgr = objc_getClass("FBProcessManager");
        if (procMgr) {
            nt_swapInstance(procMgr, @selector(_bootstrapProcessWithExecutionContext:synchronously:error:),
                            @selector(nt_bootstrapProcessWithExecutionContext:synchronously:error:),
                            &origBootstrap);
            nt_swapInstance(procMgr, @selector(_createProcessWithExecutionContext:),
                            @selector(nt_createProcessWithExecutionContext:), &origCreate);
        }
    });
}

@end
