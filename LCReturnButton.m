//
//  LCReturnButton.m  v1.4
//  LiveContainer 返回按钮插件（全局 Tweaks 插件，经典单任务为主）
//
//  状态机（按用户要求）：
//    FULL   进入客 App 先显示完整圆钮（⌂），点一下 = 返回 LC 主界面
//      ↓  3 秒不用
//    DOCKED 吸附到屏幕边缘，变成一条小微珠（12×56），点一下 = 返回 LC
//      ↓  再过 5 秒
//    HIDDEN 彻底隐藏，只留一个几乎看不见的边缘热区（16×72，透明度 0.02）
//      点热区 → 回到 DOCKED 微珠；再点微珠 → 返回 LC
//    长按（0.35 秒）FULL 或 DOCKED → 拖动，松手吸附到最近边缘并记住位置，
//      然后重新走 FULL → 3 秒 → DOCKED → 5 秒 → HIDDEN
//
//  v1.0 的 bug 及 v1.1 的改法：
//  1) 点返回后 App 卡死：v1.0 自己建了一个独立 UIWindow（Alert+1 级）来放按钮，
//     在 iOS 26/27 的 Scene 架构下这个窗口会抢 keyWindow、挡住 LC 的切换流程，
//     而且 v1.0 在调完返回接口后又自己 kill 进程，和 LC 自己的杀进程抢跑。
//     v1.1 照多任务微珠插件（LCFloatingMenu / LCSwitcher）的做法：
//     不建自己的窗口，直接把按钮挂到客 App 自己的 keyWindow 顶层，
//     绝不 makeKey，不抢 keyWindow；返回时只调一次 LC 接口，
//     让 LCSharedUtils 自己在 FrontBoard 打开完成后杀进程，我只留 2.5 秒兜底。
//  2) 有些 App 不显示：v1.0 只在启动后 0.6 秒挂一次，keyWindow 还没准备好、
//     或者 App 后来换了窗口，就再也挂不上。v1.1 每 1.5 秒检查一次，
//     keyWindow 变了就重新挂上去并置顶；多任务子进程（LiveProcess.appex）
//     里也会显示，点返回就是关掉那个窗口。
//  3) 返回方法：v1.0 是删掉 selected；v1.1 照 LCFloatingMenu 的做法，
//     把 selected 写成 @"ui"（LC 约定的“显示主界面”标记），
//     再删 selectedContainer、关 LCOpenSideStore，然后调
//     LCSharedUtils launchToGuestAppWithClassicMode:0。
//
//  安装：LC → Tweaks → 全局根目录 → Import Tweak，导入 LCReturnButton.dylib，
//        点 Tweaks 页右上角签名，然后重启要用的客 App 即可。
//        v1.4：打开“向 LiveContainer 加载模块”。插件先在 LC 本体里把自己写进
//        preloadLibraries.txt，下次启动客 App 时 LC 主程序会预加载它，
//        所以客 App 开“不注入/不加载 TweakLoader”也能有返回按钮。
//
//  可调参数（改完重新编译）：
//    kFullSeconds  = 3.0   完整按钮显示几秒后吸附成微珠
//    kDockedSeconds = 5.0  微珠几秒后彻底隐藏
//    kButtonAlpha  = 0.65  完整按钮透明度
//    kBeadAlpha    = 0.55  微珠透明度
//    kHotspotAlpha = 0.02  隐藏后热区透明度（别设成 0，否则 iOS 不收点击）
//

#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <signal.h>
#import <unistd.h>
#import <sys/stat.h>
#import <mach/mach.h>
#import <sys/mman.h>
#import <string.h>

#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Warc-performSelector-leaks"

