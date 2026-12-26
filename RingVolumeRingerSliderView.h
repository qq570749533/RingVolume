// RingVolumeRingerSliderView —— 铃声音量竖向滑条：圆角轨道 + 底部填充 + 铃铛图标 + 百分比。

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface RingVolumeRingerSliderView : UIView

/// 滑条拖动到新值（0..1）。
@property (nonatomic, copy, nullable) void (^onVolumeChange)(float value);
/// 点按铃铛切换静音。
@property (nonatomic, copy, nullable) void (^onToggleMute)(void);
/// 滑条到 0% / 离开 0% 时联动静音状态（YES=静音，NO=响铃）。
@property (nonatomic, copy, nullable) void (^onMuteChange)(BOOL muted);

/// 当前铃声值（0..1）。
@property (nonatomic, assign) float ringerValue;

/// 卡片圆角（0 时按短边比例自动取）。
@property (nonatomic, assign) CGFloat cornerRadius;

/// 铃铛图标（供主插件挂到外层头部行对齐媒体图标）。
@property (nonatomic, readonly) UIImageView *glyphView;

- (void)setRingerVolume:(float)volume muted:(BOOL)muted;

// 从系统媒体卡背景拷贝描边，保持两边边框一致。
- (void)copyBorderFrom:(UIView *)source;

/// 背景改用系统原生材质：从 source 子树里克隆原生材质实例的 recipe / group（只换一次）。
/// 拿不到原生实例时保持现有兜底外观。
- (void)adoptNativeBackdropFrom:(UIView *)source;

@end

NS_ASSUME_NONNULL_END
