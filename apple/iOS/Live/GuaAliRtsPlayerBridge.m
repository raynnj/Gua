#import <TargetConditionals.h>
#if TARGET_OS_IOS

#import "GuaAliRtsPlayerBridge.h"
#import <AVFoundation/AVFoundation.h>

#if __has_include(<AliVCSDK_InteractiveLive/AliVCSDK_InteractiveLive.h>)
#import <AliVCSDK_InteractiveLive/AliVCSDK_InteractiveLive.h>
#define GUA_HAS_ALI_PLAYER 1
#elif __has_include(<AliyunPlayer/AliyunPlayer.h>)
#import <AliyunPlayer/AliyunPlayer.h>
#define GUA_HAS_ALI_PLAYER 1
#else
#define GUA_HAS_ALI_PLAYER 0
#endif

/// 统一接管 AliPlayer 的 AVAudioSession 代理：
/// 全部返回 YES，阻止播放器内部篡改单例 AVAudioSession（如切回 Playback 导致 ARTC 麦克风采集失效或压低队友语音），
/// 由 AliRtcVoiceEngine 统一维护 .playAndRecord + .allowBluetoothA2DP + .mixWithOthers 会话。
@interface GuaAliPlayerAudioSessionGuard : NSObject
#if GUA_HAS_ALI_PLAYER
<CicadaAudioSessionDelegate>
#endif
@end

@implementation GuaAliPlayerAudioSessionGuard

+ (instancetype)sharedGuard {
    static GuaAliPlayerAudioSessionGuard *instance = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        instance = [[GuaAliPlayerAudioSessionGuard alloc] init];
    });
    return instance;
}

- (BOOL)setActive:(BOOL)active error:(NSError **)outError {
    return YES;
}

- (BOOL)setCategory:(NSString *)category
        withOptions:(AVAudioSessionCategoryOptions)options
              error:(NSError **)outError {
    return YES;
}

- (BOOL)setCategory:(AVAudioSessionCategory)category
               mode:(AVAudioSessionMode)mode
 routeSharingPolicy:(AVAudioSessionRouteSharingPolicy)policy
            options:(AVAudioSessionCategoryOptions)options
              error:(NSError **)outError {
    return YES;
}

@end

@interface GuaAliRtsPlayerBridge ()
#if GUA_HAS_ALI_PLAYER
<AVPDelegate>
@property (nonatomic, strong, nullable) AliPlayer *player;
#endif
@property (nonatomic, weak, nullable) UIView *targetView;
@end

@implementation GuaAliRtsPlayerBridge

- (instancetype)init {
    self = [super init];
    if (self) {
#if GUA_HAS_ALI_PLAYER
        if ([AliPlayer respondsToSelector:@selector(setAudioSessionDelegate:)]) {
            [AliPlayer setAudioSessionDelegate:[GuaAliPlayerAudioSessionGuard sharedGuard]];
        }
        AliPlayer *p = [[AliPlayer alloc] init];
        p.delegate = self;
        p.autoPlay = YES;
        p.scalingMode = AVP_SCALINGMODE_SCALEASPECTFIT;
        AVPConfig *cfg = [p getConfig];
        cfg.maxDelayTime = 1000;
        cfg.highBufferDuration = 10;
        cfg.startBufferDuration = 10;
        [p setConfig:cfg];
        _player = p;
#endif
    }
    return self;
}

- (void)attachView:(nullable UIView *)view {
    self.targetView = view;
#if GUA_HAS_ALI_PLAYER
    self.player.playerView = view;
#endif
}

- (void)startWithUrl:(NSString *)url volume:(float)volume muted:(BOOL)muted {
#if GUA_HAS_ALI_PLAYER
    if (!self.player) return;
    [self.player stop];

    float clamped = MAX(0.0f, MIN(1.0f, volume));
    self.player.volume = clamped;
    self.player.muted = muted;
    if (self.targetView) {
        self.player.playerView = self.targetView;
    }

    AVPConfig *cfg = [self.player getConfig];
    if ([url hasPrefix:@"artc://"]) {
        cfg.maxDelayTime = 1000;
        cfg.highBufferDuration = 10;
        cfg.startBufferDuration = 10;
    }
    [self.player setConfig:cfg];

    AVPUrlSource *source = [[AVPUrlSource alloc] urlWithString:url];
    [self.player setUrlSource:source];
    [self.player prepare];
    [self.player start];
#endif
}

- (void)stop {
#if GUA_HAS_ALI_PLAYER
    [self.player stop];
#endif
}

- (void)setVolume:(float)volume {
#if GUA_HAS_ALI_PLAYER
    float clamped = MAX(0.0f, MIN(1.0f, volume));
    self.player.volume = clamped;
#endif
}

- (void)setMuted:(BOOL)muted {
#if GUA_HAS_ALI_PLAYER
    self.player.muted = muted;
#endif
}

- (void)releasePlayer {
#if GUA_HAS_ALI_PLAYER
    if (self.player) {
        self.player.delegate = nil;
        self.player.playerView = nil;
        [self.player stop];
        [self.player destroy];
        self.player = nil;
    }
#endif
    self.targetView = nil;
    self.onPlaybackError = nil;
}

#if GUA_HAS_ALI_PLAYER
- (void)onError:(AliPlayer *)player errorModel:(AVPErrorModel *)errorModel {
    void (^handler)(NSString *) = self.onPlaybackError;
    if (!handler) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        handler(@"直播画面加载失败，请稍后重试");
    });
}
#endif

- (void)dealloc {
#if GUA_HAS_ALI_PLAYER
    if (_player) {
        _player.delegate = nil;
        _player.playerView = nil;
        [_player stop];
        [_player destroy];
        _player = nil;
    }
#endif
    _targetView = nil;
    _onPlaybackError = nil;
}

@end

#endif
