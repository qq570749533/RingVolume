// RingVolume —— 控制中心音量模块追加铃声音量竖向滑条与静音切换
// 目标进程：com.apple.springboard
//
// 纯 libobjc 原生运行时，不链接 CydiaSubstrate / Logos，rootless / roothide 均可加载。
//
// 挂载依据（iOS 16.5 真机 dump，RVDiagnostic2.txt）：
//   MRUVolumeViewController.view -> MRUVolumeView（紧凑 77×170）
//   MRUVolumeView.primarySlider   -> MRUContinuousSliderView（系统媒体音量）
//   MRUVolumeView.secondarySlider -> MRUContinuousSliderView（系统预留的第二条滑条槽位）
//   亮度模块是独立的 CCUIDisplayModuleViewController，不在本插件范围内。
//
// 加固要点：
//   1. 只认 MRUVolumeViewController / MRUVolumeView，其它 VC 一律跳过（避免挂到祖先容器）。
//   2. 安全 swizzle：生命周期方法若由基类继承，先在目标类上 class_addMethod，
//      不改动 UIViewController 基类方法实现（防止 hook 泄漏到所有控制器）。
//   3. 去重以视图自身为准：root.subviews 内已有本类实例就复用，不再新增。
//   4. 布局走 Auto Layout，对齐系统 secondary 滑条槽位；缺失时退回 primary 右侧。
//   5. 所有私有类 / KVC / UI 调用 @try/@catch 兜底，异常不逃逸进 hook 生命周期。

#import "RingVolumePrivate.h"
#import "RingVolumeRingerSliderView.h"
#import <objc/runtime.h>

#pragma mark - 常量

static NSString *const RVRingerCategory = @"RingerVolume";
static NSString *const RVPrefsSuite = @"com.fan.ring";
static const CGFloat RVSliderGap = 28.7;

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

static SBRingerControl *RVRingerControl(void) {
    @try {
        Class rcCls = objc_getClass("SBRingerControl");
        if (rcCls && [rcCls respondsToSelector:@selector(sharedInstance)]) {
            id rc = [rcCls sharedInstance];
            if (rc) return (SBRingerControl *)rc;
        }
        Class vcCls = objc_getClass("SBVolumeControl");
        if (!vcCls || ![vcCls respondsToSelector:@selector(sharedInstance)]) return nil;
        id vc = [vcCls sharedInstance];
        if (!vc) return nil;
        id rc = [vc valueForKey:@"ringerControl"];
        return (SBRingerControl *)rc;
    } @catch (...) {
        return nil;
    }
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
        if (![rc respondsToSelector:@selector(isRingerMuted)]) return NO;
        return [rc isRingerMuted];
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
        } else if ([rc respondsToSelector:@selector(setRingerMuted:)]) {
            [rc setRingerMuted:!RVRingerMuted()];
        }
    } @catch (...) {
    }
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

