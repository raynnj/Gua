import UIKit

@MainActor
public final class AliRtsLivePlayer: LiveStreamPlayer {
    public var onPlaybackError: (@MainActor (String) -> Void)?
    private let bridge = GuaAliRtsPlayerBridge()

    public init() {
        bridge.onPlaybackError = { [weak self] message in
            MainActor.assumeIsolated {
                self?.onPlaybackError?(message)
            }
        }
    }

    public func attachView(_ view: PlatformView?) {
        bridge.attach(view)
    }

    public func start(url: String, volume: Float, muted: Bool) {
        bridge.start(withUrl: url, volume: min(max(volume, 0), 1), muted: muted)
    }

    public func stop() {
        bridge.stop()
    }

    public func setVolume(_ volume: Float) {
        bridge.setVolume(min(max(volume, 0), 1))
    }

    public func setMuted(_ muted: Bool) {
        bridge.setMuted(muted)
    }

    public func releasePlayer() {
        onPlaybackError = nil
        bridge.releasePlayer()
    }
}

@MainActor
public func makeLiveStreamPlayer() -> any LiveStreamPlayer {
    AliRtsLivePlayer()
}