// ---------------------------------------------------------------------------
// 可调参数
// ---------------------------------------------------------------------------
static const NSTimeInterval kFullSeconds   = 3.0;
static const NSTimeInterval kDockedSeconds = 5.0;
static const CGFloat kButtonAlpha  = 0.65;
static const CGFloat kBeadAlpha    = 0.55;
static const CGFloat kHotspotAlpha = 0.02;   // 必须 > 0.01，否则收不到点击
static const CGFloat kButtonSize   = 52.0;   // v1.2：完整按钮放大
static const CGFloat kBeadWidth    = 24.0;   // v1.2：微珠加宽，更好点
static const CGFloat kBeadHeight   = 64.0;
static const CGFloat kHotspotWidth  = 30.0;  // v1.2：热区加宽，更好点但别太大
static const CGFloat kHotspotHeight = 96.0;

static NSString *const kSideKey = @"LCReturnButton_Side";       // 0 = 右，1 = 左
static NSString *const kYKey    = @"LCReturnButton_YFraction";  // 0~1
static const CGFloat kDefaultYFraction = 0.38;  // v1.3：默认初始位置改到电源键高度（约 38% 处）

// ---------------------------------------------------------------------------
// 位置持久化（v1.3：改用文件做主存储，defaults 做备份）
// v1.1 只写 NSUserDefaults，在客 App 进程里 lcSharedDefaults / App Group
// 不一定写得进去，导致每次进 App 都回到中间。LC 里客 App 是共享文件的，
// 所以位置直接写一个 JSON 到 LC 的 Documents 目录，所有客 App 都能读到。
// ---------------------------------------------------------------------------
// 前置声明（定义在下面，位置函数要用到）
static id LCDefaultsObject(NSString *key);
static void LCDefaultsSet(id value, NSString *key);

static NSString *RBPositionFilePath(void) {
    // 1) LC_HOME_PATH 环境变量（LC 给客 App 设置的）
    const char *lcHome = getenv("LC_HOME_PATH");
    if (lcHome && strlen(lcHome) > 0) {
        NSString *docs = [[NSString stringWithUTF8String:lcHome] stringByAppendingPathComponent:@"Documents"];
        struct stat st;
        if (stat(docs.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode)) {
            return [docs stringByAppendingPathComponent:@"LCReturnButtonPosition.json"];
        }
    }
    // 2) 从客 App 自身路径往上推：.../Documents/Applications/<uuid>/<App>.app
    NSString *bundlePath = [NSBundle mainBundle].bundlePath ?: @"";
    NSArray *parts = [bundlePath pathComponents];
    NSUInteger docIdx = [parts indexOfObject:@"Documents"];
    if (docIdx != NSNotFound && docIdx + 1 < parts.count) {
        NSString *docs = [[parts subarrayWithRange:NSMakeRange(0, docIdx + 1)] componentsJoinedByString:@"/"];
        return [docs stringByAppendingPathComponent:@"LCReturnButtonPosition.json"];
    }
    // 3) App Group 容器
    NSURL *groupURL = [[NSFileManager defaultManager] containerURLForSecurityApplicationGroupIdentifier:@"group.com.kdt.livecontainer.shared"];
    if (groupURL) {
        return [[groupURL path] stringByAppendingPathComponent:@"LCReturnButtonPosition.json"];
    }
    return nil;
}

static void RBSavePosition(BOOL isLeft, CGFloat yFraction) {
    NSString *path = RBPositionFilePath();
    if (path) {
        NSDictionary *dict = @{@"side": @(isLeft), @"y": @(yFraction)};
        NSData *data = [NSJSONSerialization dataWithJSONObject:dict options:0 error:nil];
        [data writeToFile:path atomically:YES];
    }
    // defaults 做备份，双保险
    LCDefaultsSet(@(isLeft), kSideKey);
    LCDefaultsSet(@(yFraction), kYKey);
}

