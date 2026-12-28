package com.gua.app.core.protocol

import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.decodeFromJsonElement
import kotlinx.serialization.json.encodeToJsonElement
import java.nio.charset.StandardCharsets

object AvatarSpec {
    const val AVATAR_COUNT = 36
    const val MAX_AVATAR_ID = AVATAR_COUNT - 1
}

object PacketKinds {
    const val PRESENCE = "presence"
    const val CHAT = "chat"
    const val GAME = "game"
}

object GameSubTypes {
    const val OPEN = "open"
    const val JOIN = "join"
    const val LEAVE = "leave"
    const val READY = "ready"
    const val START = "start"
    const val CLOSE = "close"
    const val CHAT = "chat"
    const val ACT = "act"
    const val STATE = "state"
    const val PRIV = "priv"
    const val EVT = "evt"
    const val SYNC_REQ = "sync_req"
    const val STREAM = "stream"
}

object GameRoles {
    const val HOST = "host"
    const val PLAYER = "player"
    const val SPEC = "spec"
}

object GamePhases {
    const val LOBBY = "lobby"
    const val PLAYING = "playing"
    const val ENDED = "ended"
}

object ChatTypes {
    const val TEXT = "text"
    const val FILE = "file"
}

object FileKinds {
    const val IMAGE = "image"
    const val GIF = "gif"
    const val VIDEO = "video"
    const val FILE = "file"
}

@Serializable
data class DcPacket(
    val v: Int = 1,
    val k: String,
    val uid: String,
    val ts: Long,
    val d: JsonObject
)

@Serializable
data class PresenceGameData(
    val sid: String,
    val gid: String,
    val role: String = GameRoles.PLAYER,
    val phase: String = GamePhases.LOBBY,
    val rev: Int? = null
)

@Serializable
data class PresenceData(
    val name: String,
    val avatar: Int = 0,
    val joinedAt: Long,
    val liveStream: String? = null,
    val game: PresenceGameData? = null
)

@Serializable
data class GameData(
    val sid: String,
    val gid: String,
    val t: String,
    val to: String? = null,
    val rev: Int? = null,
    val aid: String? = null,
    val p: JsonObject? = null
)

@Serializable
data class GameChatPayload(
    val id: String,
    val name: String,
    val avatar: Int = 0,
    val text: String
)

data class GameChatItem(
    val id: String,
    val uid: String,
    val ts: Long,
    val name: String,
    val avatar: Int,
    val text: String
)

@Serializable
data class TextBody(
    val text: String
)

@Serializable
data class FileBody(
    val kind: String,
    val url: String,
    val fileName: String,
    val mime: String? = null,
    val size: Long,
    val w: Int? = null,
    val h: Int? = null,
    val dur: Long? = null
)

@Serializable
data class ChatData(
    val id: String,
    val name: String,
    val avatar: Int = 0,
    val type: String,
    val body: JsonObject
)

@Serializable
data class ChatItem(
    val id: String,
    val uid: String = "",
    val ts: Long = 0L,
    val name: String,
    val avatar: Int = 0,
    val type: String,
    val body: JsonObject
) {
    fun toChatData(): ChatData = ChatData(
        id = id,
        name = name,
        avatar = avatar,
        type = type,
        body = body
    )
}

interface PacketCodec {
    fun encode(packet: DcPacket): ByteArray
    fun decode(bytes: ByteArray): DcPacket
}

class JsonPacketCodec(
    val json: Json = DefaultProtocolJson
) : PacketCodec {
    override fun encode(packet: DcPacket): ByteArray =
        json.encodeToString(packet).toByteArray(StandardCharsets.UTF_8)

    override fun decode(bytes: ByteArray): DcPacket =
        json.decodeFromString(bytes.toString(StandardCharsets.UTF_8))

    companion object {
        val DefaultProtocolJson: Json = Json {
            ignoreUnknownKeys = true
            encodeDefaults = true
            explicitNulls = true
        }
    }
}

inline fun <reified T> Json.toJsonObject(value: T): JsonObject =
    encodeToJsonElement(value) as JsonObject

inline fun <reified T> Json.fromJsonObject(obj: JsonObject): T =
    decodeFromJsonElement(obj)
