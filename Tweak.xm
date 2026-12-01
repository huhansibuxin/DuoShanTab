#import <UIKit/UIKit.h>
#import <objc/runtime.h>

// ============================================================
// DuoShanTab v0.7 —— 只留聊天 Tab + 聊天文字透明 + 顶部闪电图标隐藏 + 探针
//
// 【日志实证 v0.6】AWETabBar(0,849 430x83) 下 5 个真实按钮：
//   x=0   AWETabbarGeneralButton(小b)  label=消息 (内层 TextView=聊天) → 保留
//   x=86  AWETabbarGeneralButton       label=朋友                        → 隐藏
//   x=172 AWETabBarGeneralPlusButton(大B) label=拍摄(相机)               → 隐藏
//   x=258 AWETabbarGeneralButton       label=通讯录                      → 隐藏
//   x=344 AWETabbarGeneralButton       label=我                          → 隐藏
//   顶部 AWENavigationBar 下：AWEButton label=更多面板(左)/搜索(右) → 保留（老板说有用）；
//   中间 UIView(50,0 330x44) 闪电图标（点开发时刻）→ 隐藏
//
// 【下拉方法 v0.6 抓到】AWERefreshHeader(14方法) 关键：
//   scrollViewPanStateDidChange: / setState: / setPullingPercent: / scrollViewContentOffsetDidChange:
//   "松手进入抖音时刻" = setState: 进入 Refreshing。宿主 pan 在正常列表上共用，本版只报告不拦。
//
// 【v0.3 闪退教训】ctor 里绝不做 NSClassFromString/class_copyMethodList 全类扫描。
//   本版用 UIApplicationDidFinishLaunchingNotification 安装（App 启动完成、类已 realize），
//   比 2s 延迟早得多——消除"先显示完整按钮零点几秒后才隐藏"。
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

// ---------------- Tab 隐藏 + 聊天文字透明 ----------------
static IMP gOrigTabBarLayout = NULL;
static BOOL dyyyTabHiddenInstalled = NO;

// 把聊天按钮里的"聊天"文字变透明（AWETabbarTextView > UILabel）
static void DSTMakeChatTextClear(UIView *chatButton) {
    if (!chatButton) return;
    for (UIView *sub in chatButton.subviews) {
        // 直接子视图里的 UILabel
        if ([sub isKindOfClass:[UILabel class]]) {
            ((UILabel *)sub).textColor = [UIColor clearColor];
        }
        // AWETabbarTextView 里的 UILabel
        for (UIView *sub2 in sub.subviews) {
            if ([sub2 isKindOfClass:[UILabel class]]) {
                ((UILabel *)sub2).textColor = [UIColor clearColor];
            }
        }
    }
}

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
        if (keep) {
            chatButton = v;
            // 【v0.7】聊天两字透明
            DSTMakeChatTextClear(v);
        }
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

// ---------------- 顶部闪电图标隐藏 ----------------
// 老板澄清：左"更多面板"(添加) 和 右"搜索" 保留，只隐藏中间闪电图标（点开发时刻）。
// 日志实证：AWENavigationBar > UIView frame=(0,59 430x44) > UIView frame=(50,0 330x44) 闪电容器。
// 收紧条件避免误伤聊天详情页的标题 view：x≈50、宽≈330、高≈44、y≈0、纯 UIView。
static void DSTHideNavIconsInView(UIView *view, int depth) {
    if (!view) return;
    NSString *cls = NSStringFromClass([view class]);
    CGRect f = view.frame;
    BOOL isLightning = [cls isEqualToString:@"UIView"] &&
        f.origin.x >= 40 && f.origin.x <= 65 &&
        f.origin.y >= -2 && f.origin.y <= 3 &&
        f.size.width >= 280 && f.size.width <= 360 &&
        f.size.height >= 35 && f.size.height <= 55;
    if (isLightning) {
        view.hidden = YES;
        view.userInteractionEnabled = NO;
    }
    if (depth < 8) {
        for (UIView *sub in view.subviews) DSTHideNavIconsInView(sub, depth + 1);
    }
}

static void DSTApplyNavHideInView(UIView *view) {
    if (!view) return;
    Class navCls = NSClassFromString(@"AWENavigationBar");
    if (navCls && [view isKindOfClass:navCls]) {
        DSTHideNavIconsInView(view, 0);
        return;
    }
    for (UIView *sub in view.subviews) DSTApplyNavHideInView(sub);
}

// 前向声明
static void DSTApplyTabHideAllInView(UIView *view);
static void DSTInstallRefreshBlock(void);

// 替换后的 layoutSubviews：先跑原生布局，再隐藏 + 居中 + 文字透明 + 顶部图标
static void DSTTabBarLayoutHook(id self, SEL _cmd) {
    if (gOrigTabBarLayout) {
        ((void (*)(id, SEL))gOrigTabBarLayout)(self, _cmd);
    }
    DSTApplyTabHide((UIView *)self);
}

static void DSTApplyAllHidesToWindows(void) {
    UIApplication *app = [UIApplication sharedApplication];
    for (UIView *w in app.windows) {
        DSTApplyTabHideAllInView(w);
    }
}

static void DSTInstallTabHide(void) {
    if (!dyyyTabHiddenInstalled) {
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
        DSTLog(@"[tabhide] 已安装 AWETabBar.layoutSubviews hook（启动完成通知，早于首次布局）");
    }
    // 下拉拦截一起装
    DSTInstallRefreshBlock();
    // 每次都补跑：tabBar 可能已布局完、导航栏/闪电可能晚出现
    DSTApplyAllHidesToWindows();
}