static BOOL RBLoadPosition(BOOL *isLeftOut, CGFloat *yOut) {
    NSString *path = RBPositionFilePath();
    if (path) {
        NSData *data = [NSData dataWithContentsOfFile:path];
        if (data) {
            NSDictionary *dict = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
            if ([dict isKindOfClass:[NSDictionary class]] && dict[@"y"]) {
                *isLeftOut = [dict[@"side"] boolValue];
                *yOut = MAX(0.05, MIN(0.95, [dict[@"y"] doubleValue]));
                return YES;
            }
        }
    }
    NSNumber *side = LCDefaultsObject(kSideKey);
    NSNumber *y = LCDefaultsObject(kYKey);
    if (y) {
        *isLeftOut = side ? side.boolValue : NO;
        *yOut = MAX(0.05, MIN(0.95, y.doubleValue));
        return YES;
    }
    return NO;
}

typedef NS_ENUM(NSInteger, RBState) {
    RBStateFull,    // 完整圆钮
    RBStateDocked,  // 边缘微珠
    RBStateHidden,  // 只剩热区
};

// ---------------------------------------------------------------------------
// 读写 LC 共享 defaults（位置要跨客 App、跨重启记住）
// ---------------------------------------------------------------------------
static NSArray<NSUserDefaults *> *LCDefaultsStores(void) {
    NSMutableArray<NSUserDefaults *> *stores = [NSMutableArray array];
    if ([NSUserDefaults respondsToSelector:@selector(lcSharedDefaults)]) {
        id d = [NSUserDefaults performSelector:@selector(lcSharedDefaults)];
        if ([d isKindOfClass:[NSUserDefaults class]]) [stores addObject:d];
    }
    if ([NSUserDefaults respondsToSelector:@selector(lcUserDefaults)]) {
        id d = [NSUserDefaults performSelector:@selector(lcUserDefaults)];
        if ([d isKindOfClass:[NSUserDefaults class]] && ![stores containsObject:d]) [stores addObject:d];
    }
    NSUserDefaults *grp = [[NSUserDefaults alloc] initWithSuiteName:@"group.com.kdt.livecontainer.shared"];
    if (grp) [stores addObject:grp];
    NSUserDefaults *std = [NSUserDefaults standardUserDefaults];
    if (std && ![stores containsObject:std]) [stores addObject:std];
    return stores;
}

static id LCDefaultsObject(NSString *key) {
    for (NSUserDefaults *ud in LCDefaultsStores()) {
        id v = [ud objectForKey:key];
        if (v) return v;
    }
    return nil;
}

static void LCDefaultsSet(id value, NSString *key) {
    for (NSUserDefaults *ud in LCDefaultsStores()) {
        if (value) [ud setObject:value forKey:key];
        else [ud removeObjectForKey:key];
        [ud synchronize];
    }
}

// ---------------------------------------------------------------------------
// 返回 LC 主界面（v1.1：照 LCFloatingMenu 的做法）
// ---------------------------------------------------------------------------
static NSString *LCRealHostDocuments(void) {
    const char *lcHome = getenv("LC_HOME_PATH");
    if (lcHome && strlen(lcHome) > 0) {
        NSString *docs = [[NSString stringWithUTF8String:lcHome] stringByAppendingPathComponent:@"Documents"];
        struct stat st;
        if (stat(docs.fileSystemRepresentation, &st) == 0 && S_ISDIR(st.st_mode)) return docs;
    }
    return nil;
}

