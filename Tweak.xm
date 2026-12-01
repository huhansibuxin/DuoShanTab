#import <UIKit/UIKit.h>
#import <objc/runtime.h>

// ============================================================
// DuoShanTab v0.14 —— 只留聊天 Tab + 聊天文字透明 + 闪电即时隐藏 + 下拉切相机精准拦截
//
// 【v0.13 panfire 日志 —— 真凶钉死】
//   40 条 [panfire] 里所有下拉手势 targets 都是 [AWEIMMessageTabMomentEntryComponent:?|UIView:?],
//   cls=UIPanGestureRecognizer, host=UIView —— 它就是下拉进"抖音时刻/相机"的手势。
//   老板实测: v0.13 藏了占位视图 → 下拉时整页下滑不预览相机, 但松手后整页变相机,
//   且进不进聊天都能进 ⇒ 根因是这个 pan 本身, 不是占位视图/全局 pan。
//   v0.9~v0.13 在 layout 级禁它, 页面重建绕过 ⇒ 必须事件驱动在 Began 瞬间掐断。
//
// 【v0.14 改法】
//   ① setState: Began 时, targets 含 AWEIMMessageTabMomentEntryComponent 的 pan 立即 enabled=NO
//      → 手势转 Cancelled, 不触发 present 相机。不受日志限流影响, 每次都处理。
//   ② 保留 v0.11~v0.13 全部拦截 + 占位高频补藏 + pan 探针。
//
// 【v0.3 闪退教训】ctor 里绝不做 NSClassFromString/class_copyMethodList 全类扫描。
//   本版用 UIApplicationDidFinishLaunchingNotification 安装（App 启动完成、类已 realize）。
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

// 【v0.12】前向声明：全局下拉 pan 会随页面重建复活，必须挂进各高频 hook 补禁
static void DSTDisableWindowGlobalPullPan(void);
// 【v0.13】前向声明：抖音时刻占位视图高频补藏（进出聊天页后重建会复活）
static void DSTForceHideAllPlaceholders(void);
// 【v0.13】前向声明：pan 触发探针（抓下拉瞬间真正响应的手势）
static void DSTInstallPanProbe(void);

// ---------------- Tab 隐藏 + 聊天文字透明 ----------------
static IMP gOrigTabBarLayout = NULL;
static BOOL dyyyTabHiddenInstalled = NO;

static void DSTMakeChatTextClear(UIView *chatButton) {
    if (!chatButton) return;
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
    DSTDisableWindowGlobalPullPan();  // v0.12: 页面重建后全局 pan 复活时立即补禁
    DSTForceHideAllPlaceholders();    // v0.13: 抖音时刻占位重建复活时立即补藏
}

// ---------------- 顶部闪电图标隐藏（布局级，和聊天同类） ----------------
// 日志实证：AWENavigationBar > UIView(0,59 430x44) > UIView(50,0 330x44) 闪电容器。
// v0.8 只在通知/探针补跑时隐藏 → 导航栏晚出现就慢一步。
// v0.9: hook AWENavigationBar.layoutSubviews, 每次布局立即隐藏。
static IMP gOrigNavLayout = NULL;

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

