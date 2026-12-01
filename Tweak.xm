#import <UIKit/UIKit.h>
#import <objc/runtime.h>

// ============================================================
// DuoShanTab v0.5 —— Tab 隐藏（只留聊天） + 深层手势探针
//
// 【日志实证 v0.4】AWETabBar 下 5 个真实按钮（accessibilityLabel）：
//   x=0   AWETabbarGeneralButton      label=消息 (内部 TextView=聊天) → 保留
//   x=86  AWETabbarGeneralButton      label=朋友                        → 隐藏
//   x=172 AWETabBarGeneralPlusButton  label=拍摄 (中间相机按钮)         → 隐藏
//   x=258 AWETabbarGeneralButton      label=通讯录                      → 隐藏
//   x=344 AWETabbarGeneralButton      label=我                          → 隐藏
//   注意大小写：普通按钮 AWETabbar(小b) / 加号 AWETabBar(大B) 是两个类。
//
// 【v0.3 闪退教训】ctor 里绝不做 NSClassFromString/class_copyMethodList，
//   否则强制 realize 未就绪的类 → 启动崩。本版 ctor 只挂延迟任务，
//   Tab 隐藏的 swizzle 也在 2s 延迟回调里安装（App 已启动、类已 realize）。
//
// 【下拉切相机】v0.4 深度 7 没抓到（聊天页被截断）。本版深度 14，
//   且手势识别器不受深度限制 —— 全树扫描，找到后再精准拦截（本版不拦，只抓）。
// 日志落点：多闪自己的沙盒 Documents。
// ============================================================

static NSString *DSTLogPath(void) {
    static NSString *path = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
        NSString *doc = paths.firstObject;
        if (doc.length == 0) {
            NSArray *caches = NSSearchPathForDirectoriesInDomains(NSCachesDirectory, NSUserDomainMask, YES);
            doc = caches.firstObject;
        }
        path = [doc stringByAppendingPathComponent:@"duoshan_tab_probe.log"];
        [@"" writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    });
    return path;
}

static void DSTLog(NSString *fmt, ...) {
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
}

// ---------------- Tab 隐藏 ----------------
static IMP gOrigTabBarLayout = NULL;
static BOOL dyyyTabHiddenInstalled = NO;

static void DSTApplyTabHide(UIView *tabBar) {
    if (!tabBar) return;
    Class generalBtn = NSClassFromString(@"AWETabbarGeneralButton");   // 小 b
    Class plusBtn = NSClassFromString(@"AWETabBarGeneralPlusButton");  // 大 B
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
        if (keep) chatButton = v;
    }
    // 把保留的聊天按钮居中（原生 5 等分，隐藏 4 个后会留在最左）
    if (chatButton) {
        CGRect f = chatButton.frame;
        CGFloat targetX = (tabBar.bounds.size.width - f.size.width) / 2.0;
        if (fabs(f.origin.x - targetX) > 1.0) {
            f.origin.x = targetX;
            chatButton.frame = f;
        }
    }
}

// 前向声明（安装时补跑隐藏用）
static void DSTApplyTabHideAllInView(UIView *view);

// 替换后的 layoutSubviews：先跑原生布局，再隐藏 + 居中
static void DSTTabBarLayoutHook(id self, SEL _cmd) {
    if (gOrigTabBarLayout) {
        ((void (*)(id, SEL))gOrigTabBarLayout)(self, _cmd);
    }
    DSTApplyTabHide((UIView *)self);
}

static void DSTInstallTabHide(void) {
    if (dyyyTabHiddenInstalled) return;
    Class cls = NSClassFromString(@"AWETabBar");
    if (!cls) {
        DSTLog(@"[tabhide] AWETabBar 类不存在，本轮跳过");
        return;
    }
    Method m = class_getInstanceMethod(cls, @selector(layoutSubviews));
    if (!m) {
        DSTLog(@"[tabhide] AWETabBar 无 layoutSubviews，跳过");
        return;
    }
    gOrigTabBarLayout = method_getImplementation(m);
    method_setImplementation(m, (IMP)DSTTabBarLayoutHook);
    dyyyTabHiddenInstalled = YES;
    DSTLog(@"[tabhide] 已安装 AWETabBar.layoutSubviews hook，只留聊天");

    // 【修】安装时 tabBar 早已布局完，layoutSubviews 不会再触发 ⇒ 开头不隐藏。
    //   主动遍历 window 找到现存 AWETabBar，立即补跑一次隐藏。
    UIApplication *app = [UIApplication sharedApplication];
    for (UIView *w in app.windows) {
        [DSTApplyTabHideAllInView:w];
    }
}

// 递归找 AWETabBar 实例并应用隐藏（安装时补跑用）
static void DSTApplyTabHideAllInView(UIView *view) {
    if (!view) return;
    if ([view isKindOfClass:NSClassFromString(@"AWETabBar")]) {
        DSTApplyTabHide(view);
    }
    for (UIView *sub in view.subviews) {
        DSTApplyTabHideAllInView(sub);
    }
}

