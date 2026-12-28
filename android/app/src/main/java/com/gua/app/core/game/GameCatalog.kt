package com.gua.app.core.game

import android.content.Context
import com.gua.app.core.protocol.GamePhases
import com.gua.app.core.protocol.GameRoles
import com.gua.app.core.protocol.JsonPacketCodec
import com.gua.app.core.protocol.PeerGameUi
import com.gua.app.core.protocol.PeerState
import com.gua.app.core.protocol.PresenceGameData
import kotlinx.serialization.Serializable

@Serializable
data class GameManifestEntry(
    val id: String,
    val name: String,
    val subtitle: String = "",
    val category: String = "party",
    val minPlayers: Int = 2,
    val maxPlayers: Int = 5,
    val entry: String,
    val icon: String = ""
)

@Serializable
data class GameManifest(
    val version: Int = 1,
    val games: List<GameManifestEntry> = emptyList()
)

data class ActiveGameMemberUi(
    val uid: String,
    val name: String,
    val avatarId: Int,
    val role: String
)

data class ActiveGameTableUi(
    val sid: String,
    val gid: String,
    val gameName: String,
    val hostUid: String,
    val phase: String,
    val minPlayers: Int,
    val maxPlayers: Int,
    val players: List<ActiveGameMemberUi>,
    val spectatorCount: Int
) {
    val canJoinAsPlayer: Boolean
        get() = phase == GamePhases.LOBBY && players.size < maxPlayers
}

data class VoiceIsolationPolicy(
    val allowedUids: Set<String>? = null,
    val mutedUids: Set<String> = emptySet()
)

object GameCatalog {
    fun loadFromAssets(context: Context): List<GameManifestEntry> {
        return runCatching {
            val raw = context.assets.open("games/manifest.json").bufferedReader().use { it.readText() }
            JsonPacketCodec.DefaultProtocolJson.decodeFromString<GameManifest>(raw).games
        }.getOrElse { emptyList() }
    }

    /**
     * 将房间内所有在线成员的 presence.game 按 sid 聚合成多桌列表（支持单房多桌并行）。
     */
    fun aggregateActiveTables(
        selfUid: String,
        selfName: String,
        selfAvatar: Int,
        selfGame: PresenceGameData?,
        peers: Collection<PeerState>,
        catalog: List<GameManifestEntry>
    ): List<ActiveGameTableUi> {
        val byId = catalog.associateBy { it.id }

        data class RawParticipant(
            val uid: String,
            val name: String,
            val avatar: Int,
            val game: PeerGameUi
        )

        val all = mutableListOf<RawParticipant>()
        if (selfGame != null && selfUid.isNotBlank()) {
            all += RawParticipant(
                uid = selfUid,
                name = selfName,
                avatar = selfAvatar,
                game = PeerGameUi(
                    sid = selfGame.sid,
                    gid = selfGame.gid,
                    role = selfGame.role,
                    phase = selfGame.phase
                )
            )
        }
        for (peer in peers) {
            val g = peer.game ?: continue
            all += RawParticipant(peer.uid, peer.name, peer.avatar, g)
        }

        return all.groupBy { it.game.sid }
            .values
            .mapNotNull { group ->
                val host = group.firstOrNull { it.game.role == GameRoles.HOST } ?: return@mapNotNull null
                val meta = byId[host.game.gid]
                val seated = group
                    .filter { it.game.role != GameRoles.SPEC }
                    .sortedWith(compareBy({ if (it.game.role == GameRoles.HOST) 0 else 1 }, { it.uid }))
                    .map { ActiveGameMemberUi(it.uid, it.name, it.avatar, it.game.role) }
                val specCount = group.count { it.game.role == GameRoles.SPEC }
                ActiveGameTableUi(
                    sid = host.game.sid,
                    gid = host.game.gid,
                    gameName = meta?.name ?: host.game.gid,
                    hostUid = host.uid,
                    phase = host.game.phase,
                    minPlayers = meta?.minPlayers ?: 2,
                    maxPlayers = meta?.maxPlayers ?: 5,
                    players = seated,
                    spectatorCount = specCount
                )
            }
            .sortedBy { it.sid }
    }

    /**
     * 计算当前单频道语音分组隔离策略：
     * - 外房（activeSid == null）：allowedUids = null，仅静音所有处于任意游戏子房间的成员
     * - 子房间（activeSid != null）：仅允许同 sid 成员发声，其余已知或新上线远端成员默认静音
     */
    fun computeVoiceIsolation(
        activeSid: String?,
        peers: Collection<PeerState>
    ): VoiceIsolationPolicy {
        if (activeSid == null) {
            val muted = peers
                .asSequence()
                .filter { it.game != null }
                .map { it.uid }
                .toSet()
            return VoiceIsolationPolicy(allowedUids = null, mutedUids = muted)
        }
        val allowed = peers
            .asSequence()
            .filter { it.game?.sid == activeSid }
            .map { it.uid }
            .toSet()
        return VoiceIsolationPolicy(allowedUids = allowed, mutedUids = emptySet())
    }
}
