// RingVolume —— 控制中心音量模块复用系统第二条滑条（secondary）作为铃声槽。
// 目标进程：com.apple.springboard
//
// 纯 libobjc 原生运行时，不链接 CydiaSubstrate / Logos，rootless / roothide 均可加载。
//
// 复用方案（依据 iOS 16.5 真机 dump，RVDiagnostic2.txt 1.4.5）：
//   MRUVolumeViewController.view -> MRUVolumeView
//   MRUVolumeView.primarySlider   -> 媒体音量滑条（保持系统原生布局，不做任何 frame/约束改写）
//   MRUVolumeView.secondarySlider -> 复用为铃声音量滑条：
//       * 门控 MRUVolumeView.showSecondarySlider 保持打开；
//       * 拖动走 secondarySliderValueDidChange:，重定向写入 Ringtone 类别；
//       * 铃声百分比/填充随 value 由系统滑条自身更新；铃铛/斜杠图标挂到滑条 glyph 出口。
//   亮度模块是独立的 CCUIDisplayModuleViewController，不在本插件范围内。
//
// 加固要点：
//   1. 只认 MRUVolumeViewController / MRUVolumeView，其它 VC 一律跳过。
//   2. 安全 swizzle：生命周期方法若由基类继承，先在目标类上 class_addMethod，
//      不改 UIViewController 基类方法实现（防止 hook 泄漏到所有控制器）。
//   3. 所有私有类 / KVC / UI 调用 @try/@catch 兜底，异常不逃逸进 hook 生命周期。

#import "RingVolumePrivate.h"
#import <objc/runtime.h>

#pragma mark - 常量

static NSString *const RVRingerCategory = @"Ringtone";
static NSString *const RVPrefsSuite = @"com.fan.ring";
// 经 SBRingerControl / SBVolumeControl 初始化钩子捕获的铃声控制实例（弱引用）。
static __weak SBRingerControl *RVCapturedRinger = nil;
// 最近一次挂载的系统第二条滑条与其内容根视图，供背景布局回调再次重排。
static __weak MRUContinuousSliderView *RVLastSec = nil;
static __weak UIView *RVLastRoot = nil;
static __weak id RVLastVC = nil;
// 挂在父级 root 上的透明触摸层与铃铛图标（原生 sec 内部手势排他，触摸层不进 sec 层级）。
static __weak UIView *RVLastCap = nil;
static __weak UIImageView *RVBellIcon = nil;
// 程序化写 value 时屏蔽自身拖动回调，避免回环写音量。
static BOOL RVSuppressingValue = NO;

static MRUContinuousSliderView *RVSecondarySlider(UIView *root);
static void RVInstallRingerHooks(void);
static void RVApplySecState(id sec);
static void RVUpdateBellIcon(void);
static void RVProbeLine(NSString *line);
static void RVReapply(void);

#pragma mark - 模型层（全部私有调用兜底）

static AVSystemController *RVAVSystemController(void) {
    @try {
        Class cls = objc_getClass("AVSystemController");
        if (!cls) return nil;
        if (![cls respondsToSelector:@selector(sharedAVSystemController)]) return nil;
        return (AVSystemController *)[cls sharedAVSystemController];
    } @catch (...) {
        return nil;
    }
}

// 安全地在已知存活对象的一层对象 ivar 里找响应 isRingerMuted 的铃声控制。
// 仅读类型编码为 "@"（强引用对象）的 ivar，不递归、不碰非对象/weak/block，
// 每个 ivar 都包 @try，避免裸读非法指针触发 objc_retain 崩溃。
static SBRingerControl *RVRingerControlInObject(id obj) {
    @try {
        if (!obj) return nil;
        if ([obj respondsToSelector:@selector(isRingerMuted)]) return (SBRingerControl *)obj;
        unsigned int n = 0;
        Ivar *ivars = class_copyIvarList([obj class], &n);
        for (unsigned int i = 0; i < n; i++) {
            Ivar iv = ivars[i];
            const char *enc = ivar_getTypeEncoding(iv);
            if (!enc || enc[0] != '@') continue;       // 非对象类型跳过
            if (enc[1] == '?') continue;               // block 跳过
            @try {
                id v = object_getIvar(obj, iv);
                if (v && [v respondsToSelector:@selector(isRingerMuted)]) return (SBRingerControl *)v;
            } @catch (...) {
            }
        }
        free(ivars);
    } @catch (...) {
    }
    return nil;
}

