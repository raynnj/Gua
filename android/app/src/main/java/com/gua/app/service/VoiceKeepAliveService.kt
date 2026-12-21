package com.gua.app.service

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import com.gua.app.MainActivity

/**
 * 房间语音后台保活前台服务：
 * - 进房时启动，退房时立即停止，防止后台空跑
 * - 通知栏提供一键闭麦/开麦与退房操作
 * - 运行中更新通知直接调用 NotificationManager.notify()，避免 Android 12-15 后台二次调 startForegroundService/startForeground(MICROPHONE) 触发系统限制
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
                isServiceRunning = false
                onLeaveRoomAction?.invoke()
                runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
                stopSelf()
                return START_NOT_STICKY
            }
            ACTION_STOP -> {
                isServiceRunning = false
                runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
                stopSelf()
                return START_NOT_STICKY
            }
            else -> {
                val roomCode = intent?.getStringExtra(EXTRA_ROOM_CODE).orEmpty()
                val micMuted = intent?.getBooleanExtra(EXTRA_MIC_MUTED, false) ?: false
                ensureChannel(this)
                val notification = buildNotification(this, roomCode, micMuted)
                try {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                        startForeground(
                            NOTIFICATION_ID,
                            notification,
                            ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE or
                                ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK
                        )
                    } else {
                        startForeground(NOTIFICATION_ID, notification)
                    }
                    isServiceRunning = true
                } catch (_: SecurityException) {
                    isServiceRunning = false
                    stopSelf()
                } catch (_: IllegalStateException) {
                    // Android 12+ ForegroundServiceStartNotAllowedException 继承自 IllegalStateException
                    isServiceRunning = false
                    stopSelf()
                }
            }
        }
        return START_NOT_STICKY
    }

    override fun onDestroy() {
        isServiceRunning = false
        super.onDestroy()
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        isServiceRunning = false
        onLeaveRoomAction?.invoke()
        runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
        stopSelf()
        super.onTaskRemoved(rootIntent)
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
        @Volatile private var isServiceRunning: Boolean = false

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
         * 进房成功时启动前台服务；若已在运行，仅通过 NotificationManager 刷新通知，绝不再次调用 startForegroundService。
         */
        fun start(context: Context, roomCode: String, micMuted: Boolean) {
            if (isServiceRunning) {
                updateNotification(context, roomCode, micMuted)
                return
            }
            val intent = Intent(context, VoiceKeepAliveService::class.java).apply {
                action = ACTION_START
                putExtra(EXTRA_ROOM_CODE, roomCode)
                putExtra(EXTRA_MIC_MUTED, micMuted)
            }
            try {
                ContextCompat.startForegroundService(context, intent)
            } catch (_: SecurityException) {
                // 缺少前台服务权限时静默降级，不崩溃
            } catch (_: IllegalStateException) {
                // 后台启动受限时静默降级，不崩溃
            }
        }

        /**
         * 运行中刷新麦克风状态通知：直接通过 NotificationManager.notify() 更新，
         * 避免在后台（如点击通知栏闭麦按钮时）调用 startForegroundService/startForeground(MICROPHONE) 触发系统限制。
         */
        fun updateNotification(context: Context, roomCode: String, micMuted: Boolean) {
            if (!isServiceRunning) return
            val appCtx = context.applicationContext
            ensureChannel(appCtx)
            val manager = appCtx.getSystemService(NotificationManager::class.java) ?: return
            runCatching {
                manager.notify(NOTIFICATION_ID, buildNotification(appCtx, roomCode, micMuted))
            }
        }

        fun stop(context: Context) {
            isServiceRunning = false
            runCatching {
                context.stopService(Intent(context, VoiceKeepAliveService::class.java))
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
