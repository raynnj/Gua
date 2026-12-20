import Foundation
import GuaCore

public struct UserProfile: Sendable, Equatable {
    public var uid: String
    public var nickname: String
    public var avatarId: Int
    public var joinMicEnabled: Bool
    public var liveVolume: Float
    public var voiceVolume: Int

    public init(
        uid: String = "",
        nickname: String = "好友",
        avatarId: Int = 3,
        joinMicEnabled: Bool = true,
        liveVolume: Float = 0.65,
        voiceVolume: Int = 100
    ) {
        self.uid = uid
        self.nickname = nickname
        self.avatarId = avatarId
        self.joinMicEnabled = joinMicEnabled
        self.liveVolume = liveVolume
        self.voiceVolume = voiceVolume
    }
}

/// 本地用户身份与偏好存储（免登录，不保存最近访问房间历史）。
public final class UserPrefsStore: @unchecked Sendable {
    private enum Keys {
        static let uid = "gua_uid"
        static let nickname = "gua_nickname"
        static let avatarId = "gua_avatar_id"
        static let joinMic = "gua_join_mic_enabled"
        static let liveVolume = "gua_live_volume"
        static let voiceVolume = "gua_voice_volume"
    }

    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func loadProfile() -> UserProfile {
        let uid = ensureUid()
        let nickname = defaults.string(forKey: Keys.nickname) ?? "好友"
        let rawAvatar = defaults.object(forKey: Keys.avatarId) as? Int ?? 3
        let avatarId = min(max(rawAvatar, 0), AvatarSpec.maxAvatarId)
        let joinMic = defaults.object(forKey: Keys.joinMic) as? Bool ?? true
        let rawLive = defaults.object(forKey: Keys.liveVolume) as? Float ?? 0.65
        let liveVolume = min(max(rawLive, 0), 1)
        let rawVoice = defaults.object(forKey: Keys.voiceVolume) as? Int ?? 100
        let voiceVolume = min(max(rawVoice, 0), 200)
        return UserProfile(
            uid: uid,
            nickname: nickname,
            avatarId: avatarId,
            joinMicEnabled: joinMic,
            liveVolume: liveVolume,
            voiceVolume: voiceVolume
        )
    }

    @discardableResult
    public func ensureUid() -> String {
        if let existing = defaults.string(forKey: Keys.uid),
           !existing.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return existing
        }
        let generated = "u_\(UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased().prefix(8))"
        defaults.set(generated, forKey: Keys.uid)
        return generated
    }

    public func updateNickname(_ nickname: String) {
        let clean = String(nickname.trimmingCharacters(in: .whitespacesAndNewlines).prefix(16))
        if !clean.isEmpty {
            defaults.set(clean, forKey: Keys.nickname)
        }
    }

    public func updateAvatarId(_ avatarId: Int) {
        let clamped = min(max(avatarId, 0), AvatarSpec.maxAvatarId)
        defaults.set(clamped, forKey: Keys.avatarId)
    }

    public func updateJoinMicEnabled(_ enabled: Bool) {
        defaults.set(enabled, forKey: Keys.joinMic)
    }

    public func updateLiveVolume(_ volume: Float) {
        defaults.set(min(max(volume, 0), 1), forKey: Keys.liveVolume)
    }

    public func updateVoiceVolume(_ volume: Int) {
        defaults.set(min(max(volume, 0), 200), forKey: Keys.voiceVolume)
    }
}