static SBRingerControl *RVRingerControl(void) {
    @try {
        // 优先：初始化钩子捕获的实例。
        if (RVCapturedRinger) return RVCapturedRinger;

        // 路径一：SBRingerControl 自身单例（若存在）。
        Class rcCls = objc_getClass("SBRingerControl");
        if (rcCls && [rcCls respondsToSelector:@selector(sharedInstance)]) {
            id rc = [rcCls sharedInstance];
            if (rc) return (SBRingerControl *)rc;
        }
        // 路径二：控制中心静音开关控制器共享实例（一层 ivar 找状态/铃声控制）。
        Class swCls = objc_getClass("SBControlCenterRingerSwitchController");
        if (swCls && [swCls respondsToSelector:@selector(sharedInstance)]) {
            SBRingerControl *rc = RVRingerControlInObject([swCls sharedInstance]);
            if (rc) return rc;
        }
        // 路径三：系统声音控制器共享实例（一层 ivar 兜底）。
        Class scCls = objc_getClass("SBSoundController");
        if (scCls && [scCls respondsToSelector:@selector(sharedInstance)]) {
            SBRingerControl *rc = RVRingerControlInObject([scCls sharedInstance]);
            if (rc) return rc;
        }
        // 路径四：SBVolumeControl 持有者经 KVC 取内部 ringerControl（含 soundController 嵌套）。
        Class vcCls = objc_getClass("SBVolumeControl");
        if (vcCls && [vcCls respondsToSelector:@selector(sharedInstance)]) {
            id vc = [vcCls sharedInstance];
            if (vc) {
                NSArray<NSString *> *rcKeys = @[@"ringerControl", @"_ringerControl", @"ringer", @"_ringer"];
                for (NSString *k in rcKeys) {
                    id rc = [vc valueForKey:k];
                    if (rc) return (SBRingerControl *)rc;
                }
                for (NSString *sk in @[@"soundController", @"_soundController"]) {
                    id sc = [vc valueForKey:sk];
                    if (!sc) continue;
                    SBRingerControl *rc = RVRingerControlInObject(sc);
                    if (rc) return rc;
                    for (NSString *k in rcKeys) {
                        id rc = [sc valueForKey:k];
                        if (rc) return (SBRingerControl *)rc;
                    }
                }
            }
        }
    } @catch (...) {
    }
    return nil;
}

static float RVRingerVolume(void) {
    @try {
        AVSystemController *avsc = RVAVSystemController();
        if (!avsc) return 0.0;
        if (![avsc respondsToSelector:@selector(getVolume:forCategory:)]) return 0.0;
        float volume = 0.0;
        [avsc getVolume:&volume forCategory:RVRingerCategory];
        return volume;
    } @catch (...) {
        return 0.0;
    }
}

static void RVSetRingerVolume(float volume) {
    @try {
        AVSystemController *avsc = RVAVSystemController();
        if (!avsc) return;
        if (![avsc respondsToSelector:@selector(setVolumeTo:forCategory:)]) return;
        [avsc setVolumeTo:volume forCategory:RVRingerCategory];
    } @catch (...) {
    }
}

static BOOL RVRingerMuted(void) {
    @try {
        SBRingerControl *rc = RVRingerControl();
        if (!rc) return NO;
        // 实例方法优先：真机 dump 确认 isRingerMuted 为真实 getter。
        if ([rc respondsToSelector:@selector(isRingerMuted)]) return [rc isRingerMuted];
        if ([rc respondsToSelector:@selector(isMuted)]) return [rc isMuted];
        if ([rc respondsToSelector:@selector(ringerMuted)]) return [rc ringerMuted];
        // KVC 兜底：属性 getter 未命中时回退到下划线 ivar。
        NSArray<NSString *> *keys = @[@"isMuted", @"_isMuted", @"isRingerMuted", @"_isRingerMuted", @"ringerMuted", @"_ringerMuted"];
        for (NSString *k in keys) {
            @try {
                id v = [rc valueForKey:k];
                if (v) return [v boolValue];
            } @catch (...) {
            }
        }
        return NO;
    } @catch (...) {
        return NO;
    }
}

