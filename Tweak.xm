#import <UIKit/UIKit.h>
#import <objc/runtime.h>

// 设为 0 即编译成完全不写日志的干净版（DSTLog 变成空操作，零文件 IO）。
#define DST_LOG_ENABLED 0

// ============================================================
// DuoShanTab —— 多闪 (my.maya.iphone) 精简稳定版
//
// 只做三件事：
//   1. 首页只留「聊天」Tab，聊天文字透明并居中
//   2. 隐藏导航栏中间的闪电图标
//   3. 拦住下拉进「抖音时刻 / 相机」
//
// 【下拉拦截最终定案 —— v0.14 日志实证】
//   [panfire] 里下拉手势 targets 全是 AWEIMMessageTabMomentEntryComponent，
//   [momentkill] 4 次与 4 次下拉时间一一对应，老板实测已无法正常进相机。
//   故最终版只在 UIGestureRecognizer.setState: 的 Began 瞬间掐断该 pan，
//   删掉 v0.8~v0.13 所有 layout 级补禁、占位视图隐藏、定时 dump 探针
//   （日志证实这些层从未命中真凶，属于无效功）。
//
// 【闪退教训】ctor 里绝不做 NSClassFromString / class_copyMethodList 类扫描，
//   只用 UIApplicationDidFinishLaunchingNotification 安装（类已 realize）。
// 日志落点：多闪自己的沙盒 Documents/duoshan_tab_probe.log（启动清空，只记关键事件）。
// ============================================================

#pragma mark - 日志（写多闪容器，启动清空）

static NSString *DSTLogPath(void) {
    static NSString *path = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
        NSString *doc = paths.firstObject;
        if (doc.length == 0) {
            doc = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES).firstObject;
        }
        path = [doc stringByAppendingPathComponent:@"duoshan_tab_probe.log"];
        [@"" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    });
    return path;
}

static void DSTLog(NSString *fmt, ...) {
#if DST_LOG_ENABLED
    va_list args;
    va_start(args, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:args];
    va_end(args);
    NSString *stamped = [NSString stringWithFormat:@"%@ %@\n",
        [NSDateFormatter localizedStringFromDate:[NSDate date] dateStyle:NSDateFormatterNoStyle timeStyle:NSDateFormatterMediumStyle], line];
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:DSTLogPath()];
    if (fh) {
        [fh seekToEndOfFile];
        [fh writeData:[stamped dataUsingEncoding:NSUTF8StringEncoding]];
        [fh closeFile];
    }
#else
    (void)fmt;
#endif
}

#pragma mark - 下拉进相机拦截：Began 瞬间掐断 moment pan

// 读 gesture 内部 _targets，判断是否含指定 target 类（不拼字符串，开销低）。
static BOOL DSTGestureHasTargetClass(UIGestureRecognizer *g, NSString *className) {
    @try {
        for (id t in [g valueForKey:@"_targets"]) {
            id target = [t valueForKey:@"_target"];
            if (target && [NSStringFromClass([target class]) isEqualToString:className]) return YES;
        }
    } @catch (NSException *e) {
        return NO;
    }
    return NO;
}

static IMP gOrigGestureSetState = NULL;
static int gMomentKillCount = 0;

static void DSTGestureSetStateHook(id self, SEL _cmd, NSInteger state) {
    if (gOrigGestureSetState) {
        ((void (*)(id, SEL, NSInteger))gOrigGestureSetState)(self, _cmd, state);
    }
    if (state != UIGestureRecognizerStateBegan) return;
    UIGestureRecognizer *g = (UIGestureRecognizer *)self;
    if (![g isKindOfClass:[UIPanGestureRecognizer class]] || !g.enabled) return;
    // 真凶：下拉会话列表时进入抖音时刻/相机的手势。Began 时禁用 → 转 Cancelled。
    if (!DSTGestureHasTargetClass(g, @"AWEIMMessageTabMomentEntryComponent")) return;
    g.enabled = NO;
    gMomentKillCount++;
    if (gMomentKillCount <= 5 || gMomentKillCount % 20 == 0) {
        DSTLog(@"[momentkill] 第 %d 次掐断下拉相机 pan", gMomentKillCount);
    }
}

#pragma mark - Tab 隐藏 + 聊天文字透明

static IMP gOrigTabBarLayout = NULL;

static void DSTMakeChatTextClear(UIView *chatButton) {
    for (UIView *sub in chatButton.subviews) {
        if ([sub isKindOfClass:[UILabel class]]) {
            ((UILabel *)sub).textColor = [UIColor clearColor];
        }
        for (UIView *sub2 in sub.subviews) {
            if ([sub2 isKindOfClass:[UILabel class]]) {
                ((UILabel *)sub2).textColor = [UIColor clearColor];
            }
        }
    }
}

