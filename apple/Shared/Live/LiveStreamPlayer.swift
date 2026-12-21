import Foundation

@MainActor
public protocol LiveStreamPlayer: AnyObject {
    var onPlaybackError: (@MainActor (String) -> Void)? { get set }
    func attachView(_ view: PlatformView?)
    func start(url: String, volume: Float, muted: Bool)
    func stop()
    func setVolume(_ volume: Float)
    func setMuted(_ muted: Bool)
    func releasePlayer()
}