static void RVToggleMute(void) {
    @try {
        SBRingerControl *rc = RVRingerControl();
        if (!rc) return;
        if ([rc respondsToSelector:@selector(toggleRingerMute)]) {
            [rc toggleRingerMute];
            return;
        }
        BOOL target = !RVRingerMuted();
        if ([rc respondsToSelector:@selector(setRingerMuted:)]) {
            [rc setRingerMuted:target];
        } else if ([rc respondsToSelector:@selector(setIsMuted:)]) {
            [rc setValue:@(target) forKey:@"isMuted"];
        }
    } @catch (...) {
    }
}

// 滑条联动：直接写入目标静音态。
static void RVSetMuted(BOOL muted) {
    @try {
        SBRingerControl *rc = RVRingerControl();
        if (!rc) return;
        if ([rc respondsToSelector:@selector(setRingerMuted:)]) {
            [rc setRingerMuted:muted];
        } else if ([rc respondsToSelector:@selector(setIsMuted:)]) {
            [rc setValue:@(muted) forKey:@"isMuted"];
        }
    } @catch (...) {
    }
}

#pragma mark - 视图查找

static BOOL RVIsExpanded(UIView *root) {
    @try {
        if ([root respondsToSelector:@selector(isExpanded)]) {
            return [[root valueForKey:@"isExpanded"] boolValue];
        }
    } @catch (...) {
    }
    return root.bounds.size.width > 100.0;
}

static MRUContinuousSliderView *RVSecondarySlider(UIView *root) {
    @try {
        MRUVolumeView *mv = (MRUVolumeView *)root;
        if ([mv respondsToSelector:@selector(secondarySlider)]) {
            id sec = [mv secondarySlider];
            if (sec) return (MRUContinuousSliderView *)sec;
        }
    } @catch (...) {
    }
    return nil;
}

#pragma mark - 复用第二条滑条

// 把系统第二条滑条刷成铃声槽：只回填铃声音量，外观（图标/填充/标签）全部交给原生滑条，
// 不注入自定义 glyph 或材质，观察系统/其它插件是否补原生图标。
static void RVApplySecState(id sec) {
    @try {
        if (!sec) return;
        float vol = RVRingerVolume();
        RVSuppressingValue = YES;
        [(CCUIBaseSliderView *)sec setValue:vol];
        RVSuppressingValue = NO;
        RVUpdateBellIcon();
    } @catch (...) {
    }
}

// 探针：确认 touches 序列是否真的到达透明触摸层（真机回传 /var/mobile/Library/RVProbe.txt）。
static void RVProbeLine(NSString *line) {
    @try {
        NSString *path = @"/var/mobile/Library/RVProbe.txt";
        NSString *entry = [NSString stringWithFormat:@"%@ t=%lld\n", line, (long long)([NSDate date].timeIntervalSince1970 * 1000)];
        NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
        if (fh) { [fh seekToEndOfFile]; [fh writeData:[entry dataUsingEncoding:NSUTF8StringEncoding]]; [fh closeFile]; }
        else { [entry writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil]; }
    } @catch (...) {
    }
}

#pragma mark - 自建触摸层与铃铛（诊断 1.4.8：外部挂到 sec 的手势全程 state=0，被控件内部手势排他堵死）

// 透明触摸覆盖层：成为命中视图，直接接 touches 序列，绕开系统滑条内部手势的竞争。
@interface RVCaptureView : UIView
@property (nonatomic, copy) void (^onUpdate)(float vv);
@property (nonatomic, assign) CGPoint startPt;
@property (nonatomic, assign) BOOL moved;
// 铃声槽在父级 root 坐标系的矩形；触点落在此矩形外时直接穿透，不吞媒体卡触点。
@property (nonatomic, assign) CGRect slotInRoot;
@end

