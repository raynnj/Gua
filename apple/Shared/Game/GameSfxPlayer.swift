import AVFoundation
import Foundation

#if os(iOS)
import UIKit
#endif

/// 零焦点抢占的小游戏本地轻音效播放器（iOS 26 / macOS 26 通用）：
/// - 绝不修改 AVAudioSession category/active 状态，与 ARTC 语音平滑混音
/// - 程序化合成短促 WAV 内存音频，零外部音频文件依赖
/// - iOS 同步触发轻量触感反馈
@MainActor
public final class GameSfxPlayer {
    public static let shared = GameSfxPlayer()

    private var cachedWavData: [String: Data] = [:]
    private var activePlayer: AVAudioPlayer?

    private init() {}

    public func play(_ name: String, muted: Bool) {
        guard !muted else { return }
        triggerHapticIfAvailable(for: name)
        guard let wav = wavData(for: name) else { return }
        do {
            let player = try AVAudioPlayer(data: wav)
            player.volume = 0.25
            player.prepareToPlay()
            player.play()
            activePlayer = player
        } catch {
            // 忽略音频播放异常，绝不影响主流程与语音
        }
    }

    private func triggerHapticIfAvailable(for name: String) {
        #if os(iOS)
        let style: UIImpactFeedbackGenerator.FeedbackStyle
        switch name {
        case "dice_open", "win", "lose":
            style = .heavy
        case "dice_shake", "turn":
            style = .medium
        default:
            style = .light
        }
        let generator = UIImpactFeedbackGenerator(style: style)
        generator.impactOccurred()
        #endif
    }

    private func wavData(for name: String) -> Data? {
        if let cached = cachedWavData[name] {
            return cached
        }
        let toneSpec: [(freq: Double, durationMs: Int)]
        switch name {
        case "dice_shake":
            toneSpec = [(240, 35), (340, 35), (290, 40)]
        case "dice_open":
            toneSpec = [(380, 50), (540, 90)]
        case "bid":
            toneSpec = [(520, 45), (660, 55)]
        case "turn":
            toneSpec = [(600, 60)]
        case "win":
            toneSpec = [(523, 65), (659, 65), (784, 120)]
        case "lose":
            toneSpec = [(420, 80), (310, 130)]
        default:
            toneSpec = [(480, 30)]
        }
        let data = synthesizeWav(tones: toneSpec)
        cachedWavData[name] = data
        return data
    }

    private func synthesizeWav(tones: [(freq: Double, durationMs: Int)]) -> Data {
        let sampleRate: Double = 22_050
        var pcm = Data()
        for (freq, durMs) in tones {
            let count = max(1, Int(sampleRate * Double(durMs) / 1000.0))
            for i in 0..<count {
                let t = Double(i) / sampleRate
                let env = sin(Double.pi * Double(i) / Double(count))
                let sample = sin(2.0 * Double.pi * freq * t) * env * 0.65
                var intSample = Int16(max(-32767.0, min(32767.0, sample * 32767.0))).littleEndian
                withUnsafeBytes(of: &intSample) { pcm.append(contentsOf: $0) }
            }
        }

        let numChannels: UInt16 = 1
        let bitsPerSample: UInt16 = 16
        let byteRate: UInt32 = UInt32(sampleRate) * UInt32(numChannels) * UInt32(bitsPerSample / 8)
        let blockAlign: UInt16 = numChannels * (bitsPerSample / 8)
        let dataSize: UInt32 = UInt32(pcm.count)
        let chunkSize: UInt32 = 36 + dataSize

        var header = Data()
        header.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendLE(&header, chunkSize)
        header.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"
        header.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendLE(&header, UInt32(16))
        appendLE(&header, UInt16(1)) // PCM
        appendLE(&header, numChannels)
        appendLE(&header, UInt32(sampleRate))
        appendLE(&header, byteRate)
        appendLE(&header, blockAlign)
        appendLE(&header, bitsPerSample)
        header.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendLE(&header, dataSize)
        header.append(pcm)
        return header
    }

    private func appendLE<T: FixedWidthInteger>(_ data: inout Data, _ value: T) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}
