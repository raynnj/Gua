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
@property (nonatomic, strong) dispatch_queue_t controlQueue;
@property (nonatomic, weak, nullable) UIView *targetView;
@end

@implementation GuaAliRtsPlayerBridge

- (instancetype)init {
    self = [super init];
    if (self) {
        _controlQueue = dispatch_queue_create("com.gua.ios.live.player", DISPATCH_QUEUE_SERIAL);
#if GUA_HAS_ALI_PLAYER
        if ([AliPlayer respondsToSelector:@selector(setAudioSessionDelegate:)]) {
            [AliPlayer setAudioSessionDelegate:[GuaAliPlayerAudioSessionGuard sharedGuard]];
        }
#endif
    }
    return self;
}

#if GUA_HAS_ALI_PLAYER
- (AliPlayer *)createConfiguredPlayer {
    AliPlayer *p = [[AliPlayer alloc] init];
    p.delegate = self;
    p.autoPlay = YES;
    p.scalingMode = AVP_SCALINGMODE_SCALEASPECTFIT;
    AVPConfig *cfg = [p getConfig];
    cfg.maxDelayTime = 1000;
    cfg.highBufferDuration = 10;
    cfg.startBufferDuration = 10;
    [p setConfig:cfg];
    return p;
}

- (void)detachAndDestroyCurrentPlayerAsync {
    AliPlayer *oldPlayer = self.player;
    self.player = nil;
    if (!oldPlayer) return;
    oldPlayer.delegate = nil;
    oldPlayer.playerView = nil;
    dispatch_queue_t queue = self.controlQueue;
    dispatch_async(queue, ^{
        [oldPlayer stop];
        [oldPlayer destroy];
    });
}
#endif

- (void)attachView:(nullable UIView *)view {
    self.targetView = view;
#if GUA_HAS_ALI_PLAYER
    self.player.playerView = view;
#endif
}

- (void)startWithUrl:(NSString *)url volume:(float)volume muted:(BOOL)muted {
#if GUA_HAS_ALI_PLAYER
    // 先将旧实例解绑并投递到串行后台队列 stop/destroy，彻底避免主线程阻塞与旧流竞态
    [self detachAndDestroyCurrentPlayerAsync];

    AliPlayer *p = [self createConfiguredPlayer];
    self.player = p;

    float clamped = MAX(0.0f, MIN(1.0f, volume));
    p.volume = clamped;
    p.muted = muted;
    if (self.targetView) {
        p.playerView = self.targetView;
    }

    AVPConfig *cfg = [p getConfig];
    if ([url hasPrefix:@"artc://"]) {
        cfg.maxDelayTime = 1000;
        cfg.highBufferDuration = 10;
        cfg.startBufferDuration = 10;
    }
    [p setConfig:cfg];

    AVPUrlSource *source = [[AVPUrlSource alloc] urlWithString:url];
    [p setUrlSource:source];
    [p prepare];
    [p start];
#endif
}

- (void)stop {
#if GUA_HAS_ALI_PLAYER
    [self detachAndDestroyCurrentPlayerAsync];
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
    self.onPlaybackError = nil;
    self.targetView = nil;
#if GUA_HAS_ALI_PLAYER
    [self detachAndDestroyCurrentPlayerAsync];
#endif
}

#if GUA_HAS_ALI_PLAYER
- (void)onError:(AliPlayer *)player errorModel:(AVPErrorModel *)errorModel {
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_main_queue(), ^{
        typeof(self) strongSelf = weakSelf;
        if (!strongSelf || strongSelf.player != player) return;
        void (^handler)(NSString *) = strongSelf.onPlaybackError;
        if (handler) {
            handler(@"直播画面加载失败，请稍后重试");
        }
    });
}
#endif

- (void)dealloc {
#if GUA_HAS_ALI_PLAYER
    AliPlayer *p = _player;
    _player = nil;
    if (p) {
        p.delegate = nil;
        p.playerView = nil;
        dispatch_queue_t queue = _controlQueue;
        if (queue) {
            dispatch_async(queue, ^{
                [p stop];
                [p destroy];
            });
        } else {
            [p stop];
            [p destroy];
        }
    }
#endif
    _targetView = nil;
    _onPlaybackError = nil;
}

@end

#endif
