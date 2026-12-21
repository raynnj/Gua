#import <TargetConditionals.h>
#if TARGET_OS_IOS

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

NS_ASSUME_NONNULL_BEGIN

/// 阿里云 RTS 超低延时播放器 Objective-C 桥接层（iOS）：
/// - 统一封装 AliPlayer（artc:// 亚秒级低缓冲配置）
/// - 通过 CicadaAudioSessionDelegate 禁止播放器篡改 AVAudioSession，与 ARTC 语音平滑混音
/// - 独立软件音量控制，互不干扰队友语音音量
@interface GuaAliRtsPlayerBridge : NSObject

@property (nonatomic, copy, nullable) void (^onPlaybackError)(NSString *message);

- (void)attachView:(nullable UIView *)view;
- (void)startWithUrl:(NSString *)url volume:(float)volume muted:(BOOL)muted;
- (void)stop;
- (void)setVolume:(float)volume;
- (void)setMuted:(BOOL)muted;
- (void)releasePlayer;

@end

NS_ASSUME_NONNULL_END

#endif
