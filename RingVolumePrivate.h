// RingVolumePrivate.h —— 仅声明用到的系统私有接口，编译期不依赖私有头文件。
// 运行时按类名解析；类/选择器缺失时调用方用 respondsToSelector + @try 兜底。
// 接口依据 iOS 16.5 真机视图层级 dump：
//   MRUVolumeViewController.view -> MRUVolumeView
//   MRUVolumeView.primarySlider / secondarySlider -> MRUContinuousSliderView
//   MRUContinuousSliderView -> CCUIContinuousSliderView -> CCUIBaseSliderView

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Celestial 音量控制器：媒体 / 铃声分类别读写音量。
@interface AVSystemController : NSObject
+ (instancetype)sharedAVSystemController;
- (BOOL)getVolume:(float *)volume forCategory:(NSString *)category;
- (BOOL)setVolumeTo:(float)volume forCategory:(NSString *)category;
@end

// SpringBoard 音量控制持有者，内部持有 SBRingerControl（ivar _ringerControl）。
@interface SBVolumeControl : NSObject
+ (instancetype)sharedInstance;
- (id)ringerControl;
@end

// 铃声静音控制。
@interface SBRingerControl : NSObject
+ (instancetype)sharedInstance;
@property (nonatomic, readonly) BOOL ringerMuted;
@property (nonatomic, readonly) BOOL isMuted;
- (BOOL)isRingerMuted;
- (void)toggleRingerMute;
- (void)setRingerMuted:(BOOL)muted;
@end

// 控制中心静音开关控制器（含状态对象，兜底取静音态）。
@interface SBControlCenterRingerSwitchController : NSObject
+ (instancetype)sharedInstance;
@end

// 系统声音控制器（兜底遍历对象 ivar 找铃声控制）。
@interface SBSoundController : NSObject
+ (instancetype)sharedInstance;
@end

// 滑条基类：value 为 0..1。
@interface CCUIBaseSliderView : UIControl
@property (nonatomic, assign) float value;
- (void)setGlyphPackageDescription:(NSString *)description;
- (void)setGlyphState:(id)state;
@end

@interface MRUContinuousSliderView : CCUIBaseSliderView
@property (nonatomic, assign) CGFloat continuousSliderCornerRadius;
- (void)setImageSymbolConfiguration:(id)configuration;
@end

// 控制中心音量模块的内容视图。
@interface MRUVolumeView : UIView
@property (nonatomic, readonly) MRUContinuousSliderView *primarySlider;
@property (nonatomic, readonly) MRUContinuousSliderView *secondarySlider;
@property (nonatomic, readonly) BOOL isExpanded;
@property (nonatomic, readonly) BOOL showSecondarySlider;
- (void)setShowSecondarySlider:(BOOL)show;
- (void)setSecondaryInteractionEnabled:(BOOL)enabled;
@end

// MediaControls 音量模块控制器（16.5 内部类，按名解析）。
@interface MRUVolumeViewController : UIViewController
- (void)secondarySliderValueDidChange:(id)sender;
- (void)primarySliderValueDidChange:(id)sender;
- (void)setSecondaryInteractionEnabled:(BOOL)enabled;
- (void)setPrimaryInteractionEnabled:(BOOL)enabled;
@end

NS_ASSUME_NONNULL_END
