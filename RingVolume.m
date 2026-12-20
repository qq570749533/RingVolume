// RingVolume —— 控制中心音量模块追加铃声音量竖向滑条与静音切换
// 目标进程：com.apple.springboard
//
// 纯 libobjc 原生运行时，不链接 CydiaSubstrate / Logos，rootless / roothide 均可加载。
// 挂载点（依据 iOS 16.5 真机视图层级 dump）：
//   MRUVolumeViewController.view -> MRUVolumeView
//   MRUVolumeView.primarySlider  -> MRUContinuousSliderView（系统媒体音量滑条）
//   在其右侧并排插入一条自绘铃声竖向滑条。
// 音量走 AVSystemController（RingerVolume 类别），静音走 SBRingerControl。
// 所有私有类/KVC/UI 调用均 @try/@catch 兜底，异常不逃逸到 hook 生命周期。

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

#pragma mark - 视图查找

static UIView *RVFindPrimarySlider(UIView *root) {
    if (!root) return nil;
    @try {
        if (strcmp(class_getName(root.class), "MRUContinuousSliderView") == 0) return root;
        for (UIView *sub in root.subviews) {
            UIView *hit = RVFindPrimarySlider(sub);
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

static MRUContinuousSliderView *RVPrimarySlider(UIView *root) {
    @try {
        MRUVolumeView *mv = (MRUVolumeView *)root;
        if ([mv respondsToSelector:@selector(primarySlider)]) {
            MRUContinuousSliderView *ps = [mv primarySlider];
            if (ps) return ps;
        }
    } @catch (...) {
    }
    return (MRUContinuousSliderView *)RVFindPrimarySlider(root);
}

static void RVLayoutRingerView(UIView *root, RingVolumeRingerSliderView *rv) {
    @try {
        MRUContinuousSliderView *primary = RVPrimarySlider(root);
        if (!primary) return;
        CGRect pf = primary.frame;
        rv.frame = CGRectMake(pf.origin.x + pf.size.width + RVSliderGap,
                              pf.origin.y, pf.size.width, pf.size.height);
    } @catch (...) {
    }
}

static void RVAttachRingerView(id vc) {
    @try {
        RingVolumeRingerSliderView *existing = RVAttachedSlider(vc);
        UIView *root = [(UIViewController *)vc view];
        if (!root) return;

        if (existing) {
            RVLayoutRingerView(root, existing);
            return;
        }
        if (!RVPrimarySlider(root)) return;

        RingVolumeRingerSliderView *rv = [[RingVolumeRingerSliderView alloc] init];
        rv.translatesAutoresizingMaskIntoConstraints = YES;

        __weak RingVolumeRingerSliderView *weakView = rv;
        rv.onVolumeChange = ^(float value) {
            RVSetRingerVolume(value);
        };
        rv.onToggleMute = ^{
            RVToggleMute();
            RingVolumeRingerSliderView *view = weakView;
            if (view) [view setRingerVolume:RVRingerVolume() muted:RVRingerMuted()];
        };

        [rv setRingerVolume:RVRingerVolume() muted:RVRingerMuted()];
        [root addSubview:rv];
        RVLayoutRingerView(root, rv);

        objc_setAssociatedObject(vc, &kRVSliderViewKey, rv, OBJC_ASSOCIATION_RETAIN_NONATOMIC);
    } @catch (...) {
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
    RVAttachRingerView(self);
}

static void RVSwizzleInstance(Class cls, SEL sel, IMP newImp, IMP *origOut) {
    @try {
        Method m = class_getInstanceMethod(cls, sel);
        if (!m) return;
        if (origOut) *origOut = method_getImplementation(m);
        method_setImplementation(m, newImp);
    } @catch (...) {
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
    }

    dispatch_async(dispatch_get_main_queue(), ^{
        @try {
            NSUserDefaults *marker = [[NSUserDefaults alloc] initWithSuiteName:RVPrefsSuite];
            [marker setObject:[NSDate date] forKey:@"loadedAt"];
            [marker setObject:@"1.1.0" forKey:@"version"];
            [marker synchronize];
        } @catch (...) {
        }
    });
}