// 取系统预留的 secondary 滑条；缺失时退回 primary。
static MRUContinuousSliderView *RVAnchorSlider(UIView *root) {
    @try {
        MRUVolumeView *mv = (MRUVolumeView *)root;
        if ([mv respondsToSelector:@selector(secondarySlider)]) {
            id sec = [mv secondarySlider];
            if (sec) return (MRUContinuousSliderView *)sec;
        }
        if ([mv respondsToSelector:@selector(primarySlider)]) {
            id pri = [mv primarySlider];
            if (pri) return (MRUContinuousSliderView *)pri;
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

static void RVLayoutRinger(UIView *root, RingVolumeRingerSliderView *rv) {
    @try {
        MRUContinuousSliderView *anchor = RVAnchorSlider(root);
        if (!anchor) return;

        // 先清掉旧的手动 frame 约束，改用 Auto Layout。
        rv.translatesAutoresizingMaskIntoConstraints = NO;
        [NSLayoutConstraint deactivateConstraints:rv.constraints];

        NSMutableArray<NSLayoutConstraint *> *cs = [NSMutableArray array];
        [cs addObject:[rv.topAnchor constraintEqualToAnchor:anchor.topAnchor]];
        [cs addObject:[rv.bottomAnchor constraintEqualToAnchor:anchor.bottomAnchor]];
        [cs addObject:[rv.widthAnchor constraintEqualToAnchor:anchor.widthAnchor]];

        if (anchor == RVPrimarySlider(root)) {
            // 没有 secondary 槽位时，排在 primary 右侧。
            [cs addObject:[rv.leadingAnchor constraintEqualToAnchor:anchor.trailingAnchor constant:RVSliderGap]];
        } else {
            // 对齐系统 secondary 槽位。
            [cs addObject:[rv.leadingAnchor constraintEqualToAnchor:anchor.leadingAnchor]];
        }
        [NSLayoutConstraint activateConstraints:cs];
    } @catch (...) {
    }
}

static void RVAttachRingerView(id vc) {
    @try {
        // 门禁：只处理音量模块自身的控制器与内容视图。
        if (![NSStringFromClass([vc class]) isEqualToString:@"MRUVolumeViewController"]) return;
        UIView *root = [(UIViewController *)vc view];
        if (!root) return;
        if (![NSStringFromClass(root.class) isEqualToString:@"MRUVolumeView"]) return;

        RingVolumeRingerSliderView *rv = RVExistingRinger(root);
        if (!rv) {
            MRUContinuousSliderView *anchor = RVAnchorSlider(root);
            if (!anchor) return;

            rv = [[RingVolumeRingerSliderView alloc] init];

            __weak RingVolumeRingerSliderView *weakView = rv;
            rv.onVolumeChange = ^(float value) { RVSetRingerVolume(value); };
            rv.onToggleMute = ^{
                RVToggleMute();
                RingVolumeRingerSliderView *view = weakView;
                if (view) [view setRingerVolume:RVRingerVolume() muted:RVRingerMuted()];
            };

            [rv setRingerVolume:RVRingerVolume() muted:RVRingerMuted()];
            root.clipsToBounds = NO;
            [root addSubview:rv];
        }

        RVLayoutRinger(root, rv);
        [rv setRingerVolume:RVRingerVolume() muted:RVRingerMuted()];
    } @catch (...) {
    }
}

#pragma mark - Hook 安装

static IMP rv_orig_viewDidLoad = NULL;
static IMP rv_orig_viewDidLayoutSubviews = NULL;

static void rv_viewDidLoad(id self, SEL _cmd) {
    if (rv_orig_viewDidLoad) ((void (*)(id, SEL))rv_orig_viewDidLoad)(self, _cmd);
    RVAttachRingerView(self);
}

static void rv_viewDidLayoutSubviews(id self, SEL _cmd) {
    if (rv_orig_viewDidLayoutSubviews) ((void (*)(id, SEL))rv_orig_viewDidLayoutSubviews)(self, _cmd);
    RVAttachRingerView(self);
}

// 安全 swizzle：若方法定义在目标类上，直接替换实现；
// 若为继承自基类的方法，则在目标类上新增实现，避免改动基类方法表。
static void RVSwizzle(Class cls, SEL sel, IMP newImp, IMP *origOut) {
    @try {
        Method m = class_getInstanceMethod(cls, sel);
        if (!m) return;
        Class defClass = method_getClass(m);
        if (defClass != cls) {
            const char *types = method_getTypeEncoding(m);
            *origOut = method_getImplementation(m);
            class_addMethod(cls, sel, newImp, types);
        } else {
            *origOut = method_getImplementation(m);
            method_setImplementation(m, newImp);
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
    } @catch (...) {
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            NSUserDefaults *marker = [[NSUserDefaults alloc] initWithSuiteName:RVPrefsSuite];
            [marker setObject:[NSDate date] forKey:@"loadedAt"];
            [marker setObject:@"1.2.0" forKey:@"version"];
            [marker synchronize];
        } @catch (...) {
        }
    });
}
