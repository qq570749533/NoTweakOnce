// NoTweakOnce —— 长按主屏应用图标，本次启动不加载任何插件（一次性有效）。
// 链路：长按菜单追加「无插件启动」项 → 点击写一次性标记并杀掉目标进程 →
// 进程创建时 hook FBProcessManager，对标记应用往环境注入 _MSSafeMode/_SafeMode，
// 由注入器识别后跳过全部插件；标记读完即清除，下次启动恢复正常。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>

// ---- 私有类型前置声明 ----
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

extern void BKSTerminateApplicationForReasonAndReportWithDescription(NSString *bundleID, int reason, BOOL report, NSString *description);

static NSString *const kNTOneTimeFile = @"/var/mobile/Library/Preferences/com.notweakonce.onetime.plist";
static NSString *const kNTShortcutType = @"com.notweakonce.launchWithoutTweaks";

// ---- 一次性标记（SpringBoard 写，FBProcessManager 读，跨进程共享） ----
static NSString *nt_readOneTimeID(void) {
    return [NSDictionary dictionaryWithContentsOfFile:kNTOneTimeFile][@"oneTimeAppID"];
}

static void nt_writeOneTimeID(NSString *bundleID) {
    if (bundleID.length) {
        [@{ @"oneTimeAppID": bundleID } writeToFile:kNTOneTimeFile atomically:YES];
    } else {
        [[NSFileManager defaultManager] removeItemAtPath:kNTOneTimeFile error:nil];
    }
}

static NSString *nt_iconViewBundleID(SBIconView *iconView) {
    if ([iconView respondsToSelector:@selector(applicationBundleIdentifier)]) return [iconView applicationBundleIdentifier];
    if ([iconView respondsToSelector:@selector(applicationBundleIdentifierForShortcuts)]) return [iconView applicationBundleIdentifierForShortcuts];
    return nil;
}

// 命中一次性标记的应用：往启动环境塞安全模式变量，随后清除标记。
static void nt_injectSafeModeIfNeeded(FBProcessExecutionContext *ctx) {
    NSString *oneTime = nt_readOneTimeID();
    if (!oneTime.length) return;
    NSString *bid = [ctx.identity embeddedApplicationIdentifier];
    if (!bid || ![bid isEqualToString:oneTime]) return;

    NSMutableDictionary *env = [ctx.environment mutableCopy] ?: [NSMutableDictionary dictionary];
    env[@"_MSSafeMode"] = @(1);
    env[@"_SafeMode"] = @(1);
    ctx.environment = env;

    nt_writeOneTimeID(nil);
}

// ---- 原始 IMP 缓存 ----
static IMP origShortcutItems = NULL;
static IMP origActivate = NULL;
static IMP origBootstrap = NULL;
static IMP origCreate = NULL;

@interface SBIconView (NT)
- (NSArray *)nt_applicationShortcutItems;
+ (void)nt_activateShortcut:(SBSApplicationShortcutItem *)item withBundleIdentifier:(NSString *)bid forIconView:(id)iconView;
@end

@implementation SBIconView (NT)

- (NSArray *)nt_applicationShortcutItems {
    NSArray *origItems = ((NSArray * (*)(id, SEL))origShortcutItems)(self, _cmd);
    NSString *bid = nt_iconViewBundleID(self);
    if (!bid) return origItems;

    SBSApplicationShortcutItem *item = [[SBSApplicationShortcutItem alloc] init];
    item.type = kNTShortcutType;
    item.localizedTitle = @"无插件启动";
    item.bundleIdentifierToLaunch = bid;

    NSMutableArray *out = [origItems mutableCopy] ?: [NSMutableArray array];
    [out addObject:item];
    return out;
}

+ (void)nt_activateShortcut:(SBSApplicationShortcutItem *)item withBundleIdentifier:(NSString *)bid forIconView:(id)iconView {
    if ([item.type isEqualToString:kNTShortcutType]) {
        nt_writeOneTimeID(bid);
        BKSTerminateApplicationForReasonAndReportWithDescription(bid, 5, NO, @"NoTweakOnce - launch without tweaks");
    }
    ((void (*)(id, SEL, id, NSString *, id))origActivate)(self, _cmd, item, bid, iconView);
}

@end

@interface FBProcessManager (NT)
- (id)nt_bootstrapProcessWithExecutionContext:(FBProcessExecutionContext *)ctx synchronously:(BOOL)sync error:(id *)err;
- (id)nt_createProcessWithExecutionContext:(FBProcessExecutionContext *)ctx;
@end

@implementation FBProcessManager (NT)

- (id)nt_bootstrapProcessWithExecutionContext:(FBProcessExecutionContext *)ctx synchronously:(BOOL)sync error:(id *)err {
    nt_injectSafeModeIfNeeded(ctx);
    return ((id (*)(id, SEL, id, BOOL, id *))origBootstrap)(self, _cmd, ctx, sync, err);
}

- (id)nt_createProcessWithExecutionContext:(FBProcessExecutionContext *)ctx {
    nt_injectSafeModeIfNeeded(ctx);
    return ((id (*)(id, SEL, id))origCreate)(self, _cmd, ctx);
}

@end

@interface NTHooks : NSObject
@end

@implementation NTHooks

+ (void)load {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        Class iconView = objc_getClass("SBIconView");
        if (iconView) {
            Method m1 = class_getInstanceMethod(iconView, @selector(applicationShortcutItems));
            Method mc = class_getClassMethod(iconView, @selector(activateShortcut:withBundleIdentifier:forIconView:));
            if (m1) {
                origShortcutItems = method_getImplementation(m1);
                method_exchangeImplementations(m1, class_getInstanceMethod(iconView, @selector(nt_applicationShortcutItems)));
            }
            if (mc) {
                origActivate = method_getImplementation(mc);
                method_exchangeImplementations(mc, class_getClassMethod(iconView, @selector(nt_activateShortcut:withBundleIdentifier:forIconView:)));
            }
        }

        Class procMgr = objc_getClass("FBProcessManager");
        if (procMgr) {
            Method m1 = class_getInstanceMethod(procMgr, @selector(_bootstrapProcessWithExecutionContext:synchronously:error:));
            if (m1) {
                origBootstrap = method_getImplementation(m1);
                method_exchangeImplementations(m1, class_getInstanceMethod(procMgr, @selector(nt_bootstrapProcessWithExecutionContext:synchronously:error:)));
            }
            Method m2 = class_getInstanceMethod(procMgr, @selector(_createProcessWithExecutionContext:));
            if (m2) {
                origCreate = method_getImplementation(m2);
                method_exchangeImplementations(m2, class_getInstanceMethod(procMgr, @selector(nt_createProcessWithExecutionContext:)));
            }
        }
    });
}

@end