static void LCReturnHome(BOOL isExtensionProcess) {
    // 多任务子进程里：直接结束自己，窗口关掉就回到 LC 的多任务 Dock
    if (isExtensionProcess) {
        kill(getpid(), SIGKILL);
        return;
    }

    // 经典单任务：selected = @"ui" 是 LC 约定的“显示主界面”标记
    for (NSUserDefaults *ud in LCDefaultsStores()) {
        [ud setObject:@"ui" forKey:@"selected"];
        [ud removeObjectForKey:@"selectedContainer"];
        [ud removeObjectForKey:@"lastLaunchDataUUID"];
        [ud removeObjectForKey:@"GnoixContainerLaunchRequestID"];
        [ud removeObjectForKey:@"GnoixContainerLaunchRequestTime"];
        [ud setBool:NO forKey:@"LCOpenSideStore"];
        [ud synchronize];
    }
    NSString *docs = LCRealHostDocuments();
    if (docs.length) {
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm removeItemAtPath:[docs stringByAppendingPathComponent:@"next_launch_container.plist"] error:nil];
        [fm removeItemAtPath:[docs stringByAppendingPathComponent:@"container_launch_in_progress.flag"] error:nil];
    }

    Class sharedUtils = NSClassFromString(@"LCSharedUtils");
    SEL classicSel = NSSelectorFromString(@"launchToGuestAppWithClassicMode:");
    if (sharedUtils && [sharedUtils respondsToSelector:classicSel]) {
        BOOL ok = ((BOOL (*)(id, SEL, NSUInteger))[sharedUtils methodForSelector:classicSel])(sharedUtils, classicSel, 0);
        if (ok) {
            // LCSharedUtils 会在 FrontBoard 打开完成后自己杀掉本进程。
            // 只留一个兜底：如果 2.5 秒后还活着（打开没成功），再杀掉，
            // 宁可回到桌面，也不能卡死在客 App 里。
            dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.5 * NSEC_PER_SEC)),
                           dispatch_get_main_queue(), ^{ kill(getpid(), SIGKILL); });
            return;
        }
    }
    // 接口不可用时也直接结束，避免卡死
    kill(getpid(), SIGKILL);
}

// ---------------------------------------------------------------------------
// 悬浮按钮控制器：按钮直接挂在客 App 的 keyWindow 上，不建自己的窗口
// ---------------------------------------------------------------------------
@interface LCReturnButtonController : NSObject <UIGestureRecognizerDelegate>
@property (nonatomic, strong) UIView *beadView;     // FULL 圆钮 / DOCKED 微珠，共用一个 view
@property (nonatomic, strong) UILabel *beadLabel;   // FULL 时的 ⌂，DOCKED 时隐藏
@property (nonatomic, strong) UIView *hotspotView;  // HIDDEN 时的边缘热区
@property (nonatomic, strong) NSTimer *dockTimer;
@property (nonatomic, strong) NSTimer *hideTimer;
@property (nonatomic, strong) NSTimer *mountTimer;
@property (nonatomic, assign) RBState state;
@property (nonatomic, assign) BOOL isLeft;
@property (nonatomic, assign) CGFloat yFraction;
@property (nonatomic, assign) BOOL isExtensionProcess;
@property (nonatomic, assign) BOOL dragging;
@property (nonatomic, assign) BOOL justDragged;   // 刚拖完，防误触返回
@property (nonatomic, assign) CGPoint dragStartCenter;
@property (nonatomic, assign) CGPoint dragStartTouch;
@end

@implementation LCReturnButtonController