static void DSTApplyTabHide(UIView *tabBar) {
    if (!tabBar) return;
    // 类只查一次（layoutSubviews 高频调用，NSClassFromString 有哈希查表开销）
    static Class generalBtn = Nil, plusBtn = Nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        generalBtn = NSClassFromString(@"AWETabbarGeneralButton");   // 小 b
        plusBtn = NSClassFromString(@"AWETabBarGeneralPlusButton");  // 大 B
    });
    UIView *chatButton = nil;
    for (UIView *v in tabBar.subviews) {
        BOOL isTabButton = NO;
        if (generalBtn && [v isKindOfClass:generalBtn]) isTabButton = YES;
        if (plusBtn && [v isKindOfClass:plusBtn]) isTabButton = YES;
        if (!isTabButton) continue;
        NSString *label = v.accessibilityLabel ?: @"";
        BOOL keep = [label isEqualToString:@"消息"] || [label isEqualToString:@"聊天"];
        v.hidden = !keep;
        v.userInteractionEnabled = keep;
        if (keep) {
            chatButton = v;
            DSTMakeChatTextClear(v);
        }
    }
    if (chatButton) {
        CGRect f = chatButton.frame;
        CGFloat targetX = (tabBar.bounds.size.width - f.size.width) / 2.0;
        if (fabs(f.origin.x - targetX) > 1.0) {
            f.origin.x = targetX;
            chatButton.frame = f;
        }
    }
}

static void DSTTabBarLayoutHook(id self, SEL _cmd) {
    if (gOrigTabBarLayout) {
        ((void (*)(id, SEL))gOrigTabBarLayout)(self, _cmd);
    }
    DSTApplyTabHide((UIView *)self);
}

#pragma mark - 顶部闪电图标隐藏（布局级即时生效）

// 日志实证：AWENavigationBar > UIView(0,59 430x44) > UIView(50,0 330x44) 闪电容器。
static IMP gOrigNavLayout = NULL;

static void DSTHideNavIconsInView(UIView *view, int depth) {
    if (!view) return;
    CGRect f = view.frame;
    // 先做零开销的数值范围判断，命中后才做类字符串比较（少一次 NSString 分配/视图）
    BOOL frameMatch = f.origin.x >= 40 && f.origin.x <= 65 &&
        f.origin.y >= -2 && f.origin.y <= 3 &&
        f.size.width >= 280 && f.size.width <= 360 &&
        f.size.height >= 35 && f.size.height <= 55;
    if (frameMatch && [NSStringFromClass([view class]) isEqualToString:@"UIView"]) {
        view.hidden = YES;
        view.userInteractionEnabled = NO;
    }
    if (depth < 8) {
        for (UIView *sub in view.subviews) DSTHideNavIconsInView(sub, depth + 1);
    }
}

static void DSTNavLayoutHook(id self, SEL _cmd) {
    if (gOrigNavLayout) {
        ((void (*)(id, SEL))gOrigNavLayout)(self, _cmd);
    }
    DSTHideNavIconsInView((UIView *)self, 0);
}

#pragma mark - 安装

static BOOL gInstalled = NO;
static BOOL gPanKillInstalled = NO;

static void DSTInstallAll(void) {
    if (gInstalled) return;
    gInstalled = YES;

    // 下拉相机掐断：hook UIGestureRecognizer.setState:
    Method sm = class_getInstanceMethod([UIGestureRecognizer class], NSSelectorFromString(@"setState:"));
    if (sm) {
        gOrigGestureSetState = method_getImplementation(sm);
        method_setImplementation(sm, (IMP)DSTGestureSetStateHook);
        gPanKillInstalled = YES;
    }

    // Tab 隐藏
    Class tabCls = NSClassFromString(@"AWETabBar");
    if (tabCls) {
        Method m = class_getInstanceMethod(tabCls, @selector(layoutSubviews));
        if (m) {
            gOrigTabBarLayout = method_getImplementation(m);
            method_setImplementation(m, (IMP)DSTTabBarLayoutHook);
        }
    }

    // 闪电隐藏
    Class navCls = NSClassFromString(@"AWENavigationBar");
    if (navCls) {
        Method m = class_getInstanceMethod(navCls, @selector(layoutSubviews));
        if (m) {
            gOrigNavLayout = method_getImplementation(m);
            method_setImplementation(m, (IMP)DSTNavLayoutHook);
        }
    }

    DSTLog(@"===== DuoShanTab 已安装 pid=%d version=%@ pankill=%d =====",
           getpid(), [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"], gPanKillInstalled);
}

%ctor {
    @autoreleasepool {
        // ctor 零类操作，只注册通知；2 秒兜底安装（幂等，防通知丢失）。
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification
            object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
                DSTInstallAll();
            }];
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            DSTInstallAll();
        });
    }
}
