package com.gua.app.core.protocol

import android.os.SystemClock
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import java.util.ArrayDeque
import kotlin.math.max

enum class SendPriority {
    HIGH,   // 实时 chat
    NORMAL, // presence 心跳 & sync_req
    LOW     // sync_res 历史补发批次
}

private object MonotonicClock {
    private val useAndroidClock: Boolean = try {
        SystemClock.elapsedRealtime()
        true
    } catch (_: Throwable) {
        false
    }

    fun nowMs(): Long = if (useAndroidClock) {
        SystemClock.elapsedRealtime()
    } else {
        System.nanoTime() / 1_000_000L
    }
}

/**
 * 单一优先级限速发包队列。
 * 保守限制在 20 KB/s、30 包/秒以内，单包硬上限 900 B，不进行消息分片。
 */
class DataChannelSender(
    private val codec: PacketCodec = JsonPacketCodec(),
    private val maxBytesPerSec: Int = 20 * 1024,
    private val maxPacketsPerSec: Int = 30,
    private val lowPrioritySpacingMs: Long = 50L,
    private val clockMs: () -> Long = { MonotonicClock.nowMs() },
    private val transmit: (ByteArray) -> Unit
) {
    private data class QueuedPacket(
        val kind: String,
        val bytes: ByteArray,
        val priority: SendPriority
    )

    private sealed interface DispatchAction {
        data object Empty : DispatchAction
        data class Send(val packet: QueuedPacket) : DispatchAction
        data class WaitLowSpacing(val delayMs: Long) : DispatchAction
        data class WaitWindow(val delayMs: Long) : DispatchAction
    }

    private val lock = Any()
    private val highQueue = ArrayDeque<QueuedPacket>()
    private val normalQueue = ArrayDeque<QueuedPacket>()
    private val lowQueue = ArrayDeque<QueuedPacket>()
    private val wakeup = Channel<Unit>(Channel.CONFLATED)

    private val recentWindow = ArrayDeque<Pair<Long, Int>>()
    private var hasSentLow = false
    private var lastLowSendMs = 0L
    private var workerJob: Job? = null

    fun start(scope: CoroutineScope) {
        if (workerJob?.isActive == true) return
        workerJob = scope.launch {
            while (isActive) {
                when (val action = selectNextAction()) {
                    DispatchAction.Empty -> {
                        wakeup.receive()
                    }
                    is DispatchAction.WaitLowSpacing -> {
                        // LOW 间隔等待期间允许新入队的 HIGH / NORMAL 包立刻唤醒并抢占发送
                        withTimeoutOrNull(action.delayMs) {
                            wakeup.receive()
                        }
                    }
                    is DispatchAction.WaitWindow -> {
                        delay(action.delayMs)
                    }
                    is DispatchAction.Send -> {
                        val packet = action.packet
                        try {
                            transmit(packet.bytes)
                        } catch (ce: CancellationException) {
                            throw ce
                        } catch (_: Throwable) {
                            // 底层发包异常不得终止发包协程
                        }
                        val now = clockMs()
                        recentWindow.addLast(now to packet.bytes.size)
                        if (packet.priority == SendPriority.LOW) {
                            hasSentLow = true
                            lastLowSendMs = now
                        }
                    }
                }
            }
        }
    }

    fun stop() {
        workerJob?.cancel()
        workerJob = null
        synchronized(lock) {
            highQueue.clear()
            normalQueue.clear()
            lowQueue.clear()
        }
        recentWindow.clear()
        hasSentLow = false
        lastLowSendMs = 0L
    }

    /**
     * 入队发包；若单包超过 900 B 直接拒绝返回 false。
     */
    fun enqueue(packet: DcPacket, priority: SendPriority): Boolean {
        val bytes = codec.encode(packet)
        if (bytes.size > MessageValidator.MAX_PACKET_BYTES) {
            return false
        }
        val item = QueuedPacket(packet.k, bytes, priority)
        synchronized(lock) {
            when (priority) {
                SendPriority.HIGH -> highQueue.addLast(item)
                SendPriority.NORMAL -> {
                    // 队列中若已有旧 presence 心跳，直接替换为最新一条防止堆积
                    if (packet.k == PacketKinds.PRESENCE) {
                        val it = normalQueue.iterator()
                        while (it.hasNext()) {
                            if (it.next().kind == PacketKinds.PRESENCE) it.remove()
                        }
                    }
                    normalQueue.addLast(item)
                }
                SendPriority.LOW -> lowQueue.addLast(item)
            }
        }
        wakeup.trySend(Unit)
        return true
    }

    private fun selectNextAction(): DispatchAction {
        val now = clockMs()
        while (recentWindow.isNotEmpty() && now - recentWindow.first.first >= 1000L) {
            recentWindow.removeFirst()
        }
        val usedBytes = recentWindow.sumOf { it.second }
        val usedPackets = recentWindow.size

        return synchronized(lock) {
            val candidateQueue = when {
                highQueue.isNotEmpty() -> highQueue
                normalQueue.isNotEmpty() -> normalQueue
                lowQueue.isNotEmpty() -> lowQueue
                else -> return@synchronized DispatchAction.Empty
            }
            val candidate = candidateQueue.peekFirst() ?: return@synchronized DispatchAction.Empty

            val overBytes = usedBytes + candidate.bytes.size > maxBytesPerSec
            val overCount = usedPackets + 1 > maxPacketsPerSec
            val windowWait = if ((overBytes || overCount) && recentWindow.isNotEmpty()) {
                max(10L, 1000L - (now - recentWindow.first.first))
            } else {
                0L
            }

            val lowDelay = if (candidate.priority == SendPriority.LOW && hasSentLow) {
                max(0L, lowPrioritySpacingMs - (now - lastLowSendMs))
            } else {
                0L
            }

            if (!overBytes && !overCount && lowDelay == 0L) {
                DispatchAction.Send(candidateQueue.pollFirst()!!)
            } else if (!overBytes && !overCount && lowDelay > 0L) {
                DispatchAction.WaitLowSpacing(lowDelay)
            } else {
                DispatchAction.WaitWindow(max(windowWait, lowDelay).coerceAtLeast(10L))
            }
        }
    }
}
