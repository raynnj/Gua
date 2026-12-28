import Foundation
import XCTest
@testable import GuaCore

private final class SyncBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    var value: T
    init(_ value: T) { self.value = value }
    func withLock<R>(_ body: (inout T) -> R) -> R {
        lock.lock()
        defer { lock.unlock() }
        return body(&value)
    }
}

final class GameProtocolAndIsolationTests: XCTestCase {
    private let codec = JsonPacketCodec()

    func testGameChatUtf8LimitEnforces500Bytes() {
        let ok = String(repeating: "骰", count: 166) // 498 B
        let tooLong = String(repeating: "骰", count: 167) // 501 B
        XCTAssertTrue(MessageValidator.isGameChatWithinLimit(ok))
        XCTAssertFalse(MessageValidator.isGameChatWithinLimit(tooLong))
        XCTAssertFalse(MessageValidator.isGameChatWithinLimit("   "))
    }

    func testPresenceGameAndGameDataRoundTripWithin900Bytes() throws {
        let presence = PresenceData(
            name: "老王",
            avatar: 2,
            joinedAt: 1_765_800_000_000,
            liveStream: nil,
            game: PresenceGameData(sid: "g_1234abcd", gid: "liars_dice", role: GameRoles.host, phase: GamePhases.playing, rev: 7)
        )
        let pkt = DcPacket(v: 1, k: PacketKinds.presence, uid: "u_wang", ts: 1_765_800_001_000, d: try ProtocolJSON.toJSONObject(presence))
        let encoded = try codec.encode(pkt)
        XCTAssertLessThanOrEqual(encoded.count, MessageValidator.maxPacketBytes)

        let decoded = try codec.decode(encoded)
        let decodedPresence = try ProtocolJSON.decode(PresenceData.self, from: decoded.d)
        XCTAssertEqual(decodedPresence.game?.sid, "g_1234abcd")
        XCTAssertEqual(decodedPresence.game?.rev, 7)

        let chatPayload = GameChatPayload(id: "gc_01", name: "老王", avatar: 2, text: "开你！::joy::")
        let gameData = GameData(
            sid: "g_1234abcd",
            gid: "liars_dice",
            t: GameSubTypes.chat,
            p: try ProtocolJSON.toJSONObject(chatPayload)
        )
        let gamePkt = DcPacket(v: 1, k: PacketKinds.game, uid: "u_wang", ts: 1_765_800_002_000, d: try ProtocolJSON.toJSONObject(gameData))
        let gameEncoded = try codec.encode(gamePkt)
        XCTAssertLessThanOrEqual(gameEncoded.count, MessageValidator.maxPacketBytes)
    }

    func testHostRevBumpDoesNotTriggerRedundantPeersChanged() async throws {
        let now: Int64 = 10_000
        let peerCallbacks = SyncBox<Int>(0)
        let receivedRevs = SyncBox<[(String, String, Int)]>([])
        let sender = DataChannelSender(codec: codec, clockMs: { now }) { _ in }

        let engine = RoomSyncEngine(
            myUid: "u_me",
            sender: sender,
            codec: codec,
            clockMs: { now },
            selfPresenceProvider: { PresenceData(name: "我", avatar: 0, joinedAt: 100) },
            onChatMessageReceived: { _ in },
            onPeersChanged: { _, _ in peerCallbacks.withLock { $0 += 1 } },
            onGamePresenceRev: { hostUid, sid, rev in
                receivedRevs.withLock { $0.append((hostUid, sid, rev)) }
            }
        )

        let p1 = DcPacket(
            v: 1,
            k: PacketKinds.presence,
            uid: "u_host",
            ts: now,
            d: try ProtocolJSON.toJSONObject(
                PresenceData(
                    name: "房主",
                    avatar: 1,
                    joinedAt: 100,
                    game: PresenceGameData(sid: "g_01", gid: "liars_dice", role: GameRoles.host, phase: GamePhases.playing, rev: 3)
                )
            )
        )
        let p2 = DcPacket(
            v: 1,
            k: PacketKinds.presence,
            uid: "u_host",
            ts: now + 3_000,
            d: try ProtocolJSON.toJSONObject(
                PresenceData(
                    name: "房主",
                    avatar: 1,
                    joinedAt: 100,
                    game: PresenceGameData(sid: "g_01", gid: "liars_dice", role: GameRoles.host, phase: GamePhases.playing, rev: 4)
                )
            )
        )
        await engine.handleIncomingData(try codec.encode(p1))
        await engine.handleIncomingData(try codec.encode(p2))

        XCTAssertEqual(peerCallbacks.withLock { $0 }, 1)
        XCTAssertEqual(receivedRevs.withLock { $0.map(\.2) }, [3, 4])
    }

    func testMultiTableAggregationAndVoiceIsolation() {
        let catalog = [
            GameManifestEntry(
                id: "liars_dice",
                name: "大话骰",
                subtitle: "2~5人聚会吹牛骰子",
                category: "dice",
                minPlayers: 2,
                maxPlayers: 5,
                entry: "liars_dice/index.html",
                icon: "liars_dice/icon.svg"
            )
        ]
        let peers = [
            PeerState(uid: "u_a", name: "A", avatar: 1, joinedAt: 1, liveStream: nil, lastSeenAt: 1, game: PeerGameUi(sid: "g_1", gid: "liars_dice", role: GameRoles.host, phase: GamePhases.lobby)),
            PeerState(uid: "u_b", name: "B", avatar: 2, joinedAt: 2, liveStream: nil, lastSeenAt: 1, game: PeerGameUi(sid: "g_1", gid: "liars_dice", role: GameRoles.player, phase: GamePhases.lobby)),
            PeerState(uid: "u_c", name: "C", avatar: 3, joinedAt: 3, liveStream: nil, lastSeenAt: 1, game: PeerGameUi(sid: "g_2", gid: "liars_dice", role: GameRoles.host, phase: GamePhases.playing)),
            PeerState(uid: "u_d", name: "D", avatar: 4, joinedAt: 4, liveStream: nil, lastSeenAt: 1, game: nil)
        ]

        let tables = GameCatalog.aggregateActiveTables(
            selfUid: "u_me",
            selfName: "我",
            selfAvatar: 0,
            selfGame: nil,
            peers: peers,
            catalog: catalog
        )
        XCTAssertEqual(tables.count, 2)
        XCTAssertTrue(tables[0].canJoinAsPlayer)
        XCTAssertFalse(tables[1].canJoinAsPlayer)

        // Outer room: mute all peers in any game table; allow outer peers
        let outerPolicy = GameCatalog.computeVoiceIsolation(activeSid: nil, peers: peers)
        XCTAssertNil(outerPolicy.allowedUids)
        XCTAssertEqual(outerPolicy.mutedUids, ["u_a", "u_b", "u_c"])

        // Sub-room g_1: allow only u_a & u_b
        let g1Policy = GameCatalog.computeVoiceIsolation(activeSid: "g_1", peers: peers)
        XCTAssertEqual(g1Policy.allowedUids, ["u_a", "u_b"])
        XCTAssertTrue(g1Policy.mutedUids.isEmpty)
    }
}
