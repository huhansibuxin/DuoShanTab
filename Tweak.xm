#import <UIKit/UIKit.h>
#import <objc/runtime.h>

// ============================================================
// DuoShanTab 探针版 v0.1 —— 只 dump 信息，不改任何 UI
// 目标：拿到多闪 TabBar 的真实类名 / 视图层级 / 方法表，
//       为正式"只留聊天 Tab"的 hook 提供 100% 准确签名。
// 日志落点（老板铁律）：写进多闪自己的沙盒 Documents，不用 TMPDIR。
//   roothide root SSH 读：/rootfs/private/var/mobile/Containers/Data/Application/<UUID>/Documents/
// ============================================================

static NSString *DSTLogPath(void) {
    static NSString *path = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        // 注入进程=多闪，NSSearchPathForDirectoriesInDomains 返回的就是多闪自己的容器 Documents。
        // 绝不写公共目录 /var/mobile/Documents（老板铁律：写进目标 App 自己的沙盒）。
        NSArray *paths = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES);
        NSString *doc = paths.firstObject;
        if (doc.length == 0) {
            // 兜底也只落在容器内 Caches，不碰公共目录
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
    if (!cls) {
        return;
    }
    DSTLog(@"--- 方法表 %@ ---", NSStringFromClass(cls));
    unsigned int count = 0;
    Method *list = class_copyMethodList(cls, &count);
    if (list) {
        NSMutableArray *names = [NSMutableArray array];
        for (unsigned int i = 0; i < count; i++) {
            [names addObject:NSStringFromSelector(method_getName(list[i]))];
        }
        [names sortUsingSelector:@selector(compare:)];
        DSTLog(@"%@", [names componentsJoinedByString:@", "]);
        free(list);
    }
}

// dump 一个 view 的子树（限制深度，避免日志爆炸）
static void DSTDumpView(UIView *view, int depth, int maxDepth) {
    if (!view || depth > maxDepth) {
        return;
    }
    NSString *indent = [@"" stringByPaddingToLength:depth * 2 withString:@" " startingAtIndex:0];
    CGRect f = view.frame;
    DSTLog(@"%@%@ frame=(%.0f,%.0f %.0fx%.0f) hidden=%d tag=%ld label=%@",
           indent, NSStringFromClass([view class]), f.origin.x, f.origin.y,
           f.size.width, f.size.height, view.hidden, (long)view.tag,
           view.accessibilityLabel ?: @"(nil)");
    // dump 该 view 上的手势识别器（下拉切相机的 pan gesture 在这里）
    for (UIGestureRecognizer *g in view.gestureRecognizers) {
        DSTLog(@"%@  [手势] %@ target=%@", indent, NSStringFromClass([g class]),
               [g isKindOfClass:[UIPanGestureRecognizer class]] ? @"pan" : @"other");
    }
    for (UIView *sub in view.subviews) {
        DSTDumpView(sub, depth + 1, maxDepth);
    }
}

%ctor {
    @autoreleasepool {
        DSTLog(@"===== DuoShanTab 探针启动 ctor pid=%d =====", getpid());
        DSTLog(@"bundle=%@", [[NSBundle mainBundle] bundleIdentifier]);
        DSTLog(@"version=%@", [[NSBundle mainBundle] objectForInfoDictionaryKey:@"CFBundleShortVersionString"]);
        DSTLog(@"LOGPATH=%@", DSTLogPath());  // 供老板核对：必须是多闪容器 Documents 下
        // 关键类是否存在 + 方法表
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
            if (cls) {
                DSTDumpClassMethods(cls);
            }
        }
    }
}

// 主界面出现后 dump 真实视图层级（TabBar 按钮都在这里）
%hook AWETabBarController

- (void)viewDidAppear:(BOOL)animated {
    %orig(animated);
    DSTLog(@"===== AWETabBarController viewDidAppear =====");
    UIViewController *vc = (UIViewController *)self;
    DSTLog(@"self=%@ view=%@", NSStringFromClass(object_getClass(self)), NSStringFromClass([vc.view class]));
    DSTDumpClassMethods(object_getClass(self));
    DSTLog(@"--- self.view 子树 ---");
    DSTDumpView(vc.view, 0, 4);
    BOOL hasTabBar = ((BOOL (*)(id, SEL, SEL))objc_msgSend)(self, @selector(respondsToSelector:), NSSelectorFromString(@"tabBar"));
    if (hasTabBar) {
        id tabBar = ((id (*)(id, SEL))objc_msgSend)(self, NSSelectorFromString(@"tabBar"));
        DSTLog(@"--- tabBar 对象: %@ 类=%@ ---", tabBar, tabBar ? NSStringFromClass([tabBar class]) : @"(nil)");
        if ([tabBar isKindOfClass:[UIView class]]) {
            DSTDumpView((UIView *)tabBar, 0, 4);
        }
    }
}

%end

// 聊天列表页：dump 视图层级 + 手势识别器（定位"下拉切相机"的 pan gesture）
%hook AWEIMMessageTabRootViewController

- (void)viewDidAppear:(BOOL)animated {
    %orig(animated);
    DSTLog(@"===== AWEIMMessageTabRootViewController viewDidAppear（下拉切相机探针）=====");
    UIViewController *vc = (UIViewController *)self;
    DSTLog(@"self=%@", NSStringFromClass(object_getClass(self)));
    DSTDumpClassMethods(object_getClass(self));
    DSTLog(@"--- 聊天页 self.view 子树（含手势）---");
    DSTDumpView(vc.view, 0, 4);
}

%end