- (void)setup {
    // 先读文件里存的上次位置，读不到再读 defaults，都没有就用默认（右侧、电源键高度 0.38）
    BOOL savedLeft = NO;
    CGFloat savedY = kDefaultYFraction;
    if (RBLoadPosition(&savedLeft, &savedY)) {
        self.isLeft = savedLeft;
        self.yFraction = savedY;
    } else {
        self.isLeft = NO;
        self.yFraction = kDefaultYFraction;
    }
    self.state = RBStateFull;

    // 共用的按钮 view：FULL 是圆钮，DOCKED 是边缘微珠
    self.beadView = [[UIView alloc] initWithFrame:[self fullFrame]];
    self.beadView.backgroundColor = [[UIColor blackColor] colorWithAlphaComponent:0.45];
    self.beadView.layer.cornerRadius = kButtonSize / 2;
    self.beadView.layer.borderColor = [[UIColor whiteColor] colorWithAlphaComponent:0.35].CGColor;
    self.beadView.layer.borderWidth = 0.8;
    self.beadView.alpha = kButtonAlpha;
    self.beadView.userInteractionEnabled = YES;

    self.beadLabel = [[UILabel alloc] initWithFrame:self.beadView.bounds];
    self.beadLabel.text = @"\uF8FF";   // v1.2：图标换成苹果 
    self.beadLabel.font = [UIFont systemFontOfSize:28 weight:UIFontWeightMedium];
    self.beadLabel.textColor = [UIColor whiteColor];
    self.beadLabel.textAlignment = NSTextAlignmentCenter;
    self.beadLabel.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [self.beadView addSubview:self.beadLabel];

    UITapGestureRecognizer *tap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onTap)];
    tap.delegate = self;
    [self.beadView addGestureRecognizer:tap];

    UILongPressGestureRecognizer *lp = [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(onLongPress:)];
    lp.minimumPressDuration = 0.35;
    lp.delegate = self;
    [self.beadView addGestureRecognizer:lp];

    // 隐藏后的边缘热区：几乎完全透明，但还能点
    self.hotspotView = [[UIView alloc] initWithFrame:[self hotspotFrame]];
    self.hotspotView.backgroundColor = [UIColor clearColor];
    self.hotspotView.alpha = kHotspotAlpha;
    self.hotspotView.hidden = YES;
    self.hotspotView.userInteractionEnabled = YES;
    UITapGestureRecognizer *hotTap = [[UITapGestureRecognizer alloc] initWithTarget:self action:@selector(onHotspotTap)];
    [self.hotspotView addGestureRecognizer:hotTap];

    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(onOrientationChange)
                                                 name:UIDeviceOrientationDidChangeNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(ensureMounted)
                                                 name:UIWindowDidBecomeKeyNotification object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self selector:@selector(ensureMounted)
                                                 name:UIWindowDidBecomeVisibleNotification object:nil];

    // 先挂一次，之后每 1.5 秒检查一次：keyWindow 变了 / 被盖住了就重新挂上去置顶
    [self ensureMounted];
    [self showFull];
    __weak typeof(self) weakSelf = self;
    self.mountTimer = [NSTimer scheduledTimerWithTimeInterval:1.5 repeats:YES block:^(NSTimer * _Nonnull timer) {
        [weakSelf ensureMounted];
    }];
}

- (BOOL)gestureRecognizer:(UIGestureRecognizer *)g1 shouldRecognizeSimultaneouslyWithGestureRecognizer:(UIGestureRecognizer *)g2 {
    return YES;
}

// --- 找到客 App 当前的 keyWindow ---
- (UIWindow *)currentKeyWindow {
    UIApplication *app = [UIApplication sharedApplication];
    for (UIScene *scene in app.connectedScenes) {
        if (![scene isKindOfClass:[UIWindowScene class]]) continue;
        UIWindowScene *ws = (UIWindowScene *)scene;
        if (ws.activationState != UISceneActivationStateForegroundActive) continue;
        if (ws.keyWindow) return ws.keyWindow;
        for (UIWindow *w in ws.windows) {
            if (w.isKeyWindow) return w;
        }
    }
    if (app.keyWindow) return app.keyWindow;
    return app.windows.lastObject;
}

- (void)ensureMounted {
    UIWindow *win = [self currentKeyWindow];
    if (!win) return;
    if (self.beadView.superview != win) [win addSubview:self.beadView];
    if (self.hotspotView.superview != win) [win addSubview:self.hotspotView];
    // 置顶，但绝不抢 keyWindow
    [win bringSubviewToFront:self.hotspotView];
    [win bringSubviewToFront:self.beadView];
    [self layoutViews];
}

- (void)onOrientationChange {
    [self layoutViews];
}

// --- 位置 ---
- (CGRect)fullFrame {
    UIWindow *win = [self currentKeyWindow];
    CGSize size = win ? win.bounds.size : [UIScreen mainScreen].bounds.size;
    CGFloat y = self.yFraction * size.height - kButtonSize / 2;
    y = MAX(60, MIN(size.height - kButtonSize - 60, y));
    CGFloat x = self.isLeft ? 8.0 : size.width - 8.0 - kButtonSize;
    return CGRectMake(x, y, kButtonSize, kButtonSize);
}