@implementation RVCaptureView
// 命中过滤：只接住铃声槽内的触点，其余区域返回 nil 让事件落到下面的媒体卡。
- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    @try {
        if (!CGRectIsEmpty(self.slotInRoot) && self.superview) {
            CGPoint rootP = [self convertPoint:point toView:self.superview];
            if (!CGRectContainsPoint(self.slotInRoot, rootP)) return nil;
        }
    } @catch (...) {
    }
    return [super hitTest:point withEvent:event];
}
- (void)rv_trackTouch:(UITouch *)touch {
    if (!self.onUpdate) return;
    CGFloat h = self.bounds.size.height;
    if (h <= 0.0) return;
    CGPoint p = [touch locationInView:self];
    CGFloat dy = p.y - self.startPt.y;
    if (dy > 10.0 || dy < -10.0) self.moved = YES;
    float vv = MAX(0.0, MIN(1.0, 1.0 - p.y / h));
    self.onUpdate(vv);
}
- (void)touchesBegan:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesBegan:touches withEvent:event];
    RVProbeLine(@"began");
    UITouch *t = touches.anyObject;
    self.startPt = [t locationInView:self];
    self.moved = NO;
}
- (void)touchesMoved:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesMoved:touches withEvent:event];
    RVProbeLine(@"moved");
    [self rv_trackTouch:touches.anyObject];
}
- (void)touchesEnded:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesEnded:touches withEvent:event];
    if (!self.moved) { RVToggleMute(); RVApplySecState(RVLastSec); RVUpdateBellIcon(); }
}
- (void)touchesCancelled:(NSSet<UITouch *> *)touches withEvent:(UIEvent *)event {
    [super touchesCancelled:touches withEvent:event];
}
@end

// 按当前静音态刷新铃铛图标。
static void RVUpdateBellIcon(void) {
    @try {
        UIImageView *iv = RVBellIcon;
        if (!iv) return;
        BOOL muted = RVRingerMuted();
        NSString *name = muted ? @"bell.slash.fill" : @"bell.fill";
        UIImageSymbolConfiguration *cfg = [UIImageSymbolConfiguration configurationWithPointSize:24.0 weight:UIImageSymbolWeightRegular];
        iv.image = [UIImage systemImageNamed:name withConfiguration:cfg];
        iv.tintColor = [UIColor whiteColor];
    } @catch (...) {
    }
}

// 把追踪到的铃声值写回原生卡片（填充/标签），写入 Ringtone 类别并联动静音。
static void RVApplyRingerValue(float vv) {
    @try {
        MRUContinuousSliderView *sec = RVLastSec;
        RVSuppressingValue = YES;
        [sec setValue:vv];
        RVSuppressingValue = NO;
        RVSetRingerVolume(vv);
        BOOL wantMuted = vv <= 0.001;
        if (wantMuted != RVRingerMuted()) RVSetMuted(wantMuted);
        RVUpdateBellIcon();
    } @catch (...) {
    }
}

// 在父级 root 上挂透明触摸层（对齐 sec 槽位）+ 铃铛；不进 sec 内部层级，绕开其手势排他。
static void RVAttachCaptureAndBell(UIView *root, MRUContinuousSliderView *sec) {
    @try {
        if (!root || !sec) return;
        RVCaptureView *cap = (RVCaptureView *)RVLastCap;
        if (!cap) {
            [[NSFileManager defaultManager] removeItemAtPath:@"/var/mobile/Library/RVProbe.txt" error:nil];
            cap = [[RVCaptureView alloc] initWithFrame:sec.frame];
            cap.backgroundColor = nil;
            __weak MRUContinuousSliderView *wsec = sec;
            cap.onUpdate = ^(float vv) {
                RVLastSec = wsec;
                RVApplyRingerValue(vv);
            };
            [root addSubview:cap];
            RVLastCap = cap;

            UIImageView *bell = [[UIImageView alloc] initWithFrame:CGRectMake(0.0, 24.0, sec.frame.size.width, 34.0)];
            bell.contentMode = UIViewContentModeScaleAspectFit;
            bell.userInteractionEnabled = NO;
            [root addSubview:bell];
            RVBellIcon = bell;
        }
        cap.frame = sec.frame;
        cap.slotInRoot = sec.frame;
        cap.hidden = NO;
        UIImageView *bell = RVBellIcon;
        if (bell) {
            bell.frame = CGRectMake(sec.frame.origin.x, sec.frame.origin.y + 24.0, sec.frame.size.width, 34.0);
            bell.hidden = NO;
        }
        RVUpdateBellIcon();
        id primary = [((MRUVolumeView *)root) respondsToSelector:@selector(primarySlider)] ? [((MRUVolumeView *)root) primarySlider] : nil;
        RVProbeLine([NSString stringWithFormat:@"attach primary=%@ sec=%@ cap=%@",
                     primary ? NSStringFromCGRect([primary frame]) : @"-",
                     NSStringFromCGRect(sec.frame), NSStringFromCGRect(cap.frame)]);
    } @catch (...) {
    }
}

