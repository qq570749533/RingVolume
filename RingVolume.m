// RingVolume —— 控制中心音量模块追加铃声音量竖向滑条与静音切换
// 目标进程：com.apple.springboard
//
// 纯 libobjc 原生运行时，不链接 CydiaSubstrate / Logos，rootless / roothide 均可加载。
//
// 挂载依据（iOS 16.5 真机视图层级）：
//   MRUVolumeViewController.view -> MRUVolumeView
//   MRUVolumeView.primarySlider   -> MRUContinuousSliderView（可见的媒体音量滑条）
// 展开态：媒体卡 + 铃声卡并排；紧凑态（收起的控制中心）只保留系统媒体条，铃声卡隐藏。
// 亮度模块是独立的 CCUIDisplayModuleViewController，不在本插件范围内。
//
// 加固要点：
//   1. 只认 MRUVolumeViewController / MRUVolumeView，其它 VC 一律跳过（避免挂到祖先容器）。
//   2. 安全 swizzle：生命周期方法若由基类继承，先在目标类上 class_addMethod，
//      不改动 UIViewController 基类方法实现（防止 hook 泄漏到所有控制器）。
//   3. 去重以视图自身为准：root.subviews 内已有本类实例就复用，不再新增。
//   4. 所有私有类 / KVC / UI 调用 @try/@catch 兜底，异常不逃逸进 hook 生命周期。

#import "RingVolumePrivate.h"
#import "RingVolumeRingerSliderView.h"
#import <objc/runtime.h>

#pragma mark - 常量

static NSString *const RVRingerCategory = @"Ringtone";

// 固定私有类指针缓存：门禁比较走指针，避免每次遍历分配 NSStringFromClass。
// 固定私有类指针：非 nil 才缓存，类若晚加载下次仍可补上。
// （dispatch_once 缓存会把构造函数阶段的 Nil 钉死，主 VC 门禁永远不过。）
static Class RVClassFromSlot(const char *name, Class *slot) {
    if (*slot) return *slot;
    Class c = objc_getClass(name);
    if (c) *slot = c;
    return c;
}
static Class gVolumeVCCls = Nil;
static Class gVolumeViewCls = Nil;
static Class MRUVolumeVCClass(void)   { return RVClassFromSlot("MRUVolumeViewController", &gVolumeVCCls); }
static Class MRUVolumeViewClass(void) { return RVClassFromSlot("MRUVolumeView", &gVolumeViewCls); }
static Class gRingerCls = Nil, gSwitchCls = Nil, gSoundCls = Nil, gVolumeCtlCls = Nil, gAVCls = Nil;
static Class RVRingerControlClass(void)  { return RVClassFromSlot("SBRingerControl", &gRingerCls); }
static Class RVRingerSwitchCls(void)     { return RVClassFromSlot("SBControlCenterRingerSwitchController", &gSwitchCls); }
static Class RVSoundControllerCls(void)  { return RVClassFromSlot("SBSoundController", &gSoundCls); }
static Class RVVolumeControlCls(void)    { return RVClassFromSlot("SBVolumeControl", &gVolumeCtlCls); }
static Class RVAVSystemControllerCls(void) { return RVClassFromSlot("AVSystemController", &gAVCls); }
// 经 SBRingerControl / SBVolumeControl 初始化钩子捕获的铃声控制实例（弱引用）。
static __weak SBRingerControl *RVCapturedRinger = nil;
// 最近一次挂载的铃声滑条与其内容视图，供背景布局回调再次重排头部。
static __weak RingVolumeRingerSliderView *RVLastRv = nil;
static __weak UIView *RVLastRoot = nil;
// 喇叭 asset 被挂到 overlay 后不在 bg 子树，缓存实例供后续布局回调复用。
static __weak UIView *RVLastSpeaker = nil;

static MRUContinuousSliderView *RVSecondarySlider(UIView *root);
static MRUContinuousSliderView *RVPrimarySlider(UIView *root);
static UIView *RVOverlayAncestor(UIView *root);
static UIView *RVFindView(UIView *view, NSString *cls);
static UIView *RVVolumeBackgroundView(UIView *overlay);
static void RVInstallRingerHooks(void);
static void RVSetFrameSnap(UIView *v, CGRect f);
static void RVSetMuted(BOOL muted);

// 读取系统滑条圆角（continuousSliderCornerRadius），缺失返回 0。
static CGFloat RVSliderCornerRadius(id slider) {
    @try {
        if (slider && [slider respondsToSelector:@selector(continuousSliderCornerRadius)]) {
            NSNumber *r = [slider valueForKey:@"continuousSliderCornerRadius"];
            if (r) return r.doubleValue;
        }
    } @catch (...) {
    }
    return 0.0;
}

static BOOL RVIsExpanded(UIView *root) {
    @try {
        if ([root respondsToSelector:@selector(isExpanded)]) {
            return [[root valueForKey:@"isExpanded"] boolValue];
        }
    } @catch (...) {
    }
    return root.bounds.size.width > 100.0;
}