- (CGRect)dockedFrame {
    UIWindow *win = [self currentKeyWindow];
    CGSize size = win ? win.bounds.size : [UIScreen mainScreen].bounds.size;
    CGFloat y = self.yFraction * size.height - kBeadHeight / 2;
    y = MAX(60, MIN(size.height - kBeadHeight - 60, y));
    // 微珠大部分露在屏幕里（只藏 8pt 在边缘外），中间的  能看清，也好点
    CGFloat x = self.isLeft ? -8.0 : size.width - kBeadWidth + 8.0;
    return CGRectMake(x, y, kBeadWidth, kBeadHeight);
}

- (CGRect)hotspotFrame {
    UIWindow *win = [self currentKeyWindow];
    CGSize size = win ? win.bounds.size : [UIScreen mainScreen].bounds.size;
    CGFloat y = self.yFraction * size.height - kHotspotHeight / 2;
    y = MAX(60, MIN(size.height - kHotspotHeight - 60, y));
    CGFloat x = self.isLeft ? 0 : size.width - kHotspotWidth;
    return CGRectMake(x, y, kHotspotWidth, kHotspotHeight);
}

- (void)layoutViews {
    if (self.state == RBStateFull) {
        self.beadView.frame = [self fullFrame];
    } else if (self.state == RBStateDocked) {
        self.beadView.frame = [self dockedFrame];
    }
    self.hotspotView.frame = [self hotspotFrame];
}

// --- 状态机 ---
- (void)cancelTimers {
    [self.dockTimer invalidate]; self.dockTimer = nil;
    [self.hideTimer invalidate]; self.hideTimer = nil;
}

- (void)showFull {
    [self cancelTimers];
    self.state = RBStateFull;
    self.hotspotView.hidden = YES;
    self.beadView.hidden = NO;
    self.beadLabel.hidden = NO;
    self.beadLabel.font = [UIFont systemFontOfSize:28 weight:UIFontWeightMedium];
    [self ensureMounted];
    self.beadView.frame = [self fullFrame];
    self.beadView.layer.cornerRadius = kButtonSize / 2;
    [UIView animateWithDuration:0.25 animations:^{ self.beadView.alpha = kButtonAlpha; }];
    __weak typeof(self) weakSelf = self;
    self.dockTimer = [NSTimer scheduledTimerWithTimeInterval:kFullSeconds repeats:NO block:^(NSTimer * _Nonnull t) {
        [weakSelf dockBead];
    }];
}

- (void)dockBead {
    if (self.dragging) { [self showFull]; return; }
    [self cancelTimers];
    self.state = RBStateDocked;
    self.hotspotView.hidden = YES;
    self.beadView.hidden = NO;
    self.beadLabel.hidden = NO;   // v1.2：微珠上也显示 ，小一点
    self.beadLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    [self ensureMounted];
    [UIView animateWithDuration:0.3 animations:^{
        self.beadView.frame = [self dockedFrame];
        self.beadView.layer.cornerRadius = kBeadWidth / 2;
        self.beadView.alpha = kBeadAlpha;
    }];
    __weak typeof(self) weakSelf = self;
    self.hideTimer = [NSTimer scheduledTimerWithTimeInterval:kDockedSeconds repeats:NO block:^(NSTimer * _Nonnull t) {
        [weakSelf hideBead];
    }];
}

- (void)hideBead {
    if (self.dragging) return;
    [self cancelTimers];
    self.state = RBStateHidden;
    [UIView animateWithDuration:0.35 animations:^{
        self.beadView.alpha = 0;
    } completion:^(BOOL finished) {
        self.beadView.hidden = YES;
        self.hotspotView.hidden = NO;
        self.hotspotView.alpha = kHotspotAlpha;
        [self ensureMounted];
    }];
}

