package com.gua.app.core.protocol

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class DataChannelSenderTest {

    private val codec = JsonPacketCodec()
    private val json = JsonPacketCodec.DefaultProtocolJson

    private fun makeChatPacket(id: String, text: String = "hi"): DcPacket = DcPacket(
        v = 1,
        k = PacketKinds.CHAT,
        uid = "u_me",
        ts = 1_000L,
        d = json.toJsonObject(
            ChatData(
                id = id,
                name = "A",
                avatar = 1,
                type = ChatTypes.TEXT,
                body = json.toJsonObject(TextBody(text))
            )
        )
    )

    private fun makePresencePacket(name: String): DcPacket = DcPacket(
        v = 1,
        k = PacketKinds.PRESENCE,
        uid = "u_me",
        ts = 1_000L,
        d = json.toJsonObject(PresenceData(name = name, avatar = 1, joinedAt = 1_000L))
    )

    private fun makeSyncResPacket(reqId: String, idx: Int, payloadText: String = "ok"): DcPacket = DcPacket(
        v = 1,
        k = PacketKinds.SYNC_RES,
        uid = "u_me",
        ts = 1_000L,
        d = json.toJsonObject(
            SyncResData(
                reqId = reqId,
                toUid = "u_peer",
                idx = idx,
                tot = 10,
                items = listOf(
                    ChatItem(
                        id = "m_$idx",
                        uid = "u_me",
                        ts = 1_000L + idx,
                        name = "A",
                        avatar = 0,
                        type = ChatTypes.TEXT,
                        body = json.toJsonObject(TextBody(payloadText))
                    )
                )
            )
        )
    )

    @Test
    fun priorityOrdering_sendsHighBeforeNormalBeforeLow() = runTest {
        val sentKinds = mutableListOf<String>()
        val sender = DataChannelSender(
            codec = codec,
            clockMs = { testScheduler.currentTime }
        ) { raw ->
            sentKinds += codec.decode(raw).k
        }

        // Enqueue before start so all 3 priorities sit in queues simultaneously
        assertTrue(sender.enqueue(makeSyncResPacket("r1", 1), SendPriority.LOW))
        assertTrue(sender.enqueue(makePresencePacket("P1"), SendPriority.NORMAL))
        assertTrue(sender.enqueue(makeChatPacket("c1"), SendPriority.HIGH))

        sender.start(backgroundScope)
        runCurrent()

        assertEquals(
            listOf(PacketKinds.CHAT, PacketKinds.PRESENCE, PacketKinds.SYNC_RES),
            sentKinds
        )
        sender.stop()
    }

    @Test
    fun lowSpacing_doesNotHeadOfLineBlockHighChatPacket() = runTest {
        val sentOrder = mutableListOf<Pair<Long, String>>()
        val sender = DataChannelSender(
            codec = codec,
            lowPrioritySpacingMs = 50L,
            clockMs = { testScheduler.currentTime }
        ) { raw ->
            val pkt = codec.decode(raw)
            val label = when (pkt.k) {
                PacketKinds.CHAT -> "chat:${json.fromJsonObject<ChatData>(pkt.d).id}"
                PacketKinds.SYNC_RES -> "low:${json.fromJsonObject<SyncResData>(pkt.d).idx}"
                else -> pkt.k
            }
            sentOrder += testScheduler.currentTime to label
        }

        sender.start(backgroundScope)
        assertTrue(sender.enqueue(makeSyncResPacket("r1", 1), SendPriority.LOW))
        assertTrue(sender.enqueue(makeSyncResPacket("r1", 2), SendPriority.LOW))
        runCurrent()

        // First LOW packet sent at t=0, second LOW packet must wait 50ms
        assertEquals(listOf(0L to "low:1"), sentOrder)

        // At t=10ms, enqueue a HIGH chat packet — it must preempt low:2 immediately at t=10ms!
        advanceTimeBy(10L)
        runCurrent()
        assertTrue(sender.enqueue(makeChatPacket("urgent"), SendPriority.HIGH))
        runCurrent()

        assertEquals(listOf(0L to "low:1", 10L to "chat:urgent"), sentOrder)

        // At t=50ms, low:2 is finally eligible and sent
        advanceTimeBy(40L)
        runCurrent()
        assertEquals(listOf(0L to "low:1", 10L to "chat:urgent", 50L to "low:2"), sentOrder)
        sender.stop()
    }

    @Test
    fun presenceCoalescing_replacesStalePresenceInNormalQueue() = runTest {
        val sentNames = mutableListOf<String>()
        val sender = DataChannelSender(
            codec = codec,
            clockMs = { testScheduler.currentTime }
        ) { raw ->
            val pkt = codec.decode(raw)
            if (pkt.k == PacketKinds.PRESENCE) {
                sentNames += json.fromJsonObject<PresenceData>(pkt.d).name
            }
        }

        assertTrue(sender.enqueue(makePresencePacket("Old1"), SendPriority.NORMAL))
        assertTrue(sender.enqueue(makePresencePacket("Old2"), SendPriority.NORMAL))
        assertTrue(sender.enqueue(makePresencePacket("Latest"), SendPriority.NORMAL))

        sender.start(backgroundScope)
        runCurrent()

        assertEquals(listOf("Latest"), sentNames)
        sender.stop()
    }

    @Test
    fun rateLimits_enforce30PacketsPerSecAnd20KBPerSecAnd50msLowSpacing() = runTest {
        // 1) 30 packets/sec cap
        val pktTimes = mutableListOf<Long>()
        val senderCount = DataChannelSender(
            codec = codec,
            clockMs = { testScheduler.currentTime }
        ) { pktTimes += testScheduler.currentTime }

        repeat(35) { idx ->
            assertTrue(senderCount.enqueue(makeChatPacket("c_$idx", "a"), SendPriority.HIGH))
        }
        senderCount.start(backgroundScope)
        runCurrent()
        assertEquals(30, pktTimes.size)
        assertTrue(pktTimes.all { it == 0L })

        advanceTimeBy(1_000L)
        runCurrent()
        assertEquals(35, pktTimes.size)
        assertTrue(pktTimes.drop(30).all { it >= 1_000L })
        senderCount.stop()

        // 2) 20 KB/sec byte cap (~800B per packet => at most 25 packets in first 1s window)
        val byteTimes = mutableListOf<Pair<Long, Int>>()
        val senderBytes = DataChannelSender(
            codec = codec,
            maxBytesPerSec = 20 * 1024,
            maxPacketsPerSec = 100,
            clockMs = { testScheduler.currentTime }
        ) { raw -> byteTimes += testScheduler.currentTime to raw.size }

        val bigText = "x".repeat(650)
        repeat(30) { idx ->
            assertTrue(senderBytes.enqueue(makeChatPacket("b_$idx", bigText), SendPriority.HIGH))
        }
        senderBytes.start(backgroundScope)
        runCurrent()

        val firstWindowBytes = byteTimes.filter { it.first < 1_000L }.sumOf { it.second }
        assertTrue("First 1s window bytes $firstWindowBytes must be <= 20480", firstWindowBytes <= 20 * 1024)
        assertTrue("Should throttle before all 30 packets sent", byteTimes.size < 30)

        advanceTimeBy(1_000L)
        runCurrent()
        assertEquals(30, byteTimes.size)
        senderBytes.stop()

        // 3) 50ms LOW spacing
        val lowTimes = mutableListOf<Long>()
        val senderLow = DataChannelSender(
            codec = codec,
            lowPrioritySpacingMs = 50L,
            clockMs = { testScheduler.currentTime }
        ) { lowTimes += testScheduler.currentTime }

        repeat(4) { idx ->
            assertTrue(senderLow.enqueue(makeSyncResPacket("r", idx + 1), SendPriority.LOW))
        }
        senderLow.start(backgroundScope)
        runCurrent()
        advanceTimeBy(160L)
        runCurrent()
        assertEquals(4, lowTimes.size)
        for (i in 1 until lowTimes.size) {
            assertTrue("LOW interval must be >= 50ms", lowTimes[i] - lowTimes[i - 1] >= 50L)
        }
        senderLow.stop()
    }

    @Test
    fun oversizedPacketRejected_andTransmitExceptionDoesNotKillWorker() = runTest {
        val delivered = mutableListOf<String>()
        var attempts = 0
        // Also tests default monotonic clock fallback on JVM without Robolectric
        val sender = DataChannelSender(codec = codec) { raw ->
            attempts++
            if (attempts == 1) {
                throw IllegalStateException("simulated native send failure")
            }
            delivered += json.fromJsonObject<ChatData>(codec.decode(raw).d).id
        }

        // > 900B packet rejected
        val oversized = makeChatPacket("huge", "a".repeat(900))
        assertFalse(sender.enqueue(oversized, SendPriority.HIGH))

        sender.start(backgroundScope)
        assertTrue(sender.enqueue(makeChatPacket("first_fails"), SendPriority.HIGH))
        assertTrue(sender.enqueue(makeChatPacket("second_succeeds"), SendPriority.HIGH))
        runCurrent()

        assertEquals(2, attempts)
        assertEquals(listOf("second_succeeds"), delivered)
        sender.stop()
    }
}
