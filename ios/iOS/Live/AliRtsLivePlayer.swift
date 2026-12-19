import UIKit

@MainActor
public final class AliRtsLivePlayer: LiveStreamPlayer {
    private let bridge = GuaAliRtsPlayerBridge()

    public init() {}

    public func attachView(_ view: PlatformView?) {
        bridge.attachView(view)
    }

    public func start(url: String, volume: Float, muted: Bool) {
        bridge.start(withUrl: url, volume: volume, muted: muted)
    }

    public func stop() {
        bridge.stop()
    }

    public func setVolume(_ volume: Float) {
        bridge.setVolume(volume)
    }

    public func setMuted(_ muted: Bool) {
        bridge.setMuted(muted)
    }

    public func releasePlayer() {
        bridge.releasePlayer()
    }
}

@MainActor
public func makeLiveStreamPlayer() -> any LiveStreamPlayer {
    AliRtsLivePlayer()
}
