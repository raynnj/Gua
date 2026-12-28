import Foundation

public struct GameManifestEntry: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let name: String
    public let subtitle: String
    public let category: String
    public let minPlayers: Int
    public let maxPlayers: Int
    public let entry: String
    public let icon: String

    public init(
        id: String,
        name: String,
        subtitle: String,
        category: String,
        minPlayers: Int,
        maxPlayers: Int,
        entry: String,
        icon: String
    ) {
        self.id = id
        self.name = name
        self.subtitle = subtitle
        self.category = category
        self.minPlayers = minPlayers
        self.maxPlayers = maxPlayers
        self.entry = entry
        self.icon = icon
    }
}

public struct GameManifest: Codable, Sendable, Equatable {
    public let version: Int
    public let games: [GameManifestEntry]
}

public struct ActiveGameMember: Sendable, Equatable, Identifiable {
    public var id: String { uid }
    public let uid: String
    public let name: String
    public let avatarId: Int
    public let role: String

    public init(uid: String, name: String, avatarId: Int, role: String) {
        self.uid = uid
        self.name = name
        self.avatarId = avatarId
        self.role = role
    }
}

public struct ActiveGameTable: Sendable, Equatable, Identifiable {
    public var id: String { sid }
    public let sid: String
    public let gid: String
    public let gameName: String
    public let hostUid: String
    public let phase: String
    public let minPlayers: Int
    public let maxPlayers: Int
    public let players: [ActiveGameMember]
    public let spectatorCount: Int

    public var canJoinAsPlayer: Bool {
        phase == GamePhases.lobby && players.count < maxPlayers
    }

    public init(
        sid: String,
        gid: String,
        gameName: String,
        hostUid: String,
        phase: String,
        minPlayers: Int,
        maxPlayers: Int,
        players: [ActiveGameMember],
        spectatorCount: Int
    ) {
        self.sid = sid
        self.gid = gid
        self.gameName = gameName
        self.hostUid = hostUid
        self.phase = phase
        self.minPlayers = minPlayers
        self.maxPlayers = maxPlayers
        self.players = players
        self.spectatorCount = spectatorCount
    }
}

public struct VoiceIsolationPolicy: Sendable, Equatable {
    public let allowedUids: Set<String>?
    public let mutedUids: Set<String>

    public init(allowedUids: Set<String>?, mutedUids: Set<String>) {
        self.allowedUids = allowedUids
        self.mutedUids = mutedUids
    }
}

/// 跨端共享小游戏目录、多桌在线状态聚合与单频道子房间语音隔离策略。
public enum GameCatalog {
    public static func loadManifest(from manifestUrl: URL) -> [GameManifestEntry] {
        guard let data = try? Data(contentsOf: manifestUrl),
              let decoded = try? JSONDecoder().decode(GameManifest.self, from: data) else {
            return []
        }
        return decoded.games
    }

    public static func aggregateActiveTables(
        selfUid: String,
        selfName: String,
        selfAvatar: Int,
        selfGame: PresenceGameData?,
        peers: [PeerState],
        catalog: [GameManifestEntry]
    ) -> [ActiveGameTable] {
        let byId = Dictionary(uniqueKeysWithValues: catalog.map { ($0.id, $0) })
        var participants: [(uid: String, name: String, avatar: Int, game: PeerGameUi)] = []

        if let selfGame, !selfUid.isEmpty {
            participants.append((
                uid: selfUid,
                name: selfName,
                avatar: selfAvatar,
                game: PeerGameUi(sid: selfGame.sid, gid: selfGame.gid, role: selfGame.role, phase: selfGame.phase)
            ))
        }
        for peer in peers {
            if let g = peer.game {
                participants.append((uid: peer.uid, name: peer.name, avatar: peer.avatar, game: g))
            }
        }

        let grouped = Dictionary(grouping: participants, by: { $0.game.sid })
        var result: [ActiveGameTable] = []
        result.reserveCapacity(grouped.count)

        for (sid, members) in grouped {
            guard let host = members.first(where: { $0.game.role == GameRoles.host }) else {
                continue
            }
            let meta = byId[host.game.gid]
            let players = members
                .filter { $0.game.role != GameRoles.spec }
                .sorted { lhs, rhs in
                    let lHost = lhs.game.role == GameRoles.host ? 0 : 1
                    let rHost = rhs.game.role == GameRoles.host ? 0 : 1
                    if lHost != rHost { return lHost < rHost }
                    return lhs.uid < rhs.uid
                }
                .map { ActiveGameMember(uid: $0.uid, name: $0.name, avatarId: $0.avatar, role: $0.game.role) }
            let specCount = members.filter { $0.game.role == GameRoles.spec }.count

            result.append(ActiveGameTable(
                sid: sid,
                gid: host.game.gid,
                gameName: meta?.name ?? host.game.gid,
                hostUid: host.uid,
                phase: host.game.phase,
                minPlayers: meta?.minPlayers ?? 2,
                maxPlayers: meta?.maxPlayers ?? 5,
                players: players,
                spectatorCount: specCount
            ))
        }

        result.sort { $0.sid < $1.sid }
        return result
    }

    public static func computeVoiceIsolation(
        activeSid: String?,
        peers: [PeerState]
    ) -> VoiceIsolationPolicy {
        guard let activeSid, !activeSid.isEmpty else {
            let muted = Set(peers.compactMap { $0.game != nil ? $0.uid : nil })
            return VoiceIsolationPolicy(allowedUids: nil, mutedUids: muted)
        }
        let allowed = Set(peers.compactMap { $0.game?.sid == activeSid ? $0.uid : nil })
        return VoiceIsolationPolicy(allowedUids: allowed, mutedUids: [])
    }
}