// 放开第二条滑条交互：控制器层 + 视图层交互开关都置位，并显式启用拖动手势。
// 系统在控制器与视图各有一份 secondaryInteractionEnabled，只改视图层会被
// 控制器的 gestureRecognizer:shouldReceiveTouch: 挡掉触点。
static void RVEnableInteraction(id vc, UIView *root, id sec) {
    @try {
        if (vc && [vc respondsToSelector:@selector(setSecondaryInteractionEnabled:)]) {
            [(MRUVolumeViewController *)vc setSecondaryInteractionEnabled:YES];
        }
        if ([root respondsToSelector:@selector(setSecondaryInteractionEnabled:)]) {
            [(MRUVolumeView *)root setSecondaryInteractionEnabled:YES];
        }
        for (UIGestureRecognizer *g in [(UIView *)sec gestureRecognizers]) {
            if ([g isKindOfClass:[UIPanGestureRecognizer class]]) g.enabled = YES;
        }
    } @catch (...) {
    }
}

// 挂载/刷新：展开态把第二条滑条释放为铃声槽；紧凑态交还系统隐藏。
static void RVRefreshAttach(id vc) {
    @try {
        if (![NSStringFromClass([vc class]) isEqualToString:@"MRUVolumeViewController"]) return;
        RVInstallRingerHooks();

        UIView *root = [(UIViewController *)vc view];
        if (!root || ![NSStringFromClass(root.class) isEqualToString:@"MRUVolumeView"]) return;

        MRUContinuousSliderView *sec = RVSecondarySlider(root);
        if (!sec) return;
        RVLastRoot = root;
        RVLastSec = sec;
        RVLastVC = vc;

        // 门控在展开动画开始前就置位（紧凑态也预置），避免首帧按单卡居中、第二帧再补位到左槽。
        if ([root respondsToSelector:@selector(setShowSecondarySlider:)]) {
            [(MRUVolumeView *)root setShowSecondarySlider:YES];
        }

        if (!RVIsExpanded(root)) {
            sec.hidden = YES;
            if (RVLastCap) RVLastCap.hidden = YES;
            if (RVBellIcon) RVBellIcon.hidden = YES;
            return;
        }

        RVEnableInteraction(vc, root, sec);
        sec.hidden = NO;
        sec.userInteractionEnabled = YES;
        RVAttachCaptureAndBell(root, sec);
        RVApplySecState(sec);
    } @catch (...) {
    }
}

// 背景/控制器布局完成后再次守住门控、隐藏态与铃声取值。
static void RVReapply(void) {
    @try {
        UIView *root = RVLastRoot;
        MRUContinuousSliderView *sec = RVLastSec;
        if (!root || !sec) return;
        // 门控持续守住，并重对齐触摸层/铃铛尺寸。
        if ([root respondsToSelector:@selector(setShowSecondarySlider:)]) {
            [(MRUVolumeView *)root setShowSecondarySlider:YES];
        }
        if (!RVIsExpanded(root)) {
            sec.hidden = YES;
            if (RVLastCap) RVLastCap.hidden = YES;
            if (RVBellIcon) RVBellIcon.hidden = YES;
            return;
        }
        RVEnableInteraction(RVLastVC, root, sec);
        sec.hidden = NO;
        RVAttachCaptureAndBell(root, sec);
        RVApplySecState(sec);
    } @catch (...) {
    }
}

#pragma mark - Hook 安装