// ---------------- 探针 dump ----------------
static void DSTDumpClassMethods(Class cls) {
    if (!cls) return;
    unsigned int count = 0;
    Method *list = class_copyMethodList(cls, &count);
    DSTLog(@"--- 方法表 %@ (共 %u 个) ---", NSStringFromClass(cls), count);
    if (list) {
        NSMutableArray *names = [NSMutableArray array];
        for (unsigned int i = 0; i < count; i++) {
            [names addObject:NSStringFromSelector(method_getName(list[i]))];
        }
        [names sortUsingSelector:@selector(compare:)];
        for (int start = 0; start < (int)names.count; start += 12) {
            int end = MIN(start + 12, (int)names.count);
            DSTLog(@"  %@", [[names subarrayWithRange:NSMakeRange(start, end - start)] componentsJoinedByString:@", "]);
        }
        if (names.count == 0) DSTLog(@"  (空 —— 类可能仍未 realize)");
        free(list);
    }
}

// dump view：子视图受 maxDepth 限制，但【手势识别器不受深度限制】，全树扫描
static void DSTDumpView(UIView *view, int depth, int maxDepth) {
    if (!view) return;
    NSString *indent = [@"" stringByPaddingToLength:MIN(depth, 16) * 2 withString:@" " startingAtIndex:0];
    CGRect f = view.frame;
    if (depth <= maxDepth) {
        DSTLog(@"%@%@ d=%d frame=(%.0f,%.0f %.0fx%.0f) hidden=%d tag=%ld label=%@",
               indent, NSStringFromClass([view class]), depth, f.origin.x, f.origin.y,
               f.size.width, f.size.height, view.hidden, (long)view.tag,
               view.accessibilityLabel ?: @"(nil)");
    }
    // 手势：不管多深都打（下拉切相机的 pan 可能在深层自定义 view 上）
    for (UIGestureRecognizer *g in view.gestureRecognizers) {
        NSString *state = @"other";
        if ([g isKindOfClass:[UIPanGestureRecognizer class]]) state = @"pan";
        else if ([g isKindOfClass:[UIPinchGestureRecognizer class]]) state = @"pinch";
        else if ([g isKindOfClass:[UITapGestureRecognizer class]]) state = @"tap";
        else if ([g isKindOfClass:[UILongPressGestureRecognizer class]]) state = @"long";
        // target 是私有属性，用 KVC 读（读不到就 nil，不影响）
        id gTarget = nil;
        @try { gTarget = [g valueForKey:@"target"]; } @catch (NSException *e) { gTarget = nil; }
        DSTLog(@"%@  ★手势 d=%d %@ %@ enabled=%d target=%@", indent, depth, state,
               NSStringFromClass([g class]), g.enabled,
               gTarget ? NSStringFromClass([gTarget class]) : @"(nil)");
    }
    if (depth < maxDepth) {
        for (UIView *sub in view.subviews) {
            DSTDumpView(sub, depth + 1, maxDepth);
        }
    }
}

static BOOL dyyyDumpedClasses = NO;

static void DSTRunProbe(NSString *phase) {
    @autoreleasepool {
        DSTLog(@"===== DuoShanTab v0.5 [%@] pid=%d =====", phase, getpid());
        if ([phase isEqualToString:@"首次"]) {
            DSTLog(@"bundle=%@ version=%@", [[NSBundle mainBundle] bundleIdentifier],
                   [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"]);
            DSTLog(@"LOGPATH=%@", DSTLogPath());
        }

        // 安装 Tab 隐藏（App 已启动完成后）
        DSTInstallTabHide();

        if (!dyyyDumpedClasses) {
            dyyyDumpedClasses = YES;
            NSArray *classNames = @[
                @"AWETabBarController", @"AWETabBar", @"AWETabBarButton",
                @"AWETabbarGeneralButton", @"AWETabBarGeneralPlusButton",
                @"AWEDuoShanTabBarManager", @"AWEIMMessageTabRootViewController",
                @"AWERefreshHeader", @"AWEIMMessageTableView"
            ];
            for (NSString *name in classNames) {
                Class cls = NSClassFromString(name);
                DSTLog(@"类 %@ : %@", name, cls ? @"存在" : @"不存在");
                if (cls) DSTDumpClassMethods(cls);
            }
        }

        // 只 dump 主 window（AWEMaskWindow），跳过键盘/主题观察 window 减少噪音
        UIApplication *app = [UIApplication sharedApplication];
        DSTLog(@"--- windows 共 %lu, keyWindow=%@ ---",
               (unsigned long)[app.windows count], NSStringFromClass([[app keyWindow] class]));
        for (UIView *w in app.windows) {
            if ([w isKindOfClass:NSClassFromString(@"UITextEffectsWindow")]) continue;
            if ([w isKindOfClass:NSClassFromString(@"AWESettingThemeObserveWindow")]) continue;
            DSTLog(@"--- window: %@ ---", NSStringFromClass([w class]));
            DSTDumpView(w, 0, 14);
        }
    }
}

%ctor {
    @autoreleasepool {
        // ctor 零类操作 —— 只挂延迟任务
        NSArray *delays = @[ @2.0, @8.0, @20.0 ];
        NSArray *phases = @[ @"首次", @"二次", @"三次" ];
        for (NSUInteger i = 0; i < delays.count; i++) {
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)([delays[i] doubleValue] * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{
                DSTRunProbe(phases[i]);
            });
        }
    }
}