// 热区点一下 → 显示边缘微珠
- (void)onHotspotTap {
    UIImpactFeedbackGenerator *fb = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleLight];
    [fb impactOccurred];
    [self cancelTimers];
    self.state = RBStateDocked;
    self.hotspotView.hidden = YES;
    self.beadView.hidden = NO;
    self.beadLabel.hidden = NO;
    self.beadLabel.font = [UIFont systemFontOfSize:15 weight:UIFontWeightMedium];
    [self ensureMounted];
    self.beadView.frame = [self dockedFrame];
    self.beadView.layer.cornerRadius = kBeadWidth / 2;
    self.beadView.alpha = kBeadAlpha;
    __weak typeof(self) weakSelf = self;
    self.hideTimer = [NSTimer scheduledTimerWithTimeInterval:kDockedSeconds repeats:NO block:^(NSTimer * _Nonnull t) {
        [weakSelf hideBead];
    }];
}

// 点一下按钮 / 微珠 → 返回 LC
- (void)onTap {
    if (self.dragging || self.justDragged) return;
    UIImpactFeedbackGenerator *fb = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [fb impactOccurred];
    LCReturnHome(self.isExtensionProcess);
}

// 长按拖动
- (void)onLongPress:(UILongPressGestureRecognizer *)lp {
    UIWindow *win = [self currentKeyWindow];
    if (!win) return;
    CGPoint touch = [lp locationInView:win];
    if (lp.state == UIGestureRecognizerStateBegan) {
        self.dragging = YES;
        [self cancelTimers];
        // 拖动时先恢复成完整圆钮，方便看位置
        self.state = RBStateFull;
        self.hotspotView.hidden = YES;
        self.beadView.hidden = NO;
        self.beadLabel.hidden = NO;
        self.beadLabel.font = [UIFont systemFontOfSize:28 weight:UIFontWeightMedium];
        self.beadView.layer.cornerRadius = kButtonSize / 2;
        self.beadView.alpha = 0.9;
        self.dragStartCenter = self.beadView.center;
        self.dragStartTouch = touch;
        UIImpactFeedbackGenerator *fb = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
        [fb impactOccurred];
    } else if (lp.state == UIGestureRecognizerStateChanged) {
        CGPoint c = self.dragStartCenter;
        c.x += touch.x - self.dragStartTouch.x;
        c.y += touch.y - self.dragStartTouch.y;
        CGSize size = win.bounds.size;
        c.x = MAX(kButtonSize / 2, MIN(size.width - kButtonSize / 2, c.x));
        c.y = MAX(80, MIN(size.height - 80, c.y));
        self.beadView.center = c;
    } else if (lp.state == UIGestureRecognizerStateEnded ||
               lp.state == UIGestureRecognizerStateCancelled) {
        self.dragging = NO;
        // 拖完 0.5 秒内不响应点按，防止松手那一下误触返回
        self.justDragged = YES;
        __weak typeof(self) weakSelf = self;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ weakSelf.justDragged = NO; });
        CGSize size = win.bounds.size;
        self.isLeft = self.beadView.center.x < size.width / 2;
        self.yFraction = self.beadView.center.y / size.height;
        // 拖完立刻存到文件 + defaults，下次进任何客 App 都还是这个位置
        RBSavePosition(self.isLeft, self.yFraction);
        // 松手后重新走 FULL → 3 秒吸附 → 5 秒隐藏
        [self showFull];
    }
}

@end

// ---------------------------------------------------------------------------
// 入口：只在客 App 里生效，不在 LC 宿主本身、SideStore 内置里生效
// ---------------------------------------------------------------------------
static LCReturnButtonController *gController = nil;