static IMP rv_orig_viewDidLoad = NULL;
static IMP rv_orig_viewDidLayoutSubviews = NULL;
static IMP rv_orig_secChanged = NULL;
static IMP rv_orig_bgViewDidLayout = NULL;
static IMP rv_orig_bgViewLayout = NULL;

static void rv_viewDidLoad(id self, SEL _cmd) {
    if (rv_orig_viewDidLoad) ((void (*)(id, SEL))rv_orig_viewDidLoad)(self, _cmd);
    RVRefreshAttach(self);
}

static void rv_viewDidLayoutSubviews(id self, SEL _cmd) {
    if (rv_orig_viewDidLayoutSubviews) ((void (*)(id, SEL))rv_orig_viewDidLayoutSubviews)(self, _cmd);
    RVRefreshAttach(self);
}

// 第二条滑条拖动：重定向写入 Ringtone 类别，不再走系统原有的第二条路由写入。
static void rv_secChanged(id self, SEL _cmd, id sender) {
    if (RVSuppressingValue) return;
    @try {
        float v = [(CCUIBaseSliderView *)sender value];
        RVSetRingerVolume(v);
        BOOL wantMuted = v <= 0.001;
        if (wantMuted != RVRingerMuted()) RVSetMuted(wantMuted);
        RVApplySecState(sender);
    } @catch (...) {
    }
}

static void rv_bg_reapply(void) {
    RVReapply();
}

static void rv_bg_viewDidLayoutSubviews(id self, SEL _cmd) {
    if (rv_orig_bgViewDidLayout) ((void (*)(id, SEL))rv_orig_bgViewDidLayout)(self, _cmd);
    rv_bg_reapply();
}

static void rv_bg_view_layoutSubviews(id self, SEL _cmd) {
    if (rv_orig_bgViewLayout) ((void (*)(id, SEL))rv_orig_bgViewLayout)(self, _cmd);
    rv_bg_reapply();
}

// 安全 swizzle：class_addMethod 成功说明目标类原本没有自己实现（继承自基类），
// 此时在目标类上新增实现并保留基类实现转发；已实现则直接替换实现。
// 两种方式都不改动 UIViewController 基类方法表，避免 hook 泄漏到所有控制器。
static void RVSwizzle(Class cls, SEL sel, IMP newImp, IMP *origOut) {
    @try {
        Method m = class_getInstanceMethod(cls, sel);
        if (!m) return;
        const char *types = method_getTypeEncoding(m);
        IMP orig = method_getImplementation(m);
        if (class_addMethod(cls, sel, newImp, types)) {
            *origOut = orig;
        } else {
            method_setImplementation(m, newImp);
            *origOut = orig;
        }
    } @catch (...) {
    }
}

// 捕获钩子：SBRingerControl / SBVolumeControl 初始化与静音设置被调用时记录实例。
static IMP rv_orig_rc_init = NULL;
static IMP rv_orig_rc_plainInit = NULL;
static IMP rv_orig_rc_setMuted = NULL;
static IMP rv_orig_vc_init = NULL;
static BOOL rv_rcInitHooked = NO;
static BOOL rv_rcPlainHooked = NO;
static BOOL rv_rcMuteHooked = NO;
static BOOL rv_vcInitHooked = NO;

static id rv_rc_init(id self, SEL _cmd, id bm, id sc) {
    if (rv_orig_rc_init) self = ((id (*)(id, SEL, id, id))rv_orig_rc_init)(self, _cmd, bm, sc);
    RVCapturedRinger = (SBRingerControl *)self;
    return self;
}

static id rv_rc_plainInit(id self, SEL _cmd) {
    if (rv_orig_rc_plainInit) self = ((id (*)(id, SEL))rv_orig_rc_plainInit)(self, _cmd);
    RVCapturedRinger = (SBRingerControl *)self;
    return self;
}

static void rv_rc_setMuted(id self, SEL _cmd, BOOL muted) {
    if (rv_orig_rc_setMuted) ((void (*)(id, SEL, BOOL))rv_orig_rc_setMuted)(self, _cmd, muted);
    RVCapturedRinger = (SBRingerControl *)self;
}

