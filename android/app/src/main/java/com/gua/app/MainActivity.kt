package com.gua.app

import android.Manifest
import android.content.Intent
import android.content.pm.ActivityInfo
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Bundle
import android.provider.Settings
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import androidx.core.view.WindowCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.WindowInsetsControllerCompat
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.gua.app.ui.join.JoinScreen
import com.gua.app.ui.room.RoomScreen
import com.gua.app.ui.room.RoomViewModel
import com.gua.app.ui.theme.GuaTheme

class MainActivity : ComponentActivity() {

    private val viewModel: RoomViewModel by viewModels()

    private val permissionLauncher = registerForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions()
    ) { results ->
        val micGranted = results[Manifest.permission.RECORD_AUDIO] == true || hasMicPermission()
        val room = viewModel.consumePendingRoomToJoin()
        if (micGranted && room != null) {
            viewModel.enterRoom(room)
        } else if (!micGranted) {
            val permanentlyDenied = !ActivityCompat.shouldShowRequestPermissionRationale(
                this,
                Manifest.permission.RECORD_AUDIO
            )
            if (permanentlyDenied) {
                Toast.makeText(this, "请在系统设置中开启麦克风权限", Toast.LENGTH_LONG).show()
                runCatching {
                    val intent = Intent(
                        Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                        Uri.fromParts("package", packageName, null)
                    )
                    startActivity(intent)
                }
            } else {
                Toast.makeText(this, "需要麦克风权限才能进入语音房间", Toast.LENGTH_SHORT).show()
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()

        setContent {
            GuaTheme {
                val state by viewModel.uiState.collectAsStateWithLifecycle()

                LaunchedEffect(state.isLandscapeFullscreen) {
                    requestedOrientation = if (state.isLandscapeFullscreen) {
                        ActivityInfo.SCREEN_ORIENTATION_SENSOR_LANDSCAPE
                    } else {
                        ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED
                    }
                    val insetsController = WindowCompat.getInsetsController(window, window.decorView)
                    insetsController.systemBarsBehavior =
                        WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
                    if (state.isLandscapeFullscreen) {
                        insetsController.hide(WindowInsetsCompat.Type.systemBars())
                    } else {
                        insetsController.show(WindowInsetsCompat.Type.systemBars())
                    }
                }

                LaunchedEffect(state.toastMessage) {
                    val msg = state.toastMessage
                    if (!msg.isNullOrBlank()) {
                        Toast.makeText(this@MainActivity, msg, Toast.LENGTH_SHORT).show()
                        viewModel.consumeToast()
                    }
                }

                if (state.lifecycleState == com.gua.app.ui.room.RoomLifecycleState.IDLE ||
                    state.lifecycleState == com.gua.app.ui.room.RoomLifecycleState.ENTERING
                ) {
                    JoinScreen(
                        nickname = state.profile.nickname,
                        avatarId = state.profile.avatarId,
                        joinMicEnabled = state.profile.joinMicEnabled,
                        isEntering = state.lifecycleState == com.gua.app.ui.room.RoomLifecycleState.ENTERING,
                        onNicknameChange = viewModel::updateNickname,
                        onAvatarSelect = viewModel::updateAvatarId,
                        onJoinMicToggle = viewModel::updateJoinMicEnabled,
                        onEnterRoom = { roomCode -> requestPermissionsAndJoin(roomCode) }
                    )
                } else {
                    RoomScreen(
                        state = state,
                        onLeaveRoom = viewModel::leaveRoom,
                        onReconnectVoice = viewModel::reconnectVoice,
                        onToggleMic = viewModel::toggleMic,
                        onToggleDeafen = viewModel::toggleDeafen,
                        onMemberClick = viewModel::watchStreamer,
                        onCloseLive = viewModel::stopWatchingLive,
                        onRetryLivePlayback = viewModel::retryLivePlayback,
                        onAttachSurface = viewModel::attachVideoSurface,
                        onSurfaceChanged = viewModel::onVideoSurfaceChanged,
                        onDetachSurface = viewModel::detachVideoSurface,
                        onSetFullscreen = viewModel::setLandscapeFullscreen,
                        onLiveVolumeChange = viewModel::setLiveVolume,
                        onToggleLiveMute = viewModel::toggleLiveMute,
                        onVoiceVolumeChange = viewModel::setVoiceVolume,
                        onToggleDanmaku = viewModel::toggleDanmaku,
                        onSendText = viewModel::sendTextMessage,
                        onPickFile = viewModel::sendFileFromUri,
                        onCancelUpload = viewModel::cancelUpload,
                        onToggleBroadcast = viewModel::toggleMyLiveBroadcast,
                        getFreshCredentials = viewModel::fetchFreshBroadcastCredentials,
                        resolveMediaUrl = viewModel::resolveMediaUrl,
                        gameWebOutbound = viewModel.gameWebOutbound,
                        onCreateGame = viewModel::createGameSubRoom,
                        onJoinGameTable = viewModel::joinGameSubRoom,
                        onLeaveGameSubRoom = viewModel::leaveGameSubRoom,
                        onToggleGameSfxMute = viewModel::toggleGameSfxMuted,
                        onGameWebMessage = viewModel::handleGameWebMessage,
                        onSendSubRoomChat = viewModel::sendSubRoomChat
                    )
                }
            }
        }
    }

    private var notificationPermissionPrompted: Boolean = false

    override fun onStart() {
        super.onStart()
        viewModel.ensureVoiceKeepAliveRunning()
    }

    private fun hasMicPermission(): Boolean =
        ContextCompat.checkSelfPermission(this, Manifest.permission.RECORD_AUDIO) ==
            PackageManager.PERMISSION_GRANTED

    private fun requestPermissionsAndJoin(roomCode: String) {
        if (viewModel.uiState.value.lifecycleState != com.gua.app.ui.room.RoomLifecycleState.IDLE) return
        val needed = mutableListOf<String>()
        if (!hasMicPermission()) {
            needed += Manifest.permission.RECORD_AUDIO
        }
        if (!notificationPermissionPrompted &&
            ContextCompat.checkSelfPermission(this, Manifest.permission.POST_NOTIFICATIONS) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            needed += Manifest.permission.POST_NOTIFICATIONS
            notificationPermissionPrompted = true
        }
        if (needed.isEmpty()) {
            viewModel.enterRoom(roomCode)
        } else {
            viewModel.setPendingRoomToJoin(roomCode)
            permissionLauncher.launch(needed.toTypedArray())
        }
    }
}