// 递归找 AWETabBar / AWENavigationBar 实例并应用
static void DSTApplyTabHideAllInView(UIView *view) {
    if (!view) return;
    Class tabCls = NSClassFromString(@"AWETabBar");
    if (tabCls && [view isKindOfClass:tabCls]) {
        DSTApplyTabHide(view);
    }
    DSTApplyNavHideInView(view);
    for (UIView *sub in view.subviews) {
        DSTApplyTabHideAllInView(sub);
    }
}

// ---------------- 下拉切相机拦截 ----------------
// 日志实证 AWERefreshHeader(14方法) 关键：
//   setState: / setPullingPercent: / scrollViewPanStateDidChange: / scrollViewContentOffsetDidChange:
// "松手进入抖音时刻" = 松手时 scrollViewPanStateDidChange: → setState:Refreshing。
// 老板指示直接拦住：三重拦截彻底掐断，下拉不触发相机。
static IMP gOrigSetPullingPercent = NULL;
static IMP gOrigSetState = NULL;
static IMP gOrigPanStateDidChange = NULL;
static BOOL refreshBlockInstalled = NO;

// 强制 pullingPercent=0：下拉头永远不拉伸、不显示"松手进入抖音时刻"文案
static void DSTSetPullingPercentHook(id self, SEL _cmd, double percent) {
    if (gOrigSetPullingPercent) {
        ((void (*)(id, SEL, double))gOrigSetPullingPercent)(self, _cmd, 0.0);
    }
}

// 屏蔽 setState: —— 状态机永远不进 Refreshing（保险，双层）
static void DSTSetStateHook(id self, SEL _cmd, NSInteger state) {
    // 只允许 Idle(1)/Pulling(2) 透传，Refreshing(3)/WillRefresh(4)/NoMoreData(5) 一律拦
    NSInteger safe = (state <= 2) ? state : 1;
    if (gOrigSetState) {
        ((void (*)(id, SEL, NSInteger))gOrigSetState)(self, _cmd, safe);
    }
}

// 屏蔽松手回调 —— pan 状态变化时不做刷新判断
static void DSTPanStateDidChangeHook(id self, SEL _cmd, id sender) {
    // 直接吞掉，不调 orig
}

static void DSTInstallRefreshBlock(void) {
    if (refreshBlockInstalled) return;
    Class cls = NSClassFromString(@"AWERefreshHeader");
    if (!cls) {
        DSTLog(@"[refreshblk] AWERefreshHeader 不存在，跳过");
        return;
    }
    SEL selPercent = NSSelectorFromString(@"setPullingPercent:");
    SEL selState = NSSelectorFromString(@"setState:");
    SEL selPan = NSSelectorFromString(@"scrollViewPanStateDidChange:");
    Method mp = class_getInstanceMethod(cls, selPercent);
    Method ms = class_getInstanceMethod(cls, selState);
    Method mn = class_getInstanceMethod(cls, selPan);
    int hooked = 0;
    if (mp) {
        gOrigSetPullingPercent = method_getImplementation(mp);
        method_setImplementation(mp, (IMP)DSTSetPullingPercentHook);
        hooked++;
    }
    if (ms) {
        gOrigSetState = method_getImplementation(ms);
        method_setImplementation(ms, (IMP)DSTSetStateHook);
        hooked++;
    }
    if (mn) {
        gOrigPanStateDidChange = method_getImplementation(mn);
        method_setImplementation(mn, (IMP)DSTPanStateDidChangeHook);
        hooked++;
    }
    if (hooked > 0) {
        refreshBlockInstalled = YES;
        DSTLog(@"[refreshblk] 已装下拉拦截 %d/3 个方法（pullingPercent=0 + 屏蔽刷新态 + 屏蔽松手回调）", hooked);
    } else {
        DSTLog(@"[refreshblk] AWERefreshHeader 三个方法都没找到，跳过");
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

// dump view：子视图受 maxDepth 限制，但手势识别器不受深度限制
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
    for (UIGestureRecognizer *g in view.gestureRecognizers) {
        NSString *state = @"other";
        if ([g isKindOfClass:[UIPanGestureRecognizer class]]) state = @"pan";
        else if ([g isKindOfClass:[UIPinchGestureRecognizer class]]) state = @"pinch";
        else if ([g isKindOfClass:[UITapGestureRecognizer class]]) state = @"tap";
        else if ([g isKindOfClass:[UILongPressGestureRecognizer class]]) state = @"long";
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
        DSTLog(@"===== DuoShanTab v0.7 [%@] pid=%d =====", phase, getpid());
        if ([phase isEqualToString:@"首次"]) {
            DSTLog(@"bundle=%@ version=%@", [[NSBundle mainBundle] bundleIdentifier],
                   [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"]);
            DSTLog(@"LOGPATH=%@", DSTLogPath());
        }

        // 补装 Tab 隐藏（通知安装失败时的兜底）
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
        // 【v0.7】用启动完成通知尽早安装（早于 tabBar 首次布局，消除"先完整后隐藏"）。
        // ctor 里只注册系统通知观察者（纯 Foundation，零 App 类操作，不会闪退）。
        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidFinishLaunchingNotification
            object:nil queue:[NSOperationQueue mainQueue] usingBlock:^(NSNotification *note) {
                DSTInstallTabHide();
            }];
        // 兜底：2s/8s/20s 探针 dump（顺带补装，防通知安装失败）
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