static void RVLayoutRinger(UIView *root, RingVolumeRingerSliderView *rv) {
    @try {
        MRUContinuousSliderView *sec = RVSecondarySlider(root);
        MRUContinuousSliderView *pri = RVPrimarySlider(root);

        // 圆角对齐系统卡片。
        CGFloat radius = RVSliderCornerRadius(pri);
        if (radius <= 0.0) radius = RVSliderCornerRadius(sec);
        if (rv.cornerRadius != radius) rv.cornerRadius = radius;

        BOOL expanded = RVIsExpanded(root) && pri;
        if (!expanded) {
            // 紧凑态（收起的控制中心）：铃声卡不显示，避免第二条卡片被挤到屏幕边缘露出一截。
            if (!rv.hidden) rv.hidden = YES;
            if (sec && !sec.hidden) sec.hidden = YES;
            return;
        }
        if (rv.hidden) rv.hidden = NO;

        // 背景改系统原生：从音量卡原生背景视图克隆材质（recipe/group 同源，只换一次）。
        UIView *overlay = RVOverlayAncestor(root);
        UIView *nativeBg = RVVolumeBackgroundView(overlay);
        if (!nativeBg) nativeBg = pri ?: sec;
        [rv adoptNativeBackdropFrom:nativeBg];

        // 描边对齐媒体卡：拷系统卡片自身层（0.5pt 白）边框到铃声卡背景层。
        [rv copyBorderFrom:pri];

        CGFloat cardW = pri.frame.size.width;
        CGFloat cardH = pri.frame.size.height;
        CGFloat cardY = pri.frame.origin.y;

        // 系统单卡模型下媒体卡会居中到 x=103，与右槽铃声卡重叠。
        // 展开态把媒体卡写回左槽 x=0（真机左槽 (0,0,150,400)）；不解绑约束、
        // 不碰门控，紧凑态不改动 pri，收起态由系统自行恢复。
        CGRect priTarget = CGRectMake(0.0, cardY, cardW, cardH);
        if (!CGRectEqualToRect(pri.frame, priTarget)) {
            RVSetFrameSnap(pri, priTarget);
        }

        // 铃声卡直接对齐系统预留的第二条滑条原生右槽 frame（真机 (206,0,150,400)），
        // sec 不可用时兜底右缘对齐 root。
        CGRect target;
        BOOL haveSec = sec && sec.frame.size.width > 1.0 && sec.frame.size.height > 1.0;
        if (haveSec) {
            target = sec.frame;
        } else {
            CGFloat rootW = root.bounds.size.width;
            target = CGRectMake(rootW - cardW, cardY, cardW, cardH);
        }

        // 隐藏系统自带的第二条滑条，避免与铃声卡片重叠显示。
        if (sec && !sec.hidden) sec.hidden = YES;

        // 仅在槽位变化时重写 frame，避免拖动时每帧与系统布局打架造成晃动。
        if (!rv.translatesAutoresizingMaskIntoConstraints) rv.translatesAutoresizingMaskIntoConstraints = YES;
        if (!CGRectEqualToRect(rv.frame, target)) {
            [NSLayoutConstraint deactivateConstraints:rv.constraints];
            RVSetFrameSnap(rv, target);
        }
    } @catch (...) {
    }
}

#pragma mark - 模型层（全部私有调用兜底）