static id rv_vc_init(id self, SEL _cmd, id hud, id ringer, id tele, id conf) {
    if (rv_orig_vc_init) self = ((id (*)(id, SEL, id, id, id, id))rv_orig_vc_init)(self, _cmd, hud, ringer, tele, conf);
    if (ringer) RVCapturedRinger = (SBRingerControl *)ringer;
    return self;
}

// 幂等安装：构造函数阶段类可能尚未 realized，允许之后在主线程/模块出现时重复调用补齐。
static void RVInstallRingerHooks(void) {
    @try {
        Class rc = objc_getClass("SBRingerControl");
        if (rc) {
            if (!rv_rcInitHooked) {
                RVSwizzle(rc, @selector(initWithBannerManager:soundController:), (IMP)rv_rc_init, &rv_orig_rc_init);
                rv_rcInitHooked = YES;
            }
            if (!rv_rcPlainHooked) {
                RVSwizzle(rc, @selector(init), (IMP)rv_rc_plainInit, &rv_orig_rc_plainInit);
                rv_rcPlainHooked = YES;
            }
            if (!rv_rcMuteHooked) {
                RVSwizzle(rc, @selector(setRingerMuted:), (IMP)rv_rc_setMuted, &rv_orig_rc_setMuted);
                rv_rcMuteHooked = YES;
            }
        }
        Class vc = objc_getClass("SBVolumeControl");
        if (vc && !rv_vcInitHooked) {
            RVSwizzle(vc, @selector(initWithHUDController:ringerControl:telephonyManager:conferenceManager:), (IMP)rv_vc_init, &rv_orig_vc_init);
            rv_vcInitHooked = YES;
        }
    } @catch (...) {
    }
}

__attribute__((constructor)) static void RVInstall(void) {
    @try {
        Class volumeVC = objc_getClass("MRUVolumeViewController");
        if (volumeVC) {
            RVSwizzle(volumeVC, @selector(viewDidLoad),
                      (IMP)rv_viewDidLoad, &rv_orig_viewDidLoad);
            RVSwizzle(volumeVC, @selector(viewDidLayoutSubviews),
                      (IMP)rv_viewDidLayoutSubviews, &rv_orig_viewDidLayoutSubviews);
            // 第二条滑条拖动重定向到铃声类别。
            RVSwizzle(volumeVC, @selector(secondarySliderValueDidChange:),
                      (IMP)rv_secChanged, &rv_orig_secChanged);
        }
        Class bgVC = objc_getClass("MRUVolumeBackgroundViewController");
        if (bgVC) {
            RVSwizzle(bgVC, @selector(viewDidLayoutSubviews),
                      (IMP)rv_bg_viewDidLayoutSubviews, &rv_orig_bgViewDidLayout);
        }
        Class bgView = objc_getClass("MRUVolumeBackgroundView");
        if (bgView) {
            RVSwizzle(bgView, @selector(layoutSubviews),
                      (IMP)rv_bg_view_layoutSubviews, &rv_orig_bgViewLayout);
        }
        RVInstallRingerHooks();
    } @catch (...) {
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            // 类在构造函数阶段未 realized 时，主线程稍后补齐。
            RVInstallRingerHooks();
            Class bgVC = objc_getClass("MRUVolumeBackgroundViewController");
            if (bgVC && !rv_orig_bgViewDidLayout) {
                RVSwizzle(bgVC, @selector(viewDidLayoutSubviews),
                          (IMP)rv_bg_viewDidLayoutSubviews, &rv_orig_bgViewDidLayout);
            }
            Class bgView = objc_getClass("MRUVolumeBackgroundView");
            if (bgView && !rv_orig_bgViewLayout) {
                RVSwizzle(bgView, @selector(layoutSubviews),
                          (IMP)rv_bg_view_layoutSubviews, &rv_orig_bgViewLayout);
            }
            NSUserDefaults *marker = [[NSUserDefaults alloc] initWithSuiteName:RVPrefsSuite];
            [marker setObject:[NSDate date] forKey:@"loadedAt"];
            [marker setObject:@"1.6.4" forKey:@"version"];
            [marker synchronize];
        } @catch (...) {
        }
    });
}
