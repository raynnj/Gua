package com.gua.app.core.protocol

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.util.Collections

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

    private fun makePresencePacket(name: String, liveStream: String? = null): DcPacket = DcPacket(
        v = 1,
        k = PacketKinds.PRESENCE,
        uid = "u_me",
        ts = 1_000L,
        d = json.toJsonObject(PresenceData(name = name, avatar = 1, joinedAt = 1_000L, liveStream = liveStream))
    )

    @Test
    fun priorityOrdering_sendsHighBeforeNormal() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val sentKinds = mutableListOf<String>()
        val sender = DataChannelSender(
            codec = codec,
            clockMs = { testScheduler.currentTime },
            dispatcher = dispatcher
        ) { raw ->
            sentKinds += codec.decode(raw).k
        }

        sender.start(backgroundScope)
        // Enqueue both before runCurrent() so HIGH and NORMAL sit in queues simultaneously
        assertTrue(sender.enqueue(makePresencePacket("P1"), SendPriority.NORMAL))
        assertTrue(sender.enqueue(makeChatPacket("c1"), SendPriority.HIGH))

        runCurrent()

        assertEquals(listOf(PacketKinds.CHAT, PacketKinds.PRESENCE), sentKinds)
        sender.stopAndJoin()
    }

    @Test
    fun enqueue_rejectedBeforeStartAndAfterStop() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val sent = mutableListOf<ByteArray>()
        val sender = DataChannelSender(
            codec = codec,
            clockMs = { testScheduler.currentTime },
            dispatcher = dispatcher
        ) { sent += it }

        // Stopped initially -> rejected
        assertFalse(sender.enqueue(makeChatPacket("before_start"), SendPriority.HIGH))

        sender.start(backgroundScope)
        assertTrue(sender.enqueue(makeChatPacket("while_running"), SendPriority.HIGH))
        runCurrent()
        assertEquals(1, sent.size)

        sender.stopAndJoin()
        // Stopped -> rejected
        assertFalse(sender.enqueue(makeChatPacket("after_stop"), SendPriority.HIGH))
        assertFalse(sender.enqueue(makePresencePacket("after_stop"), SendPriority.NORMAL))
        runCurrent()
        assertEquals(1, sent.size)
    }

    @Test
    fun waitWindow_wakesUpImmediatelyForSmallHighPacketThatFitsBudget() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val sentOrder = mutableListOf<Pair<Long, String>>()
        val initialChat = makeChatPacket("init", "x".repeat(150))
        val smallChat = makeChatPacket("urgent", "ok")
        val bigPresence = makePresencePacket("P".repeat(200), liveStream = "stream_12345")
        val initSize = codec.encode(initialChat).size
        val smallSize = codec.encode(smallChat).size
        val bigPresenceSize = codec.encode(bigPresence).size
        // Budget allows initialChat + smallChat and bigPresence alone, but NOT initialChat + bigPresence
        val byteBudget = initSize + smallSize + 10
        assertTrue(
            "Test setup requires bigPresenceSize($bigPresenceSize) <= byteBudget($byteBudget)",
            bigPresenceSize <= byteBudget
        )
        assertTrue(
            "Test setup requires initSize($initSize) + bigPresenceSize($bigPresenceSize) > byteBudget($byteBudget)",
            initSize + bigPresenceSize > byteBudget
        )

        val sender = DataChannelSender(
            codec = codec,
            maxBytesPerSec = byteBudget,
            maxPacketsPerSec = 30,
            clockMs = { testScheduler.currentTime },
            dispatcher = dispatcher
        ) { raw ->
            val pkt = codec.decode(raw)
            val label = if (pkt.k == PacketKinds.CHAT) {
                "chat:${json.fromJsonObject<ChatData>(pkt.d).id}"
            } else {
                "presence"
            }
            sentOrder += testScheduler.currentTime to label
        }

        sender.start(backgroundScope)
        assertTrue(sender.enqueue(initialChat, SendPriority.HIGH))
        assertTrue(sender.enqueue(bigPresence, SendPriority.NORMAL))
        runCurrent()

        // initialChat sent at t=0; bigPresence must wait for 1s window
        assertEquals(listOf(0L to "chat:init"), sentOrder)

        // At t=50ms, enqueue small HIGH chat packet — WaitWindow must wake and dispatch immediately!
        advanceTimeBy(50L)
        runCurrent()
        assertTrue(sender.enqueue(smallChat, SendPriority.HIGH))
        runCurrent()

        assertEquals(listOf(0L to "chat:init", 50L to "chat:urgent"), sentOrder)

        // After 1s window slides past t=0, bigPresence is dispatched
        advanceTimeBy(1_000L)
        runCurrent()
        assertEquals(3, sentOrder.size)
        assertEquals("presence", sentOrder.last().second)
        sender.stopAndJoin()
    }

    @Test
    fun presenceCoalescing_replacesStalePresenceInNormalQueue() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val sentNames = mutableListOf<String>()
        val sender = DataChannelSender(
            codec = codec,
            clockMs = { testScheduler.currentTime },
            dispatcher = dispatcher
        ) { raw ->
            val pkt = codec.decode(raw)
            if (pkt.k == PacketKinds.PRESENCE) {
                sentNames += json.fromJsonObject<PresenceData>(pkt.d).name
            }
        }

        sender.start(backgroundScope)
        assertTrue(sender.enqueue(makePresencePacket("Old1"), SendPriority.NORMAL))
        assertTrue(sender.enqueue(makePresencePacket("Old2"), SendPriority.NORMAL))
        assertTrue(sender.enqueue(makePresencePacket("Latest"), SendPriority.NORMAL))

        runCurrent()

        assertEquals(listOf("Latest"), sentNames)
        sender.stopAndJoin()
    }

    @Test
    fun rateLimits_enforce30PacketsPerSecAnd20KBPerSec() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)

        // 1) 30 packets/sec cap
        val pktTimes = mutableListOf<Long>()
        val senderCount = DataChannelSender(
            codec = codec,
            clockMs = { testScheduler.currentTime },
            dispatcher = dispatcher
        ) { pktTimes += testScheduler.currentTime }

        senderCount.start(backgroundScope)
        repeat(35) { idx ->
            assertTrue(senderCount.enqueue(makeChatPacket("c_$idx", "a"), SendPriority.HIGH))
        }
        runCurrent()
        assertEquals(30, pktTimes.size)
        assertTrue(pktTimes.all { it == 0L })

        advanceTimeBy(1_000L)
        runCurrent()
        assertEquals(35, pktTimes.size)
        assertTrue(pktTimes.drop(30).all { it >= 1_000L })
        senderCount.stopAndJoin()

        // 2) 20 KB/sec byte cap (~800B per packet => at most 25 packets in first 1s window)
        val byteTimes = mutableListOf<Pair<Long, Int>>()
        val senderBytes = DataChannelSender(
            codec = codec,
            maxBytesPerSec = 20 * 1024,
            maxPacketsPerSec = 100,
            clockMs = { testScheduler.currentTime },
            dispatcher = dispatcher
        ) { raw -> byteTimes += testScheduler.currentTime to raw.size }

        senderBytes.start(backgroundScope)
        val bigText = "x".repeat(650)
        repeat(30) { idx ->
            assertTrue(senderBytes.enqueue(makeChatPacket("b_$idx", bigText), SendPriority.HIGH))
        }
        runCurrent()

        val firstWindowBytes = byteTimes.filter { it.first < 1_000L }.sumOf { it.second }
        assertTrue("First 1s window bytes $firstWindowBytes must be <= 20480", firstWindowBytes <= 20 * 1024)
        assertTrue("Should throttle before all 30 packets sent", byteTimes.size < 30)

        advanceTimeBy(1_000L)
        runCurrent()
        assertEquals(30, byteTimes.size)
        senderBytes.stopAndJoin()
    }

    @Test
    fun oversizedPacketRejected_andTransmitExceptionDoesNotKillWorker() = runTest {
        val dispatcher = StandardTestDispatcher(testScheduler)
        val delivered = mutableListOf<String>()
        var attempts = 0
        // Also tests default monotonic clock fallback on JVM without Robolectric
        val sender = DataChannelSender(
            codec = codec,
            dispatcher = dispatcher
        ) { raw ->
            attempts++
            if (attempts == 1) {
                throw IllegalStateException("simulated native send failure")
            }
            delivered += json.fromJsonObject<ChatData>(codec.decode(raw).d).id
        }

        sender.start(backgroundScope)

        // > 900B packet rejected
        val oversized = makeChatPacket("huge", "a".repeat(900))
        assertFalse(sender.enqueue(oversized, SendPriority.HIGH))

        assertTrue(sender.enqueue(makeChatPacket("first_fails"), SendPriority.HIGH))
        assertTrue(sender.enqueue(makeChatPacket("second_succeeds"), SendPriority.HIGH))
        runCurrent()

        assertEquals(2, attempts)
        assertEquals(listOf("second_succeeds"), delivered)
        sender.stopAndJoin()
    }

    @Test
    fun concurrentEnqueueAndStop_onDefaultDispatcherIsThreadSafe() = runBlocking {
        val sent = Collections.synchronizedList(mutableListOf<Int>())
        val sender = DataChannelSender(codec = codec) { raw ->
            sent += raw.size
        }
        sender.start(this)
        val producers = (1..4).map { worker ->
            launch(Dispatchers.Default) {
                repeat(40) { idx ->
                    sender.enqueue(makeChatPacket("w${worker}_$idx", "msg"), SendPriority.HIGH)
                    if (idx % 10 == 0) {
                        sender.enqueue(makePresencePacket("User$worker"), SendPriority.NORMAL)
                    }
                }
            }
        }
        delay(15L)
        sender.stopAndJoin()
        producers.forEach { it.join() }

        val countAfterStop = sent.size
        delay(30L)
        assertEquals("No packets may be transmitted after stopAndJoin()", countAfterStop, sent.size)
        assertFalse(sender.enqueue(makeChatPacket("post_stop"), SendPriority.HIGH))
    }
}