static AVSystemController *RVAVSystemController(void) {
    @try {
        Class cls = RVAVSystemControllerCls();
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

// 解析链只在前两次尝试；命中过一次就缓存，后续布局回调直接返回，避免每帧跑 ivar 扫描。
static SBRingerControl *RVRingerControlResolve(void);
static __weak SBRingerControl *RVCachedRinger = nil;

static SBRingerControl *RVRingerControl(void) {
    SBRingerControl *rc = RVCapturedRinger;
    if (rc) return rc;
    rc = RVCachedRinger;
    if (rc) return rc;
    rc = RVRingerControlResolve();
    if (rc) RVCachedRinger = rc;
    return rc;
}

static SBRingerControl *RVRingerControlResolve(void) {
    @try {
        // 优先：初始化钩子捕获的实例。
        if (RVCapturedRinger) return RVCapturedRinger;

        // 路径一：SBRingerControl 自身单例（若存在）。
        Class rcCls = RVRingerControlClass();
        if (rcCls && [rcCls respondsToSelector:@selector(sharedInstance)]) {
            id rc = [rcCls sharedInstance];
            if (rc) return (SBRingerControl *)rc;
        }
        // 路径二：控制中心静音开关控制器共享实例（一层 ivar 找状态/铃声控制）。
        Class swCls = RVRingerSwitchCls();
        if (swCls && [swCls respondsToSelector:@selector(sharedInstance)]) {
            SBRingerControl *rc = RVRingerControlInObject([swCls sharedInstance]);
            if (rc) return rc;
        }
        // 路径三：系统声音控制器共享实例（一层 ivar 兜底）。
        Class scCls = RVSoundControllerCls();
        if (scCls && [scCls respondsToSelector:@selector(sharedInstance)]) {
            SBRingerControl *rc = RVRingerControlInObject([scCls sharedInstance]);
            if (rc) return rc;
        }
        // 路径四：SBVolumeControl 持有者经 KVC 取内部 ringerControl（含 soundController 嵌套）。
        Class vcCls = RVVolumeControlCls();
        if (vcCls && [vcCls respondsToSelector:@selector(sharedInstance)]) {
            id vc = [vcCls sharedInstance];
            if (vc) {
                // KVC 逐键 @try：缺一个键抛 NSUnknownKeyException 不能
                // 中断整条解析链，后面的键/嵌套路径还要继续试。
                NSArray<NSString *> *rcKeys = @[@"ringerControl", @"_ringerControl", @"ringer", @"_ringer"];
                for (NSString *k in rcKeys) {
                    @try {
                        id rc = [vc valueForKey:k];
                        if (rc) return (SBRingerControl *)rc;
                    } @catch (...) {
                    }
                }
                for (NSString *sk in @[@"soundController", @"_soundController"]) {
                    id sc = nil;
                    @try { sc = [vc valueForKey:sk]; } @catch (...) { }
                    if (!sc) continue;
                    SBRingerControl *rc = RVRingerControlInObject(sc);
                    if (rc) return rc;
                    for (NSString *k in rcKeys) {
                        @try {
                            id rc = [sc valueForKey:k];
                            if (rc) return (SBRingerControl *)rc;
                        } @catch (...) {
                        }
                    }
                }
            }
        }
    } @catch (...) {
    }
    return nil;
}

// 音量读取是 Celestial 同步 XPC，布局回调里每帧读一次代价明显：
// 热路径走 0.5s TTL 缓存，自己写入时同步刷新缓存，读数始终与刚写入的一致。
static const NSTimeInterval RVVolumeCacheTTL = 0.5;
static float RVVolumeCacheValue = 0.0f;
static NSTimeInterval RVVolumeCacheStamp = 0.0;

static float RVRingerVolumeFresh(void) {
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

static float RVRingerVolume(void) {
    NSTimeInterval now = CACurrentMediaTime();
    if (RVVolumeCacheStamp > 0.0 && now - RVVolumeCacheStamp < RVVolumeCacheTTL) {
        return RVVolumeCacheValue;
    }
    float v = RVRingerVolumeFresh();
    RVVolumeCacheValue = v;
    RVVolumeCacheStamp = now;
    return v;
}

static void RVSetRingerVolume(float volume) {
    @try {
        // 先更新缓存再写入：无论系统是否立即回读，界面都先跟手。
        RVVolumeCacheValue = volume;
        RVVolumeCacheStamp = CACurrentMediaTime();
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
        // KVC 兜底：属性 getter 未命中时回退到下划线 ivar（参考实现 ivar 为 _isMuted）。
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
        RVSetMuted(!RVRingerMuted());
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

// 静音/音量写入后，按当前控制态刷新铃声卡片显示。
static void RVRefreshRinger(RingVolumeRingerSliderView *view) {
    if (view) [view setRingerVolume:RVRingerVolume() muted:RVRingerMuted()];
}

#pragma mark - 挂载与布局

static RingVolumeRingerSliderView *RVExistingRinger(UIView *root) {
    @try {
        for (UIView *v in root.subviews) {
            if ([v isKindOfClass:[RingVolumeRingerSliderView class]]) {
                return (RingVolumeRingerSliderView *)v;
            }
        }
    } @catch (...) {
    }
    return nil;
}

// 取系统预留的第二条滑条 secondary；缺失时返回 nil，由调用方兜底。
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

static MRUContinuousSliderView *RVPrimarySlider(UIView *root) {
    @try {
        MRUVolumeView *mv = (MRUVolumeView *)root;
        if ([mv respondsToSelector:@selector(primarySlider)]) {
            id pri = [mv primarySlider];
            if (pri) return (MRUContinuousSliderView *)pri;
        }
    } @catch (...) {
    }
    return nil;
}

// 找到外层 overlay 容器（宽 430 的祖先，不含 root 与同帧的 ContentContainerView）。
static UIView *RVOverlayAncestor(UIView *root) {
    @try {
        UIView *v = root.superview;
        for (int i = 0; i < 5 && v; i++) {
            if (v.bounds.size.width >= 400.0) return v;
            v = v.superview;
        }
    } @catch (...) {
    }
    return nil;
}

// 递归查找首个类名匹配的视图。
static UIView *RVFindView(UIView *view, NSString *cls) {
    if (!view || !cls) return nil;
    @try {
        if ([NSStringFromClass(view.class) isEqualToString:cls]) return view;
        for (UIView *s in view.subviews) {
            UIView *hit = RVFindView(s, cls);
            if (hit) return hit;
        }
    } @catch (...) {
    }
    return nil;
}

// 系统音量卡背景视图：整树递归 + 每节点 NSStringFromClass 成本高，
// 命中后缓存，视图离屏（重建）时自动失效重找。
static __weak UIView *RVCachedBgView = nil;

static UIView *RVVolumeBackgroundView(UIView *overlay) {
    UIView *bg = RVCachedBgView;
    if (bg && bg.window) return bg;
    bg = overlay ? RVFindView(overlay, @"MRUVolumeBackgroundView") : nil;
    if (bg) RVCachedBgView = bg;
    return bg;
}

// 收集类名匹配的直接子视图（按 x 排序）。
static NSArray<UIView *> *RVCollectDirect(UIView *parent, NSString *cls) {
    NSMutableArray<UIView *> *a = [NSMutableArray array];
    if (!parent) return a;
    @try {
        for (UIView *s in parent.subviews) {
            if ([NSStringFromClass(s.class) isEqualToString:cls]) [a addObject:s];
        }
        [a sortUsingComparator:^NSComparisonResult(UIView *x, UIView *y) {
            return x.frame.origin.x < y.frame.origin.x ? NSOrderedAscending : NSOrderedDescending;
        }];
    } @catch (...) {
    }
    return a;
}

// 在子树内找一个文本非空的标签（用于识别真正的喇叭 asset，空路由占位标签高度为 0）。
static BOOL RVHasNonEmptyLabel(UIView *view) {
    @try {
        NSMutableArray<UIView *> *stack = [NSMutableArray arrayWithObject:view];
        while (stack.count > 0) {
            UIView *v = [stack lastObject]; [stack removeLastObject];
            if ([v isKindOfClass:[UILabel class]]) {
                UILabel *lb = (UILabel *)v;
                if (lb.text.length > 0) return YES;
            }
            for (UIView *s in v.subviews) [stack addObject:s];
        }
    } @catch (...) {
    }
    return NO;
}

// 识别真正的喇叭 asset：优先子树带非空标签者，兜底最左一个。
static UIView *RVSpeakerAsset(UIView *bg) {
    NSArray<UIView *> *assets = RVCollectDirect(bg, @"MRUOutputDeviceAssetView");
    if (assets.count <= 1) return assets.firstObject;
    for (UIView *a in assets) {
        if (RVHasNonEmptyLabel(a)) return a;
    }
    return assets.firstObject;
}

// 解除视图在自身及整条祖先链上的 Auto Layout 约束，改由 frame 定位，避免系统布局回弹。
// 系统约束可能装在非父视图的祖先上，逐级向上遍历引用该视图的约束；解绑一次即可，
// 后续布局由 frame 写入接管，无需每帧重复遍历约束。
static const void *RVDetachedLayoutKey = &RVDetachedLayoutKey;
// 喇叭挂到 overlay 前的系统原父级，收起时归还。
static const void *RVOrigSuperKey = &RVOrigSuperKey;

static void RVDetachFromLayout(UIView *v) {
    @try {
        if (objc_getAssociatedObject(v, RVDetachedLayoutKey)) return;
        UIView *ancestor = v;
        while (ancestor) {
            NSMutableArray *kill = [NSMutableArray array];
            for (NSLayoutConstraint *c in ancestor.constraints) {
                if (c.firstItem == (id)v || c.secondItem == (id)v) [kill addObject:c];
            }
            if (kill.count > 0) [NSLayoutConstraint deactivateConstraints:kill];
            ancestor = ancestor.superview;
        }
        v.translatesAutoresizingMaskIntoConstraints = YES;
        objc_setAssociatedObject(v, RVDetachedLayoutKey, @YES, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } @catch (...) {
    }
}

// 直接写 frame 并禁用隐式/展开动画：布局回调常处于系统展开动画块内，
// 普通 frame 赋值会被上下文动画带动，导致图标从中间滑到左/右槽位。
// 不解除任何系统约束，仅去掉本次位置变化的隐式动画与已排队动画。
static void RVSetFrameSnap(UIView *v, CGRect f) {
    @try {
        if (!v) return;
        // frame 未变不写、也不杀动画：三路 layout 同帧重复进来时，
        // 无条件 removeAllAnimations 会反复打断系统展开动画。
        if (CGRectEqualToRect(v.frame, f)) return;
        [v.layer removeAllAnimations];
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        v.frame = f;
        [CATransaction commit];
    } @catch (...) {
    }
}

// 头部布局签名：三路 layout 回调（音量 VC / 背景 VC / 背景 view）同帧重复触发，
// 输入（几何 + 父级归属 + 展开态）未变时整趟跳过，避免重复 convertRect 与写 frame。
// 签名在布局完成后按落定值存档：系统在背景布局里改动 pri/喇叭位置时输入必变，
// 背景两路仍会照常重排，不会被误合并掉。
typedef struct {
    BOOL valid;
    BOOL expanded;
    __unsafe_unretained UIView *root;
    __unsafe_unretained UIView *rv;
    __unsafe_unretained UIView *overlay;
    __unsafe_unretained UIView *speaker;
    __unsafe_unretained UIView *speakerSuper;
    __unsafe_unretained UIView *glyphSuper;
    CGRect rootBounds;
    CGRect overlayBounds;
    CGRect priFrame;
    CGRect rvFrame;
    CGSize speakerSize;
    CGFloat speakerY;
    CGRect speakerFrame;
    CGRect glyphFrame;
    CGAffineTransform rootTransform;
    CGAffineTransform overlayTransform;
    CGAffineTransform rvTransform;
    CGAffineTransform priTransform;
    CGAffineTransform speakerTransform;
} RVHeaderSig;
static RVHeaderSig rvHeaderSig;

static RVHeaderSig RVHeaderSigMake(UIView *root, RingVolumeRingerSliderView *rv,
                                   UIView *overlay, UIView *speaker,
                                   UIView *pri, BOOL expanded) {
    RVHeaderSig sig = {0};
    sig.valid = YES;
    sig.expanded = expanded;
    sig.root = root;
    sig.rv = rv;
    sig.overlay = overlay;
    sig.speaker = speaker;
    sig.speakerSuper = speaker ? speaker.superview : nil;
    sig.glyphSuper = rv.glyphView.superview;
    sig.rootBounds = root.bounds;
    sig.overlayBounds = overlay ? overlay.bounds : CGRectZero;
    sig.priFrame = pri ? pri.frame : CGRectZero;
    sig.rvFrame = rv.frame;
    sig.speakerSize = speaker ? speaker.bounds.size : CGSizeZero;
    sig.speakerY = speaker ? speaker.frame.origin.y : 0.0;
    sig.speakerFrame = speaker ? speaker.frame : CGRectZero;
    sig.glyphFrame = rv.glyphView ? rv.glyphView.frame : CGRectZero;
    // convertRect 受祖先 transform 影响，展开动画若只动 transform 也必须重排。
    sig.rootTransform = root.transform;
    sig.overlayTransform = overlay ? overlay.transform : CGAffineTransformIdentity;
    sig.rvTransform = rv.transform;
    sig.priTransform = pri ? pri.transform : CGAffineTransformIdentity;
    sig.speakerTransform = speaker ? speaker.transform : CGAffineTransformIdentity;
    return sig;
}

static BOOL RVHeaderSigEqual(RVHeaderSig a, RVHeaderSig b) {
    return a.valid && b.valid && a.expanded == b.expanded &&
           a.root == b.root && a.rv == b.rv && a.overlay == b.overlay &&
           a.speaker == b.speaker && a.speakerSuper == b.speakerSuper &&
           a.glyphSuper == b.glyphSuper &&
           CGRectEqualToRect(a.rootBounds, b.rootBounds) &&
           CGRectEqualToRect(a.overlayBounds, b.overlayBounds) &&
           CGRectEqualToRect(a.priFrame, b.priFrame) &&
           CGRectEqualToRect(a.rvFrame, b.rvFrame) &&
           CGSizeEqualToSize(a.speakerSize, b.speakerSize) &&
           a.speakerY == b.speakerY &&
           CGRectEqualToRect(a.speakerFrame, b.speakerFrame) &&
           CGRectEqualToRect(a.glyphFrame, b.glyphFrame) &&
           CGAffineTransformEqualToTransform(a.rootTransform, b.rootTransform) &&
           CGAffineTransformEqualToTransform(a.overlayTransform, b.overlayTransform) &&
           CGAffineTransformEqualToTransform(a.rvTransform, b.rvTransform) &&
           CGAffineTransformEqualToTransform(a.priTransform, b.priTransform) &&
           CGAffineTransformEqualToTransform(a.speakerTransform, b.speakerTransform);
}

// 展开态：铃铛挂到外层 overlay 右卡上方顶部，与系统喇叭同一行。
// 真喇叭按非空标签识别并居中到左卡上方；不隐藏空路由占位，避免图标消失。
static void RVLayoutHeader(UIView *root, RingVolumeRingerSliderView *rv) {
    @try {
        if (!rv.glyphView) return;

        UIView *overlay = RVOverlayAncestor(root);
        UIView *bg = RVVolumeBackgroundView(overlay);
        UIView *speaker = RVLastSpeaker;
        if (!speaker) {
            speaker = bg ? RVSpeakerAsset(bg) : nil;
            RVLastSpeaker = speaker;
        }

        BOOL expanded = RVIsExpanded(root);
        MRUContinuousSliderView *pri = expanded ? RVPrimarySlider(root) : nil;
        // 签名里是裸指针只作身份比较；与弱引用缓存对不上说明旧视图已释放，作废签名。
        if (rvHeaderSig.root != RVLastRoot || rvHeaderSig.rv != RVLastRv ||
            rvHeaderSig.speaker != RVLastSpeaker) {
            rvHeaderSig.valid = NO;
        }
        if (RVHeaderSigEqual(rvHeaderSig,
                             RVHeaderSigMake(root, rv, overlay, speaker, pri, expanded))) {
            return;
        }

        // 紧凑态：铃铛收回卡片内；喇叭归还系统原父级，交回系统布局。
        if (!expanded) {
            if (rv.glyphView.superview != rv) [rv addSubview:rv.glyphView];
            if (speaker && speaker.superview == overlay) {
                UIView *orig = objc_getAssociatedObject(speaker, RVOrigSuperKey);
                if (orig) [orig addSubview:speaker];
            }
            rvHeaderSig = RVHeaderSigMake(root, rv, overlay, speaker, pri, expanded);
            return;
        }

        if (!overlay || !pri || !speaker) return;

        CGRect rightRect = [rv convertRect:rv.bounds toView:overlay];
        CGFloat rightCenterX = CGRectGetMidX(rightRect);

        // 左卡（媒体）中心 X：直接用 primary 系统原生帧中心，不按等宽/gap 推算。
        CGRect priAbs = [pri convertRect:pri.bounds toView:overlay];
        CGFloat leftCenterX = CGRectGetMidX(priAbs);

        CGRect spAbs = [speaker convertRect:speaker.bounds toView:overlay];
        // 图标在滑块上方顶部（以前的头部行位置）：Y 取喇叭原头部行中心，
        // X 分别对齐左右滑块中心。喇叭原位置若不在滑块上方则兜底到
        // 滑块顶上方 60pt，保证图标始终在滑块外侧上方、不进滑块内。
        CGFloat sliderTop = MIN(CGRectGetMinY(priAbs), CGRectGetMinY(rightRect));
        CGFloat iconCenterY = CGRectGetMidY(spAbs);
        if (!(iconCenterY < sliderTop - 24.0)) iconCenterY = sliderTop - 60.0;

        // 解除喇叭系统约束，并把它移出 bg/pri 动画子树、挂到 overlay，
        // 脱离展开补位动画的父级坐标系，避免随 primary 从中间滑到左卡。
        RVDetachFromLayout(speaker);
        if (speaker.superview != overlay) {
            if (!objc_getAssociatedObject(speaker, RVOrigSuperKey)) {
                // RETAIN：原父级若被释放，收回时 [orig addSubview:] 会踩野指针。
                objc_setAssociatedObject(speaker, RVOrigSuperKey, speaker.superview, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
            [overlay addSubview:speaker];
        }
        CGRect spTarget = CGRectMake(leftCenterX - spAbs.size.width / 2.0, iconCenterY - spAbs.size.height / 2.0, spAbs.size.width, spAbs.size.height);
        RVSetFrameSnap(speaker, spTarget);

        // 铃铛挂到外层 overlay，右卡上方顶部，与喇叭同一行。
        if (rv.glyphView.superview != overlay) {
            [overlay addSubview:rv.glyphView];
        }
        RVSetFrameSnap(rv.glyphView, CGRectMake(rightCenterX - 18.0, iconCenterY - 18.0, 36.0, 36.0));
        rvHeaderSig = RVHeaderSigMake(root, rv, overlay, speaker, pri, expanded);
    } @catch (...) {
    }
}

static void RVAttachRingerView(id vc) {
    @try {
        // 门禁：只处理音量模块自身的控制器与内容视图。
        if ([vc class] != MRUVolumeVCClass()) return;
        // 模块出现时再补装静音控制钩子（构造函数阶段类可能尚未 realized）。
        RVInstallRingerHooks();

        UIView *root = [(UIViewController *)vc view];
        if (!root) return;
        if ([root class] != MRUVolumeViewClass()) return;

        MRUContinuousSliderView *pri = RVPrimarySlider(root);
        MRUContinuousSliderView *sec = RVSecondarySlider(root);
        RingVolumeRingerSliderView *rv = RVExistingRinger(root);
        BOOL created = NO;
        if (!rv) {
            if (!pri && !sec) return;

            rv = [[RingVolumeRingerSliderView alloc] init];
            created = YES;

            __weak RingVolumeRingerSliderView *weakView = rv;
            rv.onVolumeChange = ^(float value) { RVSetRingerVolume(value); };
            rv.onToggleMute = ^{
                RVToggleMute();
                RVRefreshRinger(weakView);
            };
            rv.onMuteChange = ^(BOOL muted) {
                RVSetMuted(muted);
                RVRefreshRinger(weakView);
            };

            root.clipsToBounds = NO;
            [root addSubview:rv];
        }

        RVLastRv = rv;
        RVLastRoot = root;

        // 本次布局内复用同一组音量/静音读取结果（音量走 0.5s TTL 缓存，不再每帧 XPC）。
        BOOL muted = RVRingerMuted();
        float volume = RVRingerVolume();

        // 挂载签名合并：几何/展开态/音量/静音全未变时整趟跳过（布局回调同帧
        // 重复、或 setNeedsLayout 自激时不再重跑全量布局）。签名按布局落定值
        // 存档，系统把 pri 重新居中后 pri.frame 与存档必不同，下一趟照常纠正。
        static BOOL rvAttachSigValid = NO;
        static __weak UIView *rvAttachSigRoot = nil;
        static __weak RingVolumeRingerSliderView *rvAttachSigRv = nil;
        static CGRect rvAttachSigRootBounds, rvAttachSigPriFrame, rvAttachSigSecFrame;
        static BOOL rvAttachSigExpanded = NO, rvAttachSigMuted = NO;
        static float rvAttachSigVolume = -1.0f;
        BOOL attachExpanded = (RVIsExpanded(root) && pri) ? YES : NO;
        if (!created && rvAttachSigValid && rvAttachSigRoot == root && rvAttachSigRv == rv &&
            CGRectEqualToRect(rvAttachSigRootBounds, root.bounds) &&
            CGRectEqualToRect(rvAttachSigPriFrame, pri ? pri.frame : CGRectZero) &&
            CGRectEqualToRect(rvAttachSigSecFrame, sec ? sec.frame : CGRectZero) &&
            rvAttachSigExpanded == attachExpanded && rvAttachSigMuted == muted &&
            fabsf(volume - rvAttachSigVolume) <= 0.0005f) {
            return;
        }

        RVLayoutRinger(root, rv);
        RVLayoutHeader(root, rv);

        // 状态没变就不回写：setRingerVolume 内部会 setNeedsLayout，逐帧回写等于自造重排循环。
        static BOOL rvHasState = NO;
        static BOOL rvLastMuted = NO;
        static float rvLastVolume = -1.0f;
        if (!rvHasState || created || muted != rvLastMuted || fabsf(volume - rvLastVolume) > 0.0005f) {
            rvHasState = YES;
            rvLastMuted = muted;
            rvLastVolume = volume;
            [rv setRingerVolume:volume muted:muted];
        }

        rvAttachSigValid = YES;
        rvAttachSigRoot = root;
        rvAttachSigRv = rv;
        rvAttachSigRootBounds = root.bounds;
        rvAttachSigPriFrame = pri ? pri.frame : CGRectZero;
        rvAttachSigSecFrame = sec ? sec.frame : CGRectZero;
        rvAttachSigExpanded = attachExpanded;
        rvAttachSigMuted = muted;
        rvAttachSigVolume = volume;

        // 首帧异步再排一次头部：背景视图/喇叭可能在本次布局后才完成约束定位。
        // 本方法挂在 viewDidLayoutSubviews 上，展开动画期间逐帧触发；
        // 只在首次出现或展开/收起切换时补这一次，避免每帧再排一趟全量布局。
        static NSInteger rvLastExpandedFlag = -1;
        static BOOL rvDeferPending = NO;
        NSInteger expandedFlag = attachExpanded ? 1 : 0;
        BOOL needDefer = created || rvLastExpandedFlag != expandedFlag;
        rvLastExpandedFlag = expandedFlag;
        if (needDefer && !rvDeferPending) {
            rvDeferPending = YES;
            dispatch_async(dispatch_get_main_queue(), ^{
                rvDeferPending = NO;
                @try {
                    RingVolumeRingerSliderView *r2 = RVLastRv;
                    UIView *rt2 = RVLastRoot;
                    if (r2 && rt2) {
                        RVLayoutRinger(rt2, r2);
                        RVLayoutHeader(rt2, r2);
                    }
                } @catch (...) {
                }
            });
        }
    } @catch (...) {
    }
}

#pragma mark - Hook 安装

static IMP rv_orig_viewDidLoad = NULL;
static IMP rv_orig_viewDidLayoutSubviews = NULL;
static IMP rv_orig_bgViewDidLayout = NULL;
static IMP rv_orig_bgViewLayout = NULL;

static void rv_viewDidLoad(id self, SEL _cmd) {
    if (rv_orig_viewDidLoad) ((void (*)(id, SEL))rv_orig_viewDidLoad)(self, _cmd);
    RVAttachRingerView(self);
}

static void rv_viewDidLayoutSubviews(id self, SEL _cmd) {
    if (rv_orig_viewDidLayoutSubviews) ((void (*)(id, SEL))rv_orig_viewDidLayoutSubviews)(self, _cmd);
    RVAttachRingerView(self);
}

// 背景视图/控制器自身布局完成后，再次把喇叭压回左卡上方（系统在此之后才定位完）。
static void rv_bg_reapplyHeader(void) {
    @try {
        RingVolumeRingerSliderView *rv = RVLastRv;
        UIView *root = RVLastRoot;
        if (rv && root) RVLayoutHeader(root, rv);
    } @catch (...) {
    }
}

static void rv_bg_viewDidLayoutSubviews(id self, SEL _cmd) {
    if (rv_orig_bgViewDidLayout) ((void (*)(id, SEL))rv_orig_bgViewDidLayout)(self, _cmd);
    rv_bg_reapplyHeader();
}

static void rv_bg_view_layoutSubviews(id self, SEL _cmd) {
    if (rv_orig_bgViewLayout) ((void (*)(id, SEL))rv_orig_bgViewLayout)(self, _cmd);
    rv_bg_reapplyHeader();
}

// 安全 swizzle，返回是否真的装上（调用方只在成功时置已装标志，失败可补装）：
// - 方法是目标类自己的：method_setImplementation 替换，orig 记原实现。
// - 方法继承自父类：只在目标类上 class_addMethod 垫一层，orig 记父类实现
//   供转发；add 失败直接返回 NO，绝不对继承来的 Method 调
//   method_setImplementation——那改的是父类方法表，会污染全体子类。
// - 类上根本没有该方法：返回 NO，等类/方法晚到时补装，不堵死。
// orig 在装 hook 之前先写好，避免 hook 已生效但 orig 还是 NULL 的窗口
// 把原调用吞掉；已装过（当前 IMP 就是 newImp）直接返回 YES 不覆盖 orig，
// 防重复安装把 orig 指回 hook 自身造成递归。
static BOOL RVSwizzle(Class cls, SEL sel, IMP newImp, IMP *origOut) {
    @try {
        if (!cls || !sel || !newImp || !origOut) return NO;
        Method m = class_getInstanceMethod(cls, sel);
        if (!m) return NO;
        IMP orig = method_getImplementation(m);
        if (orig == newImp) return YES;
        BOOL own = NO;
        unsigned int count = 0;
        Method *ownMethods = class_copyMethodList(cls, &count);
        for (unsigned int i = 0; i < count; i++) {
            if (method_getName(ownMethods[i]) == sel) { own = YES; break; }
        }
        free(ownMethods);
        *origOut = orig;
        if (own) {
            method_setImplementation(m, newImp);
            return method_getImplementation(m) == newImp;
        }
        const char *types = method_getTypeEncoding(m);
        if (!types) return NO;
        return class_addMethod(cls, sel, newImp, types);
    } @catch (...) {
        return NO;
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
                rv_rcInitHooked = RVSwizzle(rc, @selector(initWithBannerManager:soundController:), (IMP)rv_rc_init, &rv_orig_rc_init);
            }
            if (!rv_rcPlainHooked) {
                rv_rcPlainHooked = RVSwizzle(rc, @selector(init), (IMP)rv_rc_plainInit, &rv_orig_rc_plainInit);
            }
            if (!rv_rcMuteHooked) {
                rv_rcMuteHooked = RVSwizzle(rc, @selector(setRingerMuted:), (IMP)rv_rc_setMuted, &rv_orig_rc_setMuted);
            }
        }
        Class vc = objc_getClass("SBVolumeControl");
        if (vc && !rv_vcInitHooked) {
            rv_vcInitHooked = RVSwizzle(vc, @selector(initWithHUDController:ringerControl:telephonyManager:conferenceManager:), (IMP)rv_vc_init, &rv_orig_vc_init);
        }
    } @catch (...) {
    }
}

static BOOL rv_mainVCLoadHooked = NO;
static BOOL rv_mainVCLayoutHooked = NO;
static BOOL rv_bgVCHooked = NO;
static BOOL rv_bgViewHooked = NO;

// 幂等补装全部 hook：构造函数阶段 MRUVolumeViewController 等类可能尚未
// realized，旧代码只在构造函数里试一次主 VC、异步补装漏了它，类晚到就
// 永远挂不上铃声卡。现在主 VC/背景/铃声控制统一走这里，失败不置标志，
// 由构造函数后的有限次重试补齐；全装上后重复调用直接跳过。
static BOOL RVInstallAllHooks(void) {
    @try {
        if (!rv_mainVCLoadHooked || !rv_mainVCLayoutHooked) {
            Class volumeVC = objc_getClass("MRUVolumeViewController");
            if (volumeVC) {
                if (!rv_mainVCLoadHooked) {
                    rv_mainVCLoadHooked = RVSwizzle(volumeVC, @selector(viewDidLoad),
                                                    (IMP)rv_viewDidLoad, &rv_orig_viewDidLoad);
                }
                if (!rv_mainVCLayoutHooked) {
                    rv_mainVCLayoutHooked = RVSwizzle(volumeVC, @selector(viewDidLayoutSubviews),
                                                      (IMP)rv_viewDidLayoutSubviews, &rv_orig_viewDidLayoutSubviews);
                }
            }
        }
        if (!rv_bgVCHooked) {
            Class bgVC = objc_getClass("MRUVolumeBackgroundViewController");
            if (bgVC) {
                rv_bgVCHooked = RVSwizzle(bgVC, @selector(viewDidLayoutSubviews),
                                          (IMP)rv_bg_viewDidLayoutSubviews, &rv_orig_bgViewDidLayout);
            }
        }
        if (!rv_bgViewHooked) {
            Class bgView = objc_getClass("MRUVolumeBackgroundView");
            if (bgView) {
                rv_bgViewHooked = RVSwizzle(bgView, @selector(layoutSubviews),
                                            (IMP)rv_bg_view_layoutSubviews, &rv_orig_bgViewLayout);
            }
        }
        RVInstallRingerHooks();
    } @catch (...) {
    }
    return rv_mainVCLoadHooked && rv_mainVCLayoutHooked && rv_bgVCHooked && rv_bgViewHooked &&
           rv_rcInitHooked && rv_rcPlainHooked && rv_rcMuteHooked && rv_vcInitHooked;
}

// 类晚加载时有限次补装（主线程，0.5s 一次、最多 60 次约 30 秒），
// 全装上即停，不常驻轮询。
static void RVRetryInstall(NSInteger attempt) {
    if (RVInstallAllHooks() || attempt >= 60) return;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.5 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ RVRetryInstall(attempt + 1); });
}

__attribute__((constructor)) static void RVInstall(void) {
    if (RVInstallAllHooks()) return;
    dispatch_async(dispatch_get_main_queue(), ^{ RVRetryInstall(0); });
}
