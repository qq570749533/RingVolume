// RingVolumeRingerSliderView —— 铃声音量滑条视图：铃铛图标 + 滑条 + 百分比标签。

#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

@interface RingVolumeRingerSliderView : UIView

/// 滑条拖动到新值（0..1）。
@property (nonatomic, copy, nullable) void (^onVolumeChange)(float value);
/// 点按铃铛切换静音。
@property (nonatomic, copy, nullable) void (^onToggleMute)(void);

- (void)setRingerVolume:(float)volume muted:(BOOL)muted;

@end

NS_ASSUME_NONNULL_END