static void DSTNavLayoutHook(id self, SEL _cmd) {
    if (gOrigNavLayout) {
        ((void (*)(id, SEL))gOrigNavLayout)(self, _cmd);
    }
    DSTHideNavIconsInView((UIView *)self, 0);
    DSTDisableWindowGlobalPullPan();  // v0.12: 进出聊天页导航栏重建时补禁全局 pan
    DSTForceHideAllPlaceholders();    // v0.13: 退出聊天回首页时占位视图可能复活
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

// 【v0.13】抖音时刻占位视图：下拉时从 y=-264 滑下来露出相机。
// 日志实证它只在启动+3次探针被藏过；进出聊天页后页面重建无人补藏 → 相机复活。
static int gPlaceholderHideCount = 0;
static void DSTForceHidePlaceholderInView(UIView *view, int depth) {
    if (!view) return;
    if ([NSStringFromClass([view class]) isEqualToString:@"AFDCloseFriendsPlaceHolderView"]) {
        if (!view.hidden) {
            view.hidden = YES;
            view.userInteractionEnabled = NO;
            gPlaceholderHideCount++;
            DSTLog(@"[placeholder] 第 %d 次补藏抖音时刻占位视图", gPlaceholderHideCount);
        }
    }
    if (depth < 12) {
        for (UIView *sub in view.subviews) DSTForceHidePlaceholderInView(sub, depth + 1);
    }
}

static void DSTForceHideAllPlaceholders(void) {
    UIApplication *app = [UIApplication sharedApplication];
    for (UIView *w in app.windows) {
        DSTForceHidePlaceholderInView(w, 0);
    }
}

// ---------------- 下拉切相机拦截（v0.9 精准版） ----------------
// 三次日志实证: AWEIMTabSkeletonCollectionView(会话列表) 的 superview.superview
//   = d=10 全屏 UIView, 上面挂 UIPanGestureRecognizer(enabled=1) —— 下拉切相机宿主。
//   AWERefreshHeader 在首页视图树里 0 次(那是朋友 Feed 页), v0.8 拦错组件。
static IMP gOrigIMCvLayout = NULL;
static int gPullPanDisabledCount = 0;

static void DSTDisablePullPanOnContainer(UIView *collectionView) {
    UIView *container = collectionView.superview.superview;  // d=10
    if (!container) return;
    for (UIGestureRecognizer *g in container.gestureRecognizers) {
        // 只禁自定义 pan（精确类 UIPanGestureRecognizer），不碰系统转场 pan / scroll pan 子类
        if ([g class] == [UIPanGestureRecognizer class] && g.enabled) {
            g.enabled = NO;
            gPullPanDisabledCount++;
            DSTLog(@"[pulldisable] 禁用容器下拉 pan (宿主=%@, 累计 %d)",
                   NSStringFromClass([container class]), gPullPanDisabledCount);
        }
    }
}

static void DSTIMCvLayoutHook(id self, SEL _cmd) {
    if (gOrigIMCvLayout) {
        ((void (*)(id, SEL))gOrigIMCvLayout)(self, _cmd);
    }
    DSTDisablePullPanOnContainer((UIView *)self);
    DSTDisableWindowGlobalPullPan();  // v0.12: 首页列表重建时补禁全局 pan
    DSTForceHideAllPlaceholders();    // v0.13: 首页列表重建时补藏占位
}

// 前向声明（target/action dump 在探针段定义）
static NSString *DSTDescribeGestureTargets(UIGestureRecognizer *g);

// 【v0.10 关键】老板澄清：下拉出相机是在【聊天会话页】里，不是首页。
// v0.4 日志实证聊天页层级：AWEIMMessageTableView 的父 UIView(带 tap+pan) 才是宿主。
// 定时探针(2/8/20s)全在首页, 抓不到聊天页那一刻 —— 所以 v0.8 拦 AWERefreshHeader 打空。
static IMP gOrigIMTableViewDidMove = NULL;

static void DSTDisableChatPagePullPan(UIView *tableView) {
    // 【v0.11 修正】旧版向上遍历两层，把 _UINavigationInteractiveTransition 的
    // 导航转场 pan 一起禁掉 → 聊天页左滑返回失效（日志 14:30:15 实证）。
    // 现在只处理 tableView 的直接父 view，且按 target 精确排除导航返回手势。
    UIView *host = tableView.superview;
    if (!host) return;
    for (UIGestureRecognizer *g in host.gestureRecognizers) {
        if ([g class] != [UIPanGestureRecognizer class] || !g.enabled) continue;
        NSString *tgts = DSTDescribeGestureTargets(g);
        if ([tgts rangeOfString:@"InteractiveTransition"].location != NSNotFound ||
            [tgts rangeOfString:@"Transition"].location != NSNotFound) {
            DSTLog(@"[chatpulldisable] 跳过导航返回 pan: targets=[%@]", tgts);
            continue;  // 左滑返回必须保留
        }
        DSTLog(@"[chatpulldisable] 聊天页禁用业务 pan: host=%@ targets=[%@]",
               NSStringFromClass([host class]), tgts);
        g.enabled = NO;
    }
}

static void DSTIMTableViewDidMoveHook(id self, SEL _cmd) {
    if (gOrigIMTableViewDidMove) {
        ((void (*)(id, SEL))gOrigIMTableViewDidMove)(self, _cmd);
    }
    DSTDisableChatPagePullPan((UIView *)self);
    DSTDisableWindowGlobalPullPan();  // v0.12: 进出聊天页时补禁全局 pan（日志证明此时会复活）
    DSTForceHideAllPlaceholders();    // v0.13: 退出聊天回首页时补藏占位
}

// ---------------- AWERefreshHeader 三重拦截（保留 v0.8，覆盖聊天详情页下拉） ----------------
// 首页消息 tab 用 d=10 容器 pan（上面已拦）；聊天详情页下拉用 AWERefreshHeader。
// 两套一起拦，避免遗漏任何入口。
static IMP gOrigSetPullingPercent = NULL;
static IMP gOrigSetState = NULL;
static IMP gOrigPanStateDidChange = NULL;
static BOOL refreshBlockInstalled = NO;

static void DSTSetPullingPercentHook(id self, SEL _cmd, double percent) {
    if (gOrigSetPullingPercent) {
        ((void (*)(id, SEL, double))gOrigSetPullingPercent)(self, _cmd, 0.0);
    }
}

static void DSTSetStateHook(id self, SEL _cmd, NSInteger state) {
    NSInteger safe = (state <= 2) ? state : 1;
    if (gOrigSetState) {
        ((void (*)(id, SEL, NSInteger))gOrigSetState)(self, _cmd, safe);
    }
}

static void DSTPanStateDidChangeHook(id self, SEL _cmd, id sender) {
    // 吞掉松手刷新判断
}

static void DSTInstallRefreshBlock(void) {
    if (refreshBlockInstalled) return;
    Class cls = NSClassFromString(@"AWERefreshHeader");
    if (!cls) {
        DSTLog(@"[refreshblk] AWERefreshHeader 不存在，跳过（首页走容器 pan 拦截）");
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
        DSTLog(@"[refreshblk] 已装 AWERefreshHeader 拦截 %d/3（聊天详情页下拉）", hooked);
    }
}

// 前向声明
static void DSTApplyTabHideAllInView(UIView *view);

// 【v0.11 关键】真正的「下拉进抖音时刻/相机」入口：AWEMaskWindow 上的全局 UIPanGestureRecognizer。
// 【v0.12 关键】日志实证它只禁一次不够：14:40:51/56、14:41:39/41/42 进出聊天页 5 次，
//   chatpulldisable 每次命中但 winpulldisable 再也没命中 —— 页面重建把全局 pan 复活成 enabled=1。
//   故本函数挂进各高频 hook(TabBar/Nav/首页列表/聊天页 didMoveToWindow) 反复补禁。
static int gWinPullPanDisabledCount = 0;
static void DSTDisableWindowGlobalPullPan(void) {
    UIApplication *app = [UIApplication sharedApplication];
    for (UIView *w in app.windows) {
        if (![NSStringFromClass([w class]) isEqualToString:@"AWEMaskWindow"]) continue;
        for (UIGestureRecognizer *g in w.gestureRecognizers) {
            if ([g class] != [UIPanGestureRecognizer class] || !g.enabled) continue;
            gWinPullPanDisabledCount++;
            DSTLog(@"[winpulldisable] 第 %d 次禁用全局下拉 pan (window=%@, targets=[%@])",
                   gWinPullPanDisabledCount, NSStringFromClass([w class]), DSTDescribeGestureTargets(g));
            g.enabled = NO;
        }
    }
}

static void DSTApplyAllHidesToWindows(void) {
    DSTDisableWindowGlobalPullPan();
    UIApplication *app = [UIApplication sharedApplication];
    for (UIView *w in app.windows) {
        DSTApplyTabHideAllInView(w);
    }
}

static void DSTInstallTabHide(void) {
    if (!dyyyTabHiddenInstalled) {
        // Tab 隐藏
        Class cls = NSClassFromString(@"AWETabBar");
        if (!cls) {
            DSTLog(@"[tabhide] AWETabBar 类不存在，本轮跳过");
            return;
        }
        Method m = class_getInstanceMethod(cls, @selector(layoutSubviews));
        if (m) {
            gOrigTabBarLayout = method_getImplementation(m);
            method_setImplementation(m, (IMP)DSTTabBarLayoutHook);
            DSTLog(@"[tabhide] 已安装 AWETabBar.layoutSubviews hook");
        }
        // 闪电布局级隐藏（和聊天同类）
        Class navCls = NSClassFromString(@"AWENavigationBar");
        if (navCls) {
            Method nm = class_getInstanceMethod(navCls, @selector(layoutSubviews));
            if (nm) {
                gOrigNavLayout = method_getImplementation(nm);
                method_setImplementation(nm, (IMP)DSTNavLayoutHook);
                DSTLog(@"[navhide] 已安装 AWENavigationBar.layoutSubviews hook（闪电即时隐藏）");
            }
        }
        // 下拉切相机拦截 #1（首页会话列表，次要）
        Class imCvCls = NSClassFromString(@"AWEIMTabSkeletonCollectionView");
        if (imCvCls) {
            Method im = class_getInstanceMethod(imCvCls, @selector(layoutSubviews));
            if (im) {
                gOrigIMCvLayout = method_getImplementation(im);
                method_setImplementation(im, (IMP)DSTIMCvLayoutHook);
                DSTLog(@"[pulldisable] 已装首页会话列表 layoutSubviews hook");
            }
        }
        // 下拉切相机拦截 #2（聊天会话页 —— 老板实测的真正触发页）
        Class tvCls = NSClassFromString(@"AWEIMMessageTableView");
        if (tvCls) {
            Method tm = class_getInstanceMethod(tvCls, @selector(didMoveToWindow));
            if (tm) {
                gOrigIMTableViewDidMove = method_getImplementation(tm);
                method_setImplementation(tm, (IMP)DSTIMTableViewDidMoveHook);
                DSTLog(@"[chatpulldisable] 已装 AWEIMMessageTableView.didMoveToWindow hook（聊天页下拉拦截）");
            } else {
                DSTLog(@"[chatpulldisable] AWEIMMessageTableView 无 didMoveToWindow，跳过");
            }
        }
        dyyyTabHiddenInstalled = YES;
    }
    // 聊天详情页下拉头拦截（首页走容器 pan 拦截，两套并行）
    DSTInstallRefreshBlock();
    DSTInstallPanProbe();  // v0.13: 抓下拉瞬间响应的手势
    DSTApplyAllHidesToWindows();
}

// 递归找 AWETabBar / AWENavigationBar / 会话列表实例并应用（兜底补跑）
static void DSTApplyTabHideAllInView(UIView *view) {
    if (!view) return;
    Class tabCls = NSClassFromString(@"AWETabBar");
    if (tabCls && [view isKindOfClass:tabCls]) {
        DSTApplyTabHide(view);
    }
    Class imCvCls = NSClassFromString(@"AWEIMTabSkeletonCollectionView");
    if (imCvCls && [view isKindOfClass:imCvCls]) {
        DSTDisablePullPanOnContainer(view);  // 兜底：pan 晚挂也能禁
    }
    // 【v0.11 视觉兜底】下拉时从 y=-264 滑下来的「抖音时刻」占位视图，强制藏住
    if ([NSStringFromClass([view class]) isEqualToString:@"AFDCloseFriendsPlaceHolderView"] && !view.hidden) {
        view.hidden = YES;
        view.userInteractionEnabled = NO;
        DSTLog(@"[placeholder] 强制隐藏抖音时刻占位视图");
    }
    DSTApplyNavHideInView(view);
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

// 读 gesture 内部 _targets（target class + action selector），兜底定位触发源
static NSString *DSTDescribeGestureTargets(UIGestureRecognizer *g) {
    NSMutableArray *out = [NSMutableArray array];
    @try {
        NSArray *targets = [g valueForKey:@"_targets"];
        for (id t in targets) {
            id target = nil;
            NSString *action = nil;
            @try { target = [t valueForKey:@"_target"]; } @catch (NSException *e) {}
            @try {
                id a = [t valueForKey:@"_action"];
                if (a) action = [a isKindOfClass:[NSString class]] ? a : [a description];
            } @catch (NSException *e) {}
            [out addObject:[NSString stringWithFormat:@"%@:%@",
                target ? NSStringFromClass([target class]) : @"?", action ?: @"?"]];
        }
    } @catch (NSException *e) {
        return @"(读不到)";
    }
    return out.count ? [out componentsJoinedByString:@"|"] : @"(空)";
}

// ---------------- v0.13 pan 触发探针（抓下拉瞬间真正响应的手势） ----------------
// hook UIGestureRecognizer.setState:, 只在 state==Began(1) 记录 pan:
//   - 排除 UIScrollView 自身滚动 pan（噪音极大）
//   - 排除系统转场 pan（_UI 前缀 / AWETransition，避免刷屏）
//   - 总量限流 40 条, 只打印一次, 不影响手势行为
static IMP gOrigGestureSetState = NULL;
static int gPanFireLogCount = 0;
static int gMomentKillCount = 0;
static BOOL gPanProbeInstalled = NO;

static void DSTGestureSetStateHook(id self, SEL _cmd, NSInteger state) {
    if (gOrigGestureSetState) {
        ((void (*)(id, SEL, NSInteger))gOrigGestureSetState)(self, _cmd, state);
    }
    if (state != 1) return;  // 1 = UIGestureRecognizerStateBegan
    UIGestureRecognizer *g = (UIGestureRecognizer *)self;
    if (![g isKindOfClass:[UIPanGestureRecognizer class]]) return;
    NSString *cls = NSStringFromClass([g class]);
    NSString *tgts = DSTDescribeGestureTargets(g);

    // 【v0.14 核心】panfire 日志实证: 下拉进相机真凶 =
    //   targets 含 AWEIMMessageTabMomentEntryComponent 的 UIPanGestureRecognizer(host=UIView)。
    //   v0.9~v0.13 在 layout 级禁它, 但页面重建绕过了。这里在 Began 瞬间直接掐断,
    //   让手势转 Cancelled → 不触发 present 相机。不受日志限流影响, 每次 Began 都处理。
    if ([tgts rangeOfString:@"AWEIMMessageTabMomentEntryComponent"].location != NSNotFound) {
        if (g.enabled) {
            g.enabled = NO;
            gMomentKillCount++;
            if (gMomentKillCount <= 5 || gMomentKillCount % 20 == 0) {
                DSTLog(@"[momentkill] 第 %d 次 Began 瞬间掐断下拉相机 pan (host=%@)",
                       gMomentKillCount, g.view ? NSStringFromClass([g.view class]) : @"nil");
            }
        }
    }

    if (gPanFireLogCount >= 40) return;
    // 滚动/转场 pan 噪音, 跳过
    if ([cls hasPrefix:@"_UI"] || [cls rangeOfString:@"Transition"].location != NSNotFound) return;
    UIView *host = g.view;
    if (host && [host isKindOfClass:[UIScrollView class]]) return;
    gPanFireLogCount++;
    DSTLog(@"[panfire] #%d cls=%@ host=%@ targets=[%@]",
           gPanFireLogCount, cls, host ? NSStringFromClass([host class]) : @"nil", tgts);
}

static void DSTInstallPanProbe(void) {
    if (gPanProbeInstalled) return;
    Class gCls = [UIGestureRecognizer class];
    Method sm = class_getInstanceMethod(gCls, NSSelectorFromString(@"setState:"));
    if (sm) {
        gOrigGestureSetState = method_getImplementation(sm);
        method_setImplementation(sm, (IMP)DSTGestureSetStateHook);
        gPanProbeInstalled = YES;
        DSTLog(@"[panprobe] 已装 UIGestureRecognizer.setState: 探针（限流 40 条）");
    } else {
        DSTLog(@"[panprobe] setState: 方法不存在, 跳过");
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
        // 只对自定义 pan 打 target/action（系统 pan 噪音大）
        NSString *tgts = @"";
        if ([g class] == [UIPanGestureRecognizer class]) {
            tgts = [NSString stringWithFormat:@" targets=[%@]", DSTDescribeGestureTargets(g)];
        }
        DSTLog(@"%@  ★手势 d=%d %@ %@ enabled=%d%@", indent, depth, state,
               NSStringFromClass([g class]), g.enabled, tgts);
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
        DSTLog(@"===== DuoShanTab v0.14 [%@] pid=%d =====", phase, getpid());
        if ([phase isEqualToString:@"首次"]) {
            DSTLog(@"bundle=%@ version=%@", [[NSBundle mainBundle] bundleIdentifier],
                   [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"]);
            DSTLog(@"LOGPATH=%@", DSTLogPath());
        }

        DSTInstallTabHide();

        if (!dyyyDumpedClasses) {
            dyyyDumpedClasses = YES;
            NSArray *classNames = @[
                @"AWETabBarController", @"AWETabBar", @"AWETabBarButton",
                @"AWETabbarGeneralButton", @"AWETabBarGeneralPlusButton",
                @"AWEDuoShanTabBarManager", @"AWEIMMessageTabRootViewController",
                @"AWERefreshHeader", @"AWEIMTabSkeletonCollectionView"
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
