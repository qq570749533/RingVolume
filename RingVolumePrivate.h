// RingVolumePrivate.h —— 仅声明用到的系统私有接口，编译期不依赖私有头文件。
// 运行时按类名解析；类/选择器缺失时调用方需用 respondsToSelector 兜底。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

// Celestial 音量控制器：媒体 / 铃声分类别读写音量。
@interface AVSystemController : NSObject
+ (instancetype)sharedAVSystemController;
- (BOOL)getVolume:(float *)volume forCategory:(NSString *)category;
- (BOOL)setVolumeTo:(float)volume forCategory:(NSString *)category;
@end

// SpringBoard 音量控制持有者，内部持有 SBRingerControl。
@interface SBVolumeControl : NSObject
+ (instancetype)sharedInstance;
@end

// 铃声静音控制。
@interface SBRingerControl : NSObject
+ (instancetype)sharedInstance;
@property (nonatomic, readonly) BOOL ringerMuted;
@property (nonatomic, assign) float volume;
- (BOOL)isRingerMuted;
- (void)toggleRingerMute;
- (void)setRingerMuted:(BOOL)muted;
- (void)activateRingerHUDFromMuteSwitch:(int)source;
@end

// MediaControls 音量模块（16.5 内部类，按名解析）。
@interface MRUVolumeViewController : UIViewController
@end

NS_ASSUME_NONNULL_END