// v1.4：把自己的路径写进 LC 的 preloadLibraries.txt。
// LC 主程序每次启动都会先 dlopen 里面列的库再进 bootstrap，
// 这样客 App 不注入 TweakLoader 时插件也能进进程。
static void RBWritePreload(void) {
    Dl_info info;
    if (!dladdr((void *)RBWritePreload, &info) || !info.dli_fname) return;
    NSString *selfPath = [NSString stringWithUTF8String:info.dli_fname];
    NSString *home = NSHomeDirectory();
    if (!home.length || !selfPath.length) return;
    NSString *libDir = [home stringByAppendingPathComponent:@"Library"];
    [[NSFileManager defaultManager] createDirectoryAtPath:libDir
                              withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *file = [libDir stringByAppendingPathComponent:@"preloadLibraries.txt"];
    // 已有内容（比如 MetalANGLE）就追加，不覆盖
    NSString *existing = [NSString stringWithContentsOfFile:file encoding:NSUTF8StringEncoding error:nil] ?: @"";
    if ([existing containsString:selfPath]) return;
    NSString *content = existing.length ? [existing stringByAppendingFormat:@"\n%@", selfPath] : selfPath;
    [content writeToFile:file atomically:YES encoding:NSUTF8StringEncoding error:nil];
}

// v1.4：把自己在 dyld 镜像列表里的路径改成系统库样子，
// 配合 LC 的“从 dyld API 中隐藏”减少被扫到的机会。
static void RBHideOwnImagePath(void) {
    Dl_info info;
    if (!dladdr((void *)RBHideOwnImagePath, &info) || !info.dli_fname) return;
    if (!strstr(info.dli_fname, "Tweaks") && !strstr(info.dli_fname, "LiveContainer")) return;
    char fakePath[PATH_MAX];
    snprintf(fakePath, sizeof(fakePath), "/usr/lib/%p.dylib", info.dli_fbase);
    kern_return_t ret = vm_protect(mach_task_self(), (vm_address_t)info.dli_fname,
                                   PATH_MAX, false, PROT_READ | PROT_WRITE);
    if (ret == KERN_SUCCESS) {
        strncpy((char *)info.dli_fname, fakePath, PATH_MAX - 1);
        vm_protect(mach_task_self(), (vm_address_t)info.dli_fname,
                   PATH_MAX, false, PROT_READ);
    }
}

__attribute__((constructor))
static void LCReturnButtonInit(void) {
    // 先写预加载（要在改路径之前拿到真实路径）
    RBWritePreload();
    dispatch_async(dispatch_get_main_queue(), ^{
        NSString *bundlePath = [NSBundle mainBundle].bundlePath ?: @"";
        NSString *procName = [NSProcessInfo processInfo].processName ?: @"";
        BOOL isExtension = [bundlePath hasSuffix:@".appex"] ||
                           [procName containsString:@"LiveProcess"] ||
                           [bundlePath containsString:@".appex/"];
        BOOL isGuest = [bundlePath containsString:@"/Documents/Applications/"];
        if (!isGuest && !isExtension) {
            // LC 本体界面：不显示按钮，只保持预加载文件在位，
            // 这样直接点客 App 启动时插件能被预加载进去。
            RBWritePreload();
            [NSTimer scheduledTimerWithTimeInterval:2.0 repeats:YES block:^(NSTimer * _Nonnull t) {
                RBWritePreload();
            }];
            return;
        }
        RBHideOwnImagePath();
        if ([NSUserDefaults respondsToSelector:@selector(isSideStore)]) {
            if ([NSUserDefaults performSelector:@selector(isSideStore)]) return;
        }

        gController = [[LCReturnButtonController alloc] init];
        gController.isExtensionProcess = isExtension;
        // 晚 0.6 秒再挂，等客 App 的 keyWindow 准备好；挂不上就每 0.5 秒重试
        __block int attempts = 0;
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.6 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [gController setup];
            NSTimer *retry = [NSTimer scheduledTimerWithTimeInterval:0.5 repeats:YES block:^(NSTimer * _Nonnull t) {
                if (gController.beadView.superview) { [t invalidate]; return; }
                if (++attempts > 20) { [t invalidate]; return; }
                [gController ensureMounted];
            }];
            (void)retry;
        });
    });
}
