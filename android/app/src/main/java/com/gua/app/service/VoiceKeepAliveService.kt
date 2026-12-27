package com.gua.app.service

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import com.gua.app.GuaApplication
import com.gua.app.MainActivity
import kotlinx.coroutines.launch

/**
 * 房间语音后台保活前台服务（纯保活壳，服从 L3 房间会话状态机驱动）：
 * - minSdk = 33 (Android 13+)，固定声明 microphone|mediaPlayback 前台服务类型
 * - 点击通知栏「退房」仅通知会话层发起退房，等待 leaveRoom() 清理完毕后再由会话层统一 stop()，避免后台提前杀服务导致 leaveChannel 中断
 * - 运行中更新通知直接走 NotificationManager.notify()，并缓存最新期望状态消除 start() 与 updateNotification() 之间的启动竞态
 */
class VoiceKeepAliveService : Service() {

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_TOGGLE_MIC -> {
                onToggleMicAction?.invoke()
                return START_NOT_STICKY
            }
            ACTION_LEAVE_ROOM -> {
                val leaveCb = onLeaveRoomAction
                if (leaveCb != null) {
                    // 交由 RoomViewModel.leaveRoom() 在完成 leaveChannel() 后统一调用 VoiceKeepAliveService.stop()
                    leaveCb.invoke()
                } else {
                    // 孤儿态兜底：ViewModel 已不存在时由进程级 appCleanupScope 离房后再停服务
                    fallbackLeaveAndStop()
                }
                return START_NOT_STICKY
            }
            ACTION_STOP -> {
                markStopped()
                runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
                stopSelf()
                return START_NOT_STICKY
            }
            else -> {
                val (roomCode, micMuted) = synchronized(stateLock) {
                    val fallbackRoom = intent?.getStringExtra(EXTRA_ROOM_CODE).orEmpty()
                    val fallbackMuted = intent?.getBooleanExtra(EXTRA_MIC_MUTED, false) ?: false
                    Pair(
                        desiredRoomCode.ifEmpty { fallbackRoom },
                        if (desiredRoomCode.isNotEmpty()) desiredMicMuted else fallbackMuted
                    )
                }
                ensureChannel(this)
                val notification = buildNotification(this, roomCode, micMuted)
                try {
                    startForeground(
                        NOTIFICATION_ID,
                        notification,
                        ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE or
                            ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK
                    )
                    val postAction = synchronized(stateLock) {
                        if (!desiredRunning) {
                            desiredRunning = false
                            startRequested = false
                            isServiceForeground = false
                            null
                        } else {
                            isServiceForeground = true
                            val latestRoom = desiredRoomCode.ifEmpty { roomCode }
                            val latestMuted = desiredMicMuted
                            if (latestRoom != roomCode || latestMuted != micMuted) {
                                Pair(latestRoom, latestMuted)
                            } else {
                                Pair("", latestMuted) // marker: no refresh needed
                            }
                        }
                    }
                    if (postAction == null) {
                        // 若在 startForegroundService 异步派发或 startForeground 执行期间已调用 stop()，满足前台契约后立刻退出
                        runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
                        stopSelf()
                    } else if (postAction.first.isNotEmpty()) {
                        postNotificationUpdate(this, postAction.first, postAction.second)
                    }
                } catch (_: SecurityException) {
                    markStopped()
                    stopSelf()
                } catch (_: IllegalStateException) {
                    markStopped()
                    stopSelf()
                } catch (_: IllegalArgumentException) {
                    markStopped()
                    stopSelf()
                }
            }
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        markStopped()
        super.onDestroy()
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        val leaveCb = onLeaveRoomAction
        if (leaveCb != null) {
            leaveCb.invoke()
        } else {
            fallbackLeaveAndStop()
        }
        super.onTaskRemoved(rootIntent)
    }

    private fun fallbackLeaveAndStop() {
        markStopped()
        val guaApp = application as? GuaApplication
        if (guaApp != null) {
            guaApp.appCleanupScope.launch {
                runCatching { guaApp.rtcVoiceEngine.leaveRoom() }
                runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
                stopSelf()
            }
        } else {
            runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
            stopSelf()
        }
    }

    companion object {
        private const val CHANNEL_ID = "gua_voice_keepalive"
        private const val NOTIFICATION_ID = 1001
        private const val EXTRA_ROOM_CODE = "room_code"
        private const val EXTRA_MIC_MUTED = "mic_muted"
        private const val ACTION_START = "com.gua.app.action.START_VOICE"
        private const val ACTION_TOGGLE_MIC = "com.gua.app.action.TOGGLE_MIC"
        private const val ACTION_LEAVE_ROOM = "com.gua.app.action.LEAVE_ROOM"
        private const val ACTION_STOP = "com.gua.app.action.STOP_VOICE"

        private val callbackLock = Any()
        private var callbackOwner: Any? = null
        @Volatile var onToggleMicAction: (() -> Unit)? = null
        @Volatile var onLeaveRoomAction: (() -> Unit)? = null

        private val stateLock = Any()
        private var activeSessionToken: Long = 0L
        private var desiredRunning: Boolean = false
        private var startRequested: Boolean = false
        private var isServiceForeground: Boolean = false
        private var desiredRoomCode: String = ""
        private var desiredMicMuted: Boolean = false

        private fun markStopped() {
            synchronized(stateLock) {
                desiredRunning = false
                startRequested = false
                isServiceForeground = false
            }
        }

        fun isActiveForSession(sessionToken: Long): Boolean = synchronized(stateLock) {
            desiredRunning && activeSessionToken == sessionToken && (isServiceForeground || startRequested)
        }

        fun registerCallbacks(
            owner: Any,
            onToggleMic: () -> Unit,
            onLeaveRoom: () -> Unit
        ) {
            synchronized(callbackLock) {
                callbackOwner = owner
                onToggleMicAction = onToggleMic
                onLeaveRoomAction = onLeaveRoom
            }
        }

        fun unregisterCallbacks(owner: Any) {
            synchronized(callbackLock) {
                if (callbackOwner === owner) {
                    callbackOwner = null
                    onToggleMicAction = null
                    onLeaveRoomAction = null
                }
            }
        }

        /**
         * 进房成功时启动前台服务；若已在运行则仅刷新通知，若启动指令已在途中则更新期望状态待 onStartCommand 生效。
         */
        fun start(context: Context, roomCode: String, micMuted: Boolean, sessionToken: Long = 0L) {
            val shouldStartForegroundService: Boolean
            val shouldNotifyNow: Boolean
            synchronized(stateLock) {
                if (sessionToken != 0L) {
                    activeSessionToken = sessionToken
                }
                desiredRoomCode = roomCode
                desiredMicMuted = micMuted
                desiredRunning = true
                if (isServiceForeground) {
                    shouldStartForegroundService = false
                    shouldNotifyNow = true
                } else if (startRequested) {
                    shouldStartForegroundService = false
                    shouldNotifyNow = false
                } else {
                    startRequested = true
                    shouldStartForegroundService = true
                    shouldNotifyNow = false
                }
            }
            if (shouldNotifyNow) {
                postNotificationUpdate(context, roomCode, micMuted)
                return
            }
            if (!shouldStartForegroundService) return

            val intent = Intent(context, VoiceKeepAliveService::class.java).apply {
                action = ACTION_START
                putExtra(EXTRA_ROOM_CODE, roomCode)
                putExtra(EXTRA_MIC_MUTED, micMuted)
            }
            try {
                ContextCompat.startForegroundService(context, intent)
            } catch (_: SecurityException) {
                markStopped()
            } catch (_: IllegalStateException) {
                markStopped()
            }
        }

        /**
         * 运行中刷新麦克风状态通知：直接通过 NotificationManager.notify() 更新；
         * 若服务尚在启动途中，仅更新期望状态，待 onStartCommand 立即以最新状态展示。
         */
        fun updateNotification(context: Context, roomCode: String, micMuted: Boolean, sessionToken: Long? = null) {
            val shouldNotifyNow = synchronized(stateLock) {
                if (!desiredRunning) return
                if (sessionToken != null && activeSessionToken != sessionToken) return
                desiredRoomCode = roomCode
                desiredMicMuted = micMuted
                isServiceForeground
            }
            if (shouldNotifyNow) {
                postNotificationUpdate(context, roomCode, micMuted)
            }
        }

        fun stop(context: Context, expectedSessionToken: Long? = null) {
            val shouldStop = synchronized(stateLock) {
                if (expectedSessionToken != null && activeSessionToken != expectedSessionToken) {
                    false
                } else {
                    desiredRunning = false
                    startRequested = false
                    isServiceForeground = false
                    true
                }
            }
            if (!shouldStop) return
            runCatching {
                context.stopService(Intent(context, VoiceKeepAliveService::class.java))
            }
        }

        private fun postNotificationUpdate(context: Context, roomCode: String, micMuted: Boolean) {
            val appCtx = context.applicationContext
            ensureChannel(appCtx)
            val manager = appCtx.getSystemService(NotificationManager::class.java) ?: return
            runCatching {
                manager.notify(NOTIFICATION_ID, buildNotification(appCtx, roomCode, micMuted))
            }
        }

        private fun ensureChannel(context: Context) {
            val manager = context.getSystemService(NotificationManager::class.java) ?: return
            if (manager.getNotificationChannel(CHANNEL_ID) == null) {
                val channel = NotificationChannel(
                    CHANNEL_ID,
                    "语音通话",
                    NotificationManager.IMPORTANCE_LOW
                ).apply {
                    description = "保持房间语音在后台正常运行"
                    setShowBadge(false)
                }
                manager.createNotificationChannel(channel)
            }
        }

        private fun buildNotification(context: Context, roomCode: String, micMuted: Boolean): Notification {
            val openIntent = PendingIntent.getActivity(
                context,
                0,
                Intent(context, MainActivity::class.java).apply {
                    flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
                },
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
            )

            val toggleMicIntent = PendingIntent.getService(
                context,
                1,
                Intent(context, VoiceKeepAliveService::class.java).setAction(ACTION_TOGGLE_MIC),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
            )

            val leaveIntent = PendingIntent.getService(
                context,
                2,
                Intent(context, VoiceKeepAliveService::class.java).setAction(ACTION_LEAVE_ROOM),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT
            )

            return NotificationCompat.Builder(context, CHANNEL_ID)
                .setSmallIcon(android.R.drawable.ic_btn_speak_now)
                .setContentTitle("正在房间 $roomCode 语音中")
                .setContentText(if (micMuted) "麦克风已关闭" else "麦克风已开启")
                .setOngoing(true)
                .setContentIntent(openIntent)
                .addAction(0, if (micMuted) "开麦" else "闭麦", toggleMicIntent)
                .addAction(0, "退房", leaveIntent)
                .build()
        }
    }
}
