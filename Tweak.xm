#import <UIKit/UIKit.h>
#import <objc/runtime.h>

// ============================================================
// DuoShanTab 探针版 v0.4 —— 只 dump 信息，不改任何 UI
//
// 【v0.3 闪退根因】ctor 阶段（dylib constructor，早于 UIApplicationMain）
//   对 12 个多闪核心类做 NSClassFromString + class_copyMethodList。
//   这些类那时还未 realize（日志里方法表全空就是证据），提前 realize
//   会触发 +initialize 早于环境就绪 → AppDelegate 初始化失败 →
//   -[UIApplication _runWithMainScene:...] 抛 NSInternalInconsistencyException
//   → SIGABRT。IPS 里没有任何探针帧、hook 也没安装（没写 %init）。
//
// 【v0.4 修法】ctor 里只挂一个延迟任务，零类操作、零 Foundation 重 API。
//   等 App 启动完成后再扫描类表 + dump 视图层级，此时类已 realize。
// 日志落点（老板铁律）：多闪自己的沙盒 Documents，不用 TMPDIR。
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

// dump 某个类的方法表（只读本类，不含父类，避免触发方法决议）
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
        if (names.count > 0) {
            // 分块写，避免单行过长
            for (int start = 0; start < (int)names.count; start += 12) {
                int end = MIN(start + 12, (int)names.count);
                NSArray *chunk = [names subarrayWithRange:NSMakeRange(start, end - start)];
                DSTLog(@"  %@", [chunk componentsJoinedByString:@", "]);
            }
        } else {
            DSTLog(@"  (空 —— 类可能仍未 realize)");
        }
        free(list);
    }
}

// dump 一个 view 的子树（限制深度，避免日志爆炸）
static void DSTDumpView(UIView *view, int depth, int maxDepth) {
    if (!view || depth > maxDepth) return;
    NSString *indent = [@"" stringByPaddingToLength:depth * 2 withString:@" " startingAtIndex:0];
    CGRect f = view.frame;
    DSTLog(@"%@%@ frame=(%.0f,%.0f %.0fx%.0f) hidden=%d tag=%ld label=%@",
           indent, NSStringFromClass([view class]), f.origin.x, f.origin.y,
           f.size.width, f.size.height, view.hidden, (long)view.tag,
           view.accessibilityLabel ?: @"(nil)");
    // 下拉切相机的 pan gesture 在这里
    for (UIGestureRecognizer *g in view.gestureRecognizers) {
        NSString *state = @"other";
        if ([g isKindOfClass:[UIPanGestureRecognizer class]]) state = @"pan";
        else if ([g isKindOfClass:[UIPinchGestureRecognizer class]]) state = @"pinch";
        else if ([g isKindOfClass:[UITapGestureRecognizer class]]) state = @"tap";
        DSTLog(@"%@  [手势] %@ %@ enabled=%d", indent, state,
               NSStringFromClass([g class]), g.enabled);
    }
    for (UIView *sub in view.subviews) {
        DSTDumpView(sub, depth + 1, maxDepth);
    }
}

static BOOL dyyyDumpedClasses = NO;

static void DSTRunProbe(NSString *phase) {
    @autoreleasepool {
        DSTLog(@"===== DuoShanTab 探针 v0.4 [%@] pid=%d =====", phase, getpid());
        if ([phase isEqualToString:@"首次"]) {
            DSTLog(@"bundle=%@ version=%@", [[NSBundle mainBundle] bundleIdentifier],
                   [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"]);
            DSTLog(@"LOGPATH=%@", DSTLogPath());  // 供核对：必须是多闪容器 Documents 下
        }

        // 类表只在首次 dump，避免重复刷日志
        if (!dyyyDumpedClasses) {
            dyyyDumpedClasses = YES;
            NSArray *classNames = @[
                @"AWETabBarController", @"AWEBasicModeTabBarViewController",
                @"AWEDuoShanTabBarManager", @"AWETabBar", @"AWETabBarButton",
                @"AWETabBarInnerView", @"AWEBizTabBarItemsConfig",
                @"AWEBizTabBarItemConfigsMap", @"AWEBizTabBarItemConfigsRegister",
                @"AWEBizTabBarItemConfigManager", @"AWEBizTabBarMessageItemConfig",
                @"AWEIMMessageTabRootViewController"
            ];
            for (NSString *name in classNames) {
                Class cls = NSClassFromString(name);
                DSTLog(@"类 %@ : %@", name, cls ? @"存在" : @"不存在");
                if (cls) DSTDumpClassMethods(cls);
            }
        }

        // 视图层级（每阶段都 dump，覆盖主界面 → 聊天页的手势）
        UIApplication *app = [UIApplication sharedApplication];
        NSArray *windows = [app windows];
        DSTLog(@"--- windows 共 %lu 个, keyWindow=%@ ---",
               (unsigned long)windows.count, NSStringFromClass([[app keyWindow] class]));
        for (UIView *w in windows) {
            DSTLog(@"--- window: %@ ---", NSStringFromClass([w class]));
            DSTDumpView(w, 0, 7);
        }
    }
}

%ctor {
    @autoreleasepool {
        // 【关键】ctor 里零类操作、零扫描 —— 只挂延迟任务。
        // 2s：App 启动完成，主界面可见；8s / 20s：老板手动切到聊天页后的手势。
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
