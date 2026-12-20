// RingVolume —— 控制中心音量模块追加铃声音量滑条与静音切换
// 目标进程：com.apple.springboard
//
// 纯 libobjc 原生运行时，不链接 CydiaSubstrate / Logos，rootless / roothide 均可加载。
// 音量走 AVSystemController（RingerVolume 类别），静音走 SBRingerControl；
// 挂载到 MediaControls MRUVolumeViewController 的现有音量视图下方。

#import "RingVolumePrivate.h"
#import "RingVolumeRingerSliderView.h"
#import <objc/runtime.h>

#pragma mark - 常量

static NSString *const RVRingerCategory = @"RingerVolume";
static NSString *const RVPrefsSuite = @"com.fan.ring";

#pragma mark - 模型层

static AVSystemController *RVAVSystemController(void) {
    Class cls = objc_getClass("AVSystemController");
    if (!cls) return nil;
    return [cls sharedAVSystemController];
}

static SBRingerControl *RVRingerControl(void) {
    Class vcCls = objc_getClass("SBVolumeControl");
    if (!vcCls) return nil;
    SBVolumeControl *vc = [vcCls sharedInstance];
    if (!vc) return nil;
    return (SBRingerControl *)[vc valueForKey:@"ringerControl"];
}

static float RVRingerVolume(void) {
    AVSystemController *avsc = RVAVSystemController();
    if (!avsc) return 0.0;
    float volume = 0.0;
    [avsc getVolume:&volume forCategory:RVRingerCategory];
    return volume;
}

static void RVSetRingerVolume(float volume) {
    AVSystemController *avsc = RVAVSystemController();
    if (!avsc) return;
    [avsc setVolumeTo:volume forCategory:RVRingerCategory];
}

static BOOL RVRingerMuted(void) {
    SBRingerControl *rc = RVRingerControl();
    return rc.ringerMuted;
}

static void RVToggleMute(void) {
    SBRingerControl *rc = RVRingerControl();
    if (rc && [rc respondsToSelector:@selector(toggleRingerMute)]) {
        [rc toggleRingerMute];
    }
}

#pragma mark - 视图查找

static UIView *RVFindSystemSlider(UIView *root) {
    if (!root) return nil;
    const char *sysSliderName = "MRUContinuousSliderView";
    if (strcmp(class_getName(root.class), sysSliderName) == 0) return root;
    if ([root isKindOfClass:[UISlider class]]) return root;
    for (UIView *sub in root.subviews) {
        UIView *hit = RVFindSystemSlider(sub);
        if (hit) return hit;
    }
    return nil;
}

#pragma mark - 挂载与布局

static char kRVSliderViewKey;

static RingVolumeRingerSliderView *RVAttachedSlider(id vc) {
    return objc_getAssociatedObject(vc, &kRVSliderViewKey);
}

static void RVAttachRingerView(id vc) {
    RingVolumeRingerSliderView *existing = RVAttachedSlider(vc);
    if (existing) return;

    UIView *rootView = [(UIViewController *)vc view];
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
}

#pragma mark - Hook 安装

static IMP rv_orig_viewDidLoad;
static IMP rv_orig_viewDidLayoutSubviews;

static void rv_viewDidLoad(id self, SEL _cmd) {
    ((void (*)(id, SEL))rv_orig_viewDidLoad)(self, _cmd);
    RVAttachRingerView(self);
}

static void rv_viewDidLayoutSubviews(id self, SEL _cmd) {
    ((void (*)(id, SEL))rv_orig_viewDidLayoutSubviews)(self, _cmd);
    // viewDidLoad 时系统滑条视图可能尚未建好，这里补一次挂载；已挂载则跳过。
    RVAttachRingerView(self);
}

static void RVSwizzleInstance(Class cls, SEL sel, IMP newImp, IMP *origOut) {
    Method m = class_getInstanceMethod(cls, sel);
    if (!m) return;
    if (origOut) *origOut = method_getImplementation(m);
    method_setImplementation(m, newImp);
}

__attribute__((constructor)) static void RVInstall(void) {
    Class volumeVC = objc_getClass("MRUVolumeViewController");
    if (volumeVC) {
        RVSwizzleInstance(volumeVC, @selector(viewDidLoad),
                          (IMP)rv_viewDidLoad, &rv_orig_viewDidLoad);
        RVSwizzleInstance(volumeVC, @selector(viewDidLayoutSubviews),
                          (IMP)rv_viewDidLayoutSubviews, &rv_orig_viewDidLayoutSubviews);
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        NSUserDefaults *marker = [[NSUserDefaults alloc] initWithSuiteName:RVPrefsSuite];
        [marker setObject:[NSDate date] forKey:@"loadedAt"];
        [marker setObject:@"1.0.0" forKey:@"version"];
        [marker synchronize];
    });
}
