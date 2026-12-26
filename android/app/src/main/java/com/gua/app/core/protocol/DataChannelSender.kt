package com.gua.app.core.protocol

import android.os.SystemClock
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import java.util.ArrayDeque
import kotlin.math.max

enum class SendPriority {
    HIGH,   // 实时 chat
    NORMAL  // presence 心跳
}

internal object MonotonicClock {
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
    private val clockMs: () -> Long = { MonotonicClock.nowMs() },
    private val dispatcher: CoroutineDispatcher = Dispatchers.Default,
    private val transmit: suspend (ByteArray) -> Unit
) {
    private data class QueuedPacket(
        val kind: String,
        val bytes: ByteArray,
        val priority: SendPriority
    )

    private sealed interface DispatchAction {
        data object Empty : DispatchAction
        data class Send(val packet: QueuedPacket) : DispatchAction
        data class WaitWindow(val delayMs: Long) : DispatchAction
    }

    private val lock = Any()
    private val highQueue = ArrayDeque<QueuedPacket>()
    private val normalQueue = ArrayDeque<QueuedPacket>()
    private val recentWindow = ArrayDeque<Pair<Long, Int>>()
    private val wakeup = Channel<Unit>(Channel.CONFLATED)

    @Volatile private var running: Boolean = false
    private var workerJob: Job? = null

    fun start(scope: CoroutineScope) {
        synchronized(lock) {
            if (running && workerJob?.isActive == true) return
            running = true
            workerJob = scope.launch(dispatcher) {
                while (isActive && running) {
                    when (val action = selectNextAction()) {
                        DispatchAction.Empty -> {
                            wakeup.receive()
                        }
                        is DispatchAction.WaitWindow -> {
                            // 等待滑动窗口恢复期间允许新入队的小包（如 HIGH chat）立刻唤醒尝试发送
                            withTimeoutOrNull(action.delayMs) {
                                wakeup.receive()
                            }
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
                            synchronized(lock) {
                                if (running) {
                                    recentWindow.addLast(now to packet.bytes.size)
                                }
                            }
                        }
                    }
                }
            }
        }
        wakeup.trySend(Unit)
    }

    fun stop() {
        stopInternal()
    }

    suspend fun stopAndJoin() {
        stopInternal()?.join()
    }

    private fun stopInternal(): Job? {
        val jobToCancel: Job?
        synchronized(lock) {
            running = false
            jobToCancel = workerJob
            workerJob = null
            highQueue.clear()
            normalQueue.clear()
            recentWindow.clear()
        }
        jobToCancel?.cancel()
        return jobToCancel
    }

    /**
     * 入队发包；若发送器未运行或单包超过 900 B 直接拒绝返回 false。
     */
    fun enqueue(packet: DcPacket, priority: SendPriority): Boolean {
        if (!running) return false
        val bytes = codec.encode(packet)
        if (bytes.size > MessageValidator.MAX_PACKET_BYTES) {
            return false
        }
        val item = QueuedPacket(packet.k, bytes, priority)
        val accepted = synchronized(lock) {
            if (!running) return@synchronized false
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
            }
            true
        }
        if (accepted) {
            wakeup.trySend(Unit)
        }
        return accepted
    }

    private fun selectNextAction(): DispatchAction {
        val now = clockMs()
        return synchronized(lock) {
            if (!running) return@synchronized DispatchAction.Empty
            while (recentWindow.isNotEmpty() && now - recentWindow.first.first >= 1000L) {
                recentWindow.removeFirst()
            }
            val usedBytes = recentWindow.sumOf { it.second }
            val usedPackets = recentWindow.size

            val candidateQueue = when {
                highQueue.isNotEmpty() -> highQueue
                normalQueue.isNotEmpty() -> normalQueue
                else -> return@synchronized DispatchAction.Empty
            }
            val candidate = candidateQueue.peekFirst() ?: return@synchronized DispatchAction.Empty

            val overBytes = usedBytes + candidate.bytes.size > maxBytesPerSec
            val overCount = usedPackets + 1 > maxPacketsPerSec
            if (!overBytes && !overCount) {
                DispatchAction.Send(candidateQueue.pollFirst()!!)
            } else {
                val windowWait = if (recentWindow.isNotEmpty()) {
                    max(10L, 1000L - (now - recentWindow.first.first))
                } else {
                    10L
                }
                DispatchAction.WaitWindow(windowWait)
            }
        }
    }
}
