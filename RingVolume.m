// RingVolume —— 控制中心音量模块追加铃声音量竖向滑条与静音切换
// 目标进程：com.apple.springboard
//
// 纯 libobjc 原生运行时，不链接 CydiaSubstrate / Logos，rootless / roothide 均可加载。
//
// 挂载依据（iOS 16.5 真机 dump，RVDiagnostic2.txt）：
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
static NSString *const RVPrefsSuite = @"com.fan.ring";
// 经 SBRingerControl / SBVolumeControl 初始化钩子捕获的铃声控制实例（弱引用）。
static __weak SBRingerControl *RVCapturedRinger = nil;
// 最近一次挂载的铃声滑条与其内容视图，供背景布局回调再次重排头部。
static __weak RingVolumeRingerSliderView *RVLastRv = nil;
static __weak UIView *RVLastRoot = nil;
static const CGFloat RVExpandedGap = 20.0;

static MRUContinuousSliderView *RVSecondarySlider(UIView *root);
static MRUContinuousSliderView *RVPrimarySlider(UIView *root);
static void RVInstallRingerHooks(void);
static void RVPinSlot(UIView *v, UIView *root, CGRect slot);
static void RVUnpinSlot(UIView *v);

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
        rv.cornerRadius = radius;

        BOOL expanded = RVIsExpanded(root) && pri;
        if (!expanded) {
            // 紧凑态：撤销我方约束、恢复系统原生布局，铃声卡隐藏。
            RVUnpinSlot(pri);
            RVUnpinSlot(rv);
            rv.hidden = YES;
            return;
        }
        rv.hidden = NO;

        // 展开态：两条等宽卡片在容器内居中并排。用 Auto Layout 约束钉到左右槽位，
        // 由系统自身布局/展开动画顺着约束走到最终位置，避免每趟手写 frame 与系统拉扯。
        CGFloat rootW = root.bounds.size.width;
        CGFloat cardW = pri.frame.size.width;
        if (cardW < 100.0) cardW = 150.0;
        CGFloat cardH = pri.frame.size.height;
        if (cardH < 100.0) cardH = 400.0;
        CGFloat cardY = pri.frame.origin.y;
        CGFloat gap = RVExpandedGap;
        CGFloat leftInset = MAX(0.0, (rootW - 2.0 * cardW - gap) / 2.0);

        CGRect priTarget = CGRectMake(leftInset, cardY, cardW, cardH);
        RVPinSlot(pri, root, priTarget);
        // 隐藏系统自带的第二条滑条，避免与铃声卡片重叠显示。
        if (sec) sec.hidden = YES;
        CGRect target = CGRectMake(leftInset + cardW + gap, cardY, cardW, cardH);
        RVPinSlot(rv, root, target);
    } @catch (...) {
    }
}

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

// 取系统预留的第二条滑条 secondary；缺失/零尺寸时取媒体条 primary。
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

// 我方为槽位装的约束（leading/width/height/centerY），收起态撤销。
static const void *RVSlotConstraintsKey = &RVSlotConstraintsKey;
// 收起态需要恢复的系统原约束（钉住时留存）。
static const void *RVSystemConstraintsKey = &RVSystemConstraintsKey;

