// RingVolume —— 控制中心音量模块追加铃声音量滑条与静音切换
// 目标进程：com.apple.springboard
//
// 纯 libobjc 原生运行时，不链接 CydiaSubstrate / Logos，rootless / roothide 均可加载。
// 音量走 AVSystemController（RingerVolume 类别），静音走 SBRingerControl；
// 挂载到 MediaControls MRUVolumeViewController 的现有音量视图下方。
//
// 所有私有类/KVC/UI 调用均以 @try/@catch + respondsToSelector 兜底，
// 任何异常都不允许逃逸到被 hook 的生命周期，避免 SpringBoard 崩溃陷入 respring 转圈。

#import "RingVolumePrivate.h"
#import "RingVolumeRingerSliderView.h"
#import <objc/runtime.h>

#pragma mark - 常量

static NSString *const RVRingerCategory = @"RingerVolume";
static NSString *const RVPrefsSuite = @"com.fan.ring";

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
        // 路径一：SBRingerControl 直接取共享实例。
        Class rcCls = objc_getClass("SBRingerControl");
        if (rcCls && [rcCls respondsToSelector:@selector(sharedInstance)]) {
            id rc = [rcCls sharedInstance];
            if (rc) return (SBRingerControl *)rc;
        }
        // 路径二：SBVolumeControl 内部持有 ringerControl（KVC 兜底）。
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
        // 忽略，不影响主流程。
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
        // 忽略。
    }
}

#pragma mark - 视图查找

static UIView *RVFindSystemSlider(UIView *root) {
    if (!root) return nil;
    @try {
        const char *sysSliderName = "MRUContinuousSliderView";
        if (strcmp(class_getName(root.class), sysSliderName) == 0) return root;
        if ([root isKindOfClass:[UISlider class]]) return root;
        for (UIView *sub in root.subviews) {
            UIView *hit = RVFindSystemSlider(sub);
            if (hit) return hit;
        }
    } @catch (...) {
        return nil;
    }
    return nil;
}

#pragma mark - 挂载与布局

static char kRVSliderViewKey;

static RingVolumeRingerSliderView *RVAttachedSlider(id vc) {
    return objc_getAssociatedObject(vc, &kRVSliderViewKey);
}

static void RVAttachRingerView(id vc) {
    @try {
        RingVolumeRingerSliderView *existing = RVAttachedSlider(vc);
        if (existing) return;

        UIView *rootView = [(UIViewController *)vc view];
        if (!rootView) return;
        UIView *systemSlider = RVFindSystemSlider(rootView);
        if (!systemSlider) return;

        RingVolumeRingerSliderView *sliderView = [[RingVolumeRingerSliderView alloc] init];
        sliderView.translatesAutoresizingMaskIntoConstraints = NO;

        __weak RingVolumeRingerSliderView *weakView = sliderView;
        sliderView.onVolumeChange = ^(float value) {
            RVSetRingerVolume(value);
        };
        sliderView.onToggleMute = ^{
            RVToggleMute();
            RingVolumeRingerSliderView *view = weakView;
            if (view) [view setRingerVolume:RVRingerVolume() muted:RVRingerMuted()];
        };

        [sliderView setRingerVolume:RVRingerVolume() muted:RVRingerMuted()];

        UIView *parent = systemSlider.superview ?: rootView;
        [parent addSubview:sliderView];

        [NSLayoutConstraint activateConstraints:@[
            [sliderView.topAnchor constraintEqualToAnchor:systemSlider.bottomAnchor constant:8.0],
            [sliderView.leadingAnchor constraintEqualToAnchor:systemSlider.leadingAnchor],
            [sliderView.trailingAnchor constraintEqualToAnchor:systemSlider.trailingAnchor],
            [sliderView.heightAnchor constraintEqualToConstant:32.0],
        ]];

        objc_setAssociatedObject(vc, &kRVSliderViewKey, sliderView, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } @catch (...) {
        // 挂载失败不得影响系统控制中心，直接放弃本次挂载。
    }
}

#pragma mark - Hook 安装

static IMP rv_orig_viewDidLoad;
static IMP rv_orig_viewDidLayoutSubviews;

static void rv_viewDidLoad(id self, SEL _cmd) {
    if (rv_orig_viewDidLoad) {
        ((void (*)(id, SEL))rv_orig_viewDidLoad)(self, _cmd);
    }
    RVAttachRingerView(self);
}

static void rv_viewDidLayoutSubviews(id self, SEL _cmd) {
    if (rv_orig_viewDidLayoutSubviews) {
        ((void (*)(id, SEL))rv_orig_viewDidLayoutSubviews)(self, _cmd);
    }
    // viewDidLoad 时系统滑条视图可能尚未建好，这里补一次挂载；已挂载则跳过。
    RVAttachRingerView(self);
}

static void RVSwizzleInstance(Class cls, SEL sel, IMP newImp, IMP *origOut) {
    @try {
        Method m = class_getInstanceMethod(cls, sel);
        if (!m) return;
        if (origOut) *origOut = method_getImplementation(m);
        method_setImplementation(m, newImp);
    } @catch (...) {
        // 不替换即保持原实现。
    }
}

__attribute__((constructor)) static void RVInstall(void) {
    @try {
        Class volumeVC = objc_getClass("MRUVolumeViewController");
        if (volumeVC) {
            RVSwizzleInstance(volumeVC, @selector(viewDidLoad),
                              (IMP)rv_viewDidLoad, &rv_orig_viewDidLoad);
            RVSwizzleInstance(volumeVC, @selector(viewDidLayoutSubviews),
                              (IMP)rv_viewDidLayoutSubviews, &rv_orig_viewDidLayoutSubviews);
        }
    } @catch (...) {
        // 安装失败保持系统原样。
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            NSUserDefaults *marker = [[NSUserDefaults alloc] initWithSuiteName:RVPrefsSuite];
            [marker setObject:[NSDate date] forKey:@"loadedAt"];
            [marker setObject:@"1.0.1" forKey:@"version"];
            [marker synchronize];
        } @catch (...) {
            // 忽略。
        }
    });
}