// 撤销我方槽位约束，恢复系统原约束与 autoresizing，让系统原生布局在收起态继续接管。
static void RVUnpinSlot(UIView *v) {
    @try {
        if (!v) return;
        NSArray *ours = objc_getAssociatedObject(v, RVSlotConstraintsKey);
        if (ours) [NSLayoutConstraint deactivateConstraints:ours];
        NSArray *sys = objc_getAssociatedObject(v, RVSystemConstraintsKey);
        if (sys) [NSLayoutConstraint activateConstraints:sys];
        objc_setAssociatedObject(v, RVSlotConstraintsKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        objc_setAssociatedObject(v, RVSystemConstraintsKey, nil, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
        v.translatesAutoresizingMaskIntoConstraints = YES;
    } @catch (...) {
    }
}

// 在 root 内把 v 钉到 slot 矩形（约束定位，替代每趟手写 frame）。
// 幂等：先撤上一轮我方约束；首次钉住前留存并暂停系统既有约束，避免与我们的 leading/width 冲突。
static void RVPinSlot(UIView *v, UIView *root, CGRect slot) {
    @try {
        if (!v || !root) return;

        NSArray *oldOurs = objc_getAssociatedObject(v, RVSlotConstraintsKey);
        if (oldOurs) [NSLayoutConstraint deactivateConstraints:oldOurs];

        NSArray *sys = objc_getAssociatedObject(v, RVSystemConstraintsKey);
        if (!sys) {
            NSMutableArray *collect = [NSMutableArray array];
            UIView *ancestor = v;
            while (ancestor) {
                for (NSLayoutConstraint *c in ancestor.constraints) {
                    if (c.firstItem == (id)v || c.secondItem == (id)v) [collect addObject:c];
                }
                ancestor = ancestor.superview;
            }
            sys = collect;
            if (sys.count > 0) {
                [NSLayoutConstraint deactivateConstraints:sys];
                objc_setAssociatedObject(v, RVSystemConstraintsKey, sys, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
            }
        } else {
            [NSLayoutConstraint deactivateConstraints:sys];
        }

        v.translatesAutoresizingMaskIntoConstraints = NO;
        NSMutableArray *ours = [NSMutableArray array];
        [ours addObject:[NSLayoutConstraint constraintWithItem:v attribute:NSLayoutAttributeLeading relatedBy:NSLayoutRelationEqual toItem:root attribute:NSLayoutAttributeLeading multiplier:1.0 constant:slot.origin.x]];
        [ours addObject:[NSLayoutConstraint constraintWithItem:v attribute:NSLayoutAttributeCenterY relatedBy:NSLayoutRelationEqual toItem:root attribute:NSLayoutAttributeCenterY multiplier:1.0 constant:0]];
        [ours addObject:[NSLayoutConstraint constraintWithItem:v attribute:NSLayoutAttributeWidth relatedBy:NSLayoutRelationEqual toItem:nil attribute:NSLayoutAttributeNotAnAttribute multiplier:1.0 constant:slot.size.width]];
        [ours addObject:[NSLayoutConstraint constraintWithItem:v attribute:NSLayoutAttributeHeight relatedBy:NSLayoutRelationEqual toItem:nil attribute:NSLayoutAttributeNotAnAttribute multiplier:1.0 constant:slot.size.height]];
        [NSLayoutConstraint activateConstraints:ours];
        objc_setAssociatedObject(v, RVSlotConstraintsKey, ours, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } @catch (...) {
    }
}

// 解除视图在自身及整条祖先链上的 Auto Layout 约束，改由 frame 定位，避免系统布局回弹。
// 系统约束可能装在非父视图的祖先上，逐级向上遍历引用该视图的约束；解绑一次即可，
// 后续布局由 frame 写入接管，无需每帧重复遍历约束。
static const void *RVDetachedLayoutKey = &RVDetachedLayoutKey;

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

// 展开态：铃铛挂到外层 overlay 右卡上方，与系统喇叭同一行。
// 真喇叭按非空标签识别并居中到左卡上方；不隐藏空路由占位，避免图标消失。
static void RVLayoutHeader(UIView *root, RingVolumeRingerSliderView *rv) {
    @try {
        if (!rv.glyphView) return;

        // 紧凑态：铃铛收回卡片内。
        if (!RVIsExpanded(root)) {
            if (rv.glyphView.superview != rv) [rv addSubview:rv.glyphView];
            return;
        }

        UIView *overlay = RVOverlayAncestor(root);
        if (!overlay) return;

        MRUContinuousSliderView *pri = RVPrimarySlider(root);
        if (!pri) return;

        CGRect rightRect = [rv convertRect:rv.bounds toView:overlay];
        CGFloat rightCenterX = CGRectGetMidX(rightRect);

        // 左卡（媒体）中心 X，用于把喇叭居中到左卡上方。
        CGRect priAbs = [pri convertRect:pri.bounds toView:overlay];
        CGFloat leftCenterX = CGRectGetMidX(priAbs);

        // 取系统喇叭行的垂直中心作为铃铛对齐参考。
        CGFloat iconCenterY = 165.0;
        UIView *bg = RVFindView(overlay, @"MRUVolumeBackgroundView");
        UIView *speaker = RVSpeakerAsset(bg);
        if (speaker) {
            CGRect spAbs = [speaker convertRect:speaker.bounds toView:overlay];
            iconCenterY = CGRectGetMidY(spAbs);

            // 解除真喇叭的系统约束、交由 frame 定位；不隐藏任何空路由。
            RVDetachFromLayout(speaker);
            CGPoint target = [overlay convertPoint:CGPointMake(leftCenterX, 0) toView:bg];
            CGRect sf = speaker.frame;
            sf.origin.x = target.x - sf.size.width / 2.0;
            speaker.frame = sf;
        }

        // 铃铛挂到外层 overlay，右卡上方，与喇叭同一行。
        if (rv.glyphView.superview != overlay) {
            [overlay addSubview:rv.glyphView];
        }
        rv.glyphView.frame = CGRectMake(rightCenterX - 18.0, iconCenterY - 18.0, 36.0, 36.0);
    } @catch (...) {
    }
}

static void RVAttachRingerView(id vc) {
    @try {
        // 门禁：只处理音量模块自身的控制器与内容视图。
        if (![NSStringFromClass([vc class]) isEqualToString:@"MRUVolumeViewController"]) return;
        // 模块出现时再补装静音控制钩子（构造函数阶段类可能尚未 realized）。
        RVInstallRingerHooks();

        UIView *root = [(UIViewController *)vc view];
        if (!root) return;
        if (![NSStringFromClass(root.class) isEqualToString:@"MRUVolumeView"]) return;

        MRUContinuousSliderView *pri = RVPrimarySlider(root);
        MRUContinuousSliderView *sec = RVSecondarySlider(root);
        RingVolumeRingerSliderView *rv = RVExistingRinger(root);
        if (!rv) {
            if (!pri && !sec) return;

            rv = [[RingVolumeRingerSliderView alloc] init];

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

        // 本次布局内复用同一组音量/静音读取结果，避免每趟重复解析控制实例与 getter。
        BOOL muted = RVRingerMuted();
        float volume = RVRingerVolume();

        RVLayoutRinger(root, rv);
        if (pri) [rv copyBorderFrom:pri];
        RVLayoutHeader(root, rv);
        [rv setRingerVolume:volume muted:muted];

        // 首帧异步再排一次头部：背景视图/喇叭可能在本次布局后才完成约束定位。
        dispatch_async(dispatch_get_main_queue(), ^{
            @try {
                RingVolumeRingerSliderView *r2 = RVLastRv;
                UIView *rt2 = RVLastRoot;
                if (r2 && rt2) {
                    RVLayoutRinger(rt2, r2);
                    RVLayoutHeader(rt2, r2);
                    [r2 setRingerVolume:RVRingerVolume() muted:RVRingerMuted()];
                }
            } @catch (...) {
            }
        });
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
            [marker setObject:@"1.4.7" forKey:@"version"];
            [marker synchronize];
        } @catch (...) {
        }
    });
}
