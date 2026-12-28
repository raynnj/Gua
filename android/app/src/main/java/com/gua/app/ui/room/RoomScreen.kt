package com.gua.app.ui.room

import android.content.Intent
import android.net.Uri
import android.view.Surface
import android.view.SurfaceHolder
import android.view.SurfaceView
import androidx.activity.compose.BackHandler
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.aspectRatio
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items as gridItems
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.rounded.ArrowBack
import androidx.compose.material.icons.automirrored.rounded.Send
import androidx.compose.material.icons.automirrored.rounded.VolumeOff
import androidx.compose.material.icons.automirrored.rounded.VolumeUp
import androidx.compose.material.icons.rounded.Add
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.Description
import androidx.compose.material.icons.rounded.Fullscreen
import androidx.compose.material.icons.rounded.Headset
import androidx.compose.material.icons.rounded.HeadsetOff
import androidx.compose.material.icons.rounded.Image
import androidx.compose.material.icons.rounded.Mic
import androidx.compose.material.icons.rounded.MicOff
import androidx.compose.material.icons.rounded.SentimentSatisfiedAlt
import androidx.compose.material.icons.rounded.Tune
import androidx.compose.material.icons.rounded.Videocam
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.rotate
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import coil.compose.AsyncImage
import com.gua.app.core.media.OssUploader
import com.gua.app.core.protocol.ChatItem
import com.gua.app.core.protocol.ChatTypes
import com.gua.app.core.protocol.FileBody
import com.gua.app.core.protocol.FileKinds
import com.gua.app.core.protocol.JsonPacketCodec
import com.gua.app.core.protocol.MessageValidator
import com.gua.app.core.protocol.TextBody
import com.gua.app.core.protocol.fromJsonObject
import com.gua.app.ui.components.CustomEmojiIcon
import com.gua.app.ui.components.CustomEmojis
import com.gua.app.ui.components.EmojiRichText
import com.gua.app.ui.components.FloatingVoiceRail
import com.gua.app.ui.components.InlineVideoAttachment
import com.gua.app.ui.components.ObsStreamSheet
import com.gua.app.ui.components.PresetAvatar
import com.gua.app.ui.components.VideoFullscreenDialog
import com.gua.app.ui.components.VoiceMemberUi
import com.gua.app.ui.theme.GuaColors
import java.text.SimpleDateFormat
import androidx.compose.material.icons.rounded.SportsEsports
import com.gua.app.core.game.ActiveGameTableUi
import com.gua.app.core.game.GameManifestEntry
import com.gua.app.ui.game.GamePickerSheet
import com.gua.app.ui.game.GameSubRoomScreen
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.SharedFlow
import java.util.Date
import java.util.Locale

private enum class BottomPanel { NONE, PLUS, EMOJI }

@Composable
fun RoomScreen(
    state: GuaUiState,
    onLeaveRoom: () -> Unit,
    onReconnectVoice: () -> Unit = {},
    onToggleMic: () -> Unit,
    onToggleDeafen: () -> Unit,
    onMemberClick: (VoiceMemberUi) -> Unit,
    onCloseLive: () -> Unit,
    onRetryLivePlayback: () -> Unit = {},
    onAttachSurface: (Surface?) -> Unit,
    onSurfaceChanged: () -> Unit = {},
    onDetachSurface: (Surface) -> Unit = { onAttachSurface(null) },
    onSetFullscreen: (Boolean) -> Unit,
    onLiveVolumeChange: (Float) -> Unit,
    onToggleLiveMute: () -> Unit,
    onVoiceVolumeChange: (Int) -> Unit,
    onToggleDanmaku: () -> Unit,
    onSendText: (String) -> Boolean,
    onPickFile: (android.net.Uri) -> Unit,
    onCancelUpload: () -> Unit,
    onToggleBroadcast: () -> Unit,
    getFreshCredentials: suspend () -> BroadcastCredentials? = { null },
    resolveMediaUrl: (String) -> String = { it },
    gameWebOutbound: SharedFlow<String> = MutableSharedFlow(),
    onCreateGame: (GameManifestEntry) -> Unit = {},
    onJoinGameTable: (ActiveGameTableUi) -> Unit = {},
    onLeaveGameSubRoom: () -> Unit = {},
    onToggleGameSfxMute: () -> Unit = {},
    onGameWebMessage: (String) -> Unit = {},
    onSendSubRoomChat: (String) -> Boolean = { false }
) {
    val isLeaving = state.lifecycleState == RoomLifecycleState.LEAVING

    val activeSubRoom = state.activeSubRoom
    if (!isLeaving && activeSubRoom != null) {
        GameSubRoomScreen(
            subRoom = activeSubRoom,
            subRoomMembers = state.subRoomMembers,
            chatMessages = state.subRoomChatMessages,
            micEnabled = state.micEnabled,
            deafened = state.deafened,
            outboundToWeb = gameWebOutbound,
            onWebMessage = onGameWebMessage,
            onSendSubRoomChat = onSendSubRoomChat,
            onToggleMic = onToggleMic,
            onToggleDeafen = onToggleDeafen,
            onToggleSfxMute = onToggleGameSfxMute,
            onLeaveSubRoom = onLeaveGameSubRoom
        )
        return
    }

    if (!isLeaving && state.isLandscapeFullscreen && state.watchingStream != null) {
        BackHandler { onSetFullscreen(false) }
        LandscapeLiveOverlay(
            state = state,
            onExitFullscreen = { onSetFullscreen(false) },
            onRetryPlayback = onRetryLivePlayback,
            onAttachSurface = onAttachSurface,
            onSurfaceChanged = onSurfaceChanged,
            onDetachSurface = onDetachSurface,
            onMemberClick = onMemberClick,
            onToggleDanmaku = onToggleDanmaku,
            onLiveVolumeChange = onLiveVolumeChange,
            onToggleMic = onToggleMic,
            onSendText = onSendText
        )
        return
    }

    var inputText by remember { mutableStateOf("") }
    var bottomPanel by remember { mutableStateOf(BottomPanel.NONE) }
    var railCollapsed by remember { mutableStateOf(false) }
    var mixerExpanded by remember { mutableStateOf(false) }
    var showObsSheet by remember { mutableStateOf(false) }
    var showGamePicker by remember { mutableStateOf(false) }
    var fullscreenVideo by remember { mutableStateOf<FileBody?>(null) }

    LaunchedEffect(isLeaving) {
        if (isLeaving) {
            bottomPanel = BottomPanel.NONE
            showObsSheet = false
            showGamePicker = false
            fullscreenVideo = null
        }
    }

    BackHandler {
        if (isLeaving) return@BackHandler
        when {
            fullscreenVideo != null -> fullscreenVideo = null
            showGamePicker -> showGamePicker = false
            showObsSheet -> showObsSheet = false
            bottomPanel != BottomPanel.NONE -> bottomPanel = BottomPanel.NONE
            else -> onLeaveRoom()
        }
    }

    val mediaPicker = rememberLauncherForActivityResult(ActivityResultContracts.PickVisualMedia()) { uri ->
        if (uri != null) onPickFile(uri)
    }
    val filePicker = rememberLauncherForActivityResult(ActivityResultContracts.GetContent()) { uri ->
        if (uri != null) onPickFile(uri)
    }

    val listState = rememberLazyListState()
    var lastRenderedCount by remember(state.currentRoomCode) { mutableIntStateOf(0) }
    var lastMessageId by remember(state.currentRoomCode) { mutableStateOf<String?>(null) }
    LaunchedEffect(state.messages.size, state.messages.lastOrNull()?.id) {
        val currentSize = state.messages.size
        val currentLast = state.messages.lastOrNull()
        if (currentSize == 0 || currentLast == null) {
            lastRenderedCount = 0
            lastMessageId = null
            return@LaunchedEffect
        }
        if (lastRenderedCount == 0) {
            listState.scrollToItem(state.messages.lastIndex)
        } else if (currentLast.id != lastMessageId) {
            val lastVisibleIdx = listState.layoutInfo.visibleItemsInfo.lastOrNull()?.index ?: -1
            val wasNearBottom = lastVisibleIdx >= (lastRenderedCount - 3).coerceAtLeast(0)
            val isSelfNewest = currentLast.uid == state.profile.uid
            if (wasNearBottom || isSelfNewest) {
                listState.animateScrollToItem(state.messages.lastIndex)
            }
        }
        lastRenderedCount = currentSize
        lastMessageId = currentLast.id
    }

    Box(modifier = Modifier.fillMaxSize()) {
        Column(
            modifier = Modifier
                .fillMaxSize()
                .background(GuaColors.Background)
                .statusBarsPadding()
                .navigationBarsPadding()
                .imePadding()
        ) {
        // 顶栏：左上返回退房 + 房间号/人数（无 # 头像）+ 右侧麦克风与闭耳
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .background(GuaColors.Surface)
                .border(width = 0.5.dp, color = GuaColors.Border)
                .padding(horizontal = 10.dp, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
                modifier = Modifier.weight(1f)
            ) {
                Box(
                    modifier = Modifier
                        .size(36.dp)
                        .clip(CircleShape)
                        .clickable { onLeaveRoom() },
                    contentAlignment = Alignment.Center
                ) {
                    Icon(
                        imageVector = Icons.AutoMirrored.Rounded.ArrowBack,
                        contentDescription = "退出房间",
                        tint = GuaColors.TextPrimary,
                        modifier = Modifier.size(21.dp)
                    )
                }

                Text(
                    text = state.currentRoomCode.orEmpty(),
                    color = GuaColors.TextPrimary,
                    fontSize = 16.sp,
                    fontWeight = FontWeight.SemiBold,
                    fontFamily = FontFamily.Monospace,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis
                )

                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(4.dp)
                ) {
                    Box(
                        modifier = Modifier
                            .size(6.dp)
                            .clip(CircleShape)
                            .background(
                                when (state.voiceConnectionState) {
                                    VoiceConnectionState.CONNECTED -> GuaColors.Speaking
                                    VoiceConnectionState.FAILED -> GuaColors.LiveRed
                                    else -> GuaColors.DeafenAmber
                                }
                            )
                    )
                    Text(
                        text = "${state.members.size}",
                        color = GuaColors.TextSecondary,
                        fontSize = 12.sp
                    )
                }

                if (state.voiceConnectionState == VoiceConnectionState.RECONNECTING) {
                    Text(
                        text = "正在重连…",
                        color = GuaColors.DeafenAmber,
                        fontSize = 12.sp,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis
                    )
                }
            }

            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                HeaderVoiceButton(
                    icon = if (state.micEnabled) Icons.Rounded.Mic else Icons.Rounded.MicOff,
                    activeAlert = !state.micEnabled,
                    alertColor = GuaColors.LiveRed,
                    onClick = onToggleMic
                )
                HeaderVoiceButton(
                    icon = if (state.deafened) Icons.Rounded.HeadsetOff else Icons.Rounded.Headset,
                    activeAlert = state.deafened,
                    alertColor = GuaColors.DeafenAmber,
                    onClick = onToggleDeafen
                )
            }
        }

        // 语音断链后的持久轻量状态条（仅在 FAILED 时展示，CONNECTED 完全隐藏）
        if (state.voiceConnectionState == VoiceConnectionState.FAILED) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(Color(0xFF2B1D20))
                    .border(0.5.dp, GuaColors.LiveRed.copy(alpha = 0.28f))
                    .padding(horizontal = 14.dp, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween
            ) {
                Text(
                    text = state.voiceErrorHint ?: "语音连接已断开",
                    color = Color(0xFFFCA5A5),
                    fontSize = 13.sp,
                    fontWeight = FontWeight.Medium
                )
                Box(
                    modifier = Modifier
                        .clip(RoundedCornerShape(10.dp))
                        .background(GuaColors.Accent)
                        .clickable { onReconnectVoice() }
                        .padding(horizontal = 12.dp, vertical = 5.dp),
                    contentAlignment = Alignment.Center
                ) {
                    Text(
                        text = "重新连接",
                        color = Color.White,
                        fontSize = 12.sp,
                        fontWeight = FontWeight.SemiBold
                    )
                }
            }
        }

        // 竖屏 16:9 直播画面（仅在点击观看某位主播时展开）
        if (state.watchingStream != null) {
            PortraitLiveSection(
                hostName = state.watchingHostName,
                liveVolume = state.profile.liveVolume,
                voiceVolume = state.profile.voiceVolume,
                liveMuted = state.liveMuted,
                playbackError = state.livePlaybackError,
                mixerExpanded = mixerExpanded,
                onAttachSurface = onAttachSurface,
                onSurfaceChanged = onSurfaceChanged,
                onDetachSurface = onDetachSurface,
                onRetryPlayback = onRetryLivePlayback,
                onToggleMixer = { mixerExpanded = !mixerExpanded },
                onLiveVolumeChange = onLiveVolumeChange,
                onVoiceVolumeChange = onVoiceVolumeChange,
                onToggleLiveMute = onToggleLiveMute,
                onEnterFullscreen = { onSetFullscreen(true) },
                onClose = {
                    mixerExpanded = false
                    onCloseLive()
                }
            )
        }

        // 中部消息区：右侧浮动语音列严格限定在本 Box 内，绝不遮挡底部输入框
        Box(
            modifier = Modifier
                .weight(1f)
                .fillMaxWidth()
        ) {
            LazyColumn(
                state = listState,
                modifier = Modifier.fillMaxSize(),
                contentPadding = PaddingValues(
                    start = 14.dp,
                    end = if (railCollapsed) 44.dp else 52.dp,
                    top = 14.dp,
                    bottom = 14.dp
                ),
                verticalArrangement = Arrangement.spacedBy(14.dp)
            ) {
                items(state.messages, key = { it.id }) { item ->
                    LeftAlignedMessageRow(
                        item = item,
                        isSelf = item.uid == state.profile.uid,
                        resolveMediaUrl = resolveMediaUrl,
                        onOpenFullscreenVideo = { fullscreenVideo = it }
                    )
                }
            }

            Column(
                modifier = Modifier
                    .align(Alignment.TopEnd)
                    .padding(top = 10.dp, end = 8.dp, bottom = 10.dp),
                horizontalAlignment = Alignment.End,
                verticalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                if (state.activeGameTables.isNotEmpty()) {
                    val capsuleLabel = if (state.activeGameTables.size == 1) {
                        val t = state.activeGameTables.first()
                        "${t.gameName} ${t.players.size}/${t.maxPlayers}"
                    } else {
                        "${state.activeGameTables.size}桌进行中"
                    }
                    Row(
                        modifier = Modifier
                            .clip(RoundedCornerShape(18.dp))
                            .background(GuaColors.Glass)
                            .border(1.dp, GuaColors.AccentEnd.copy(alpha = 0.5f), RoundedCornerShape(18.dp))
                            .clickable { showGamePicker = true }
                            .padding(horizontal = 9.dp, vertical = 6.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(5.dp)
                    ) {
                        Icon(
                            imageVector = Icons.Rounded.SportsEsports,
                            contentDescription = "小游戏",
                            tint = GuaColors.AccentEnd,
                            modifier = Modifier.size(14.dp)
                        )
                        Text(
                            text = capsuleLabel,
                            color = GuaColors.TextPrimary,
                            fontSize = 11.sp,
                            fontWeight = FontWeight.Medium
                        )
                    }
                }

                FloatingVoiceRail(
                    members = state.members,
                    activeLiveStream = state.watchingStream,
                    collapsed = railCollapsed,
                    onToggleCollapse = { railCollapsed = !railCollapsed },
                    onMemberClick = onMemberClick
                )
            }
        }

        // 底部输入条（按 trim 后 UTF-8 字节计数，与协议校验严格一致）
        val byteLen = remember(inputText) { MessageValidator.utf8ByteLength(inputText.trim()) }
        val overLimit = byteLen > MessageValidator.MAX_TEXT_UTF8_BYTES

        // 上传进度条（大文件自动分片并发上传并支持断点续传）
        state.uploadProgress?.let { progress ->
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(GuaColors.Surface)
                    .border(0.5.dp, GuaColors.Border)
                    .padding(horizontal = 14.dp, vertical = 8.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp)
            ) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween
                ) {
                    Row(
                        modifier = Modifier.weight(1f),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp)
                    ) {
                        Text(
                            text = progress.fileName,
                            color = GuaColors.TextPrimary,
                            fontSize = 12.sp,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                            modifier = Modifier.weight(1f, fill = false)
                        )
                        if (progress.resumed) {
                            Text(
                                text = "续传中",
                                color = GuaColors.Speaking,
                                fontSize = 10.sp,
                                modifier = Modifier
                                    .clip(RoundedCornerShape(4.dp))
                                    .background(GuaColors.Speaking.copy(alpha = 0.16f))
                                    .padding(horizontal = 5.dp, vertical = 1.dp)
                            )
                        }
                    }
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp)
                    ) {
                        Text(
                            text = "${formatFileSize(progress.uploadedBytes)} / ${formatFileSize(progress.totalBytes)} · ${progress.percent}%",
                            color = GuaColors.TextSecondary,
                            fontSize = 11.sp,
                            fontFamily = FontFamily.Monospace
                        )
                        Box(
                            modifier = Modifier
                                .size(24.dp)
                                .clip(CircleShape)
                                .clickable { onCancelUpload() },
                            contentAlignment = Alignment.Center
                        ) {
                            Icon(
                                imageVector = Icons.Rounded.Close,
                                contentDescription = "取消上传",
                                tint = GuaColors.TextSecondary,
                                modifier = Modifier.size(16.dp)
                            )
                        }
                    }
                }
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(4.dp)
                        .clip(RoundedCornerShape(2.dp))
                        .background(Color.White.copy(alpha = 0.10f))
                ) {
                    Box(
                        modifier = Modifier
                            .fillMaxHeight()
                            .fillMaxWidth((progress.percent / 100f).coerceIn(0f, 1f))
                            .background(
                                Brush.horizontalGradient(listOf(GuaColors.Accent, GuaColors.AccentEnd))
                            )
                    )
                }
            }
        }

        Row(
            modifier = Modifier
                .fillMaxWidth()
                .background(GuaColors.Surface)
                .border(0.5.dp, GuaColors.Border)
                .padding(horizontal = 12.dp, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(22.dp))
                    .background(GuaColors.InputBg)
                    .border(1.dp, GuaColors.Border, RoundedCornerShape(22.dp))
                    .padding(horizontal = 6.dp, vertical = 5.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(4.dp)
            ) {
                Box(
                    modifier = Modifier
                        .size(34.dp)
                        .clip(CircleShape)
                        .clickable {
                            bottomPanel = if (bottomPanel == BottomPanel.PLUS) BottomPanel.NONE else BottomPanel.PLUS
                        },
                    contentAlignment = Alignment.Center
                ) {
                    Icon(
                        imageVector = Icons.Rounded.Add,
                        contentDescription = "更多",
                        tint = GuaColors.TextSecondary,
                        modifier = Modifier
                            .size(20.dp)
                            .rotate(if (bottomPanel == BottomPanel.PLUS) 45f else 0f)
                    )
                    if (state.isBroadcastingLive || state.activeGameTables.isNotEmpty()) {
                        Box(
                            modifier = Modifier
                                .align(Alignment.TopEnd)
                                .padding(5.dp)
                                .size(7.dp)
                                .clip(CircleShape)
                                .background(
                                    if (state.isBroadcastingLive) GuaColors.LiveRed else GuaColors.AccentEnd
                                )
                        )
                    }
                }

                Box(
                    modifier = Modifier
                        .weight(1f)
                        .padding(horizontal = 4.dp),
                    contentAlignment = Alignment.CenterStart
                ) {
                    if (inputText.isEmpty()) {
                        Text(
                            text = "说点什么...",
                            color = Color(0xFF64748B),
                            fontSize = 14.sp
                        )
                    }
                    BasicTextField(
                        value = inputText,
                        onValueChange = { inputText = it },
                        enabled = !isLeaving,
                        cursorBrush = SolidColor(GuaColors.Accent),
                        textStyle = TextStyle(
                            color = GuaColors.TextPrimary,
                            fontSize = 14.sp
                        ),
                        maxLines = 4,
                        modifier = Modifier.fillMaxWidth()
                    )
                }

                if (byteLen >= 500) {
                    Text(
                        text = "$byteLen/${MessageValidator.MAX_TEXT_UTF8_BYTES}",
                        fontSize = 11.sp,
                        fontFamily = FontFamily.Monospace,
                        color = if (overLimit) GuaColors.LiveRed else GuaColors.TextSecondary
                    )
                }

                Box(
                    modifier = Modifier
                        .size(34.dp)
                        .clip(CircleShape)
                        .clickable {
                            bottomPanel = if (bottomPanel == BottomPanel.EMOJI) BottomPanel.NONE else BottomPanel.EMOJI
                        },
                    contentAlignment = Alignment.Center
                ) {
                    Icon(
                        imageVector = Icons.Rounded.SentimentSatisfiedAlt,
                        contentDescription = "表情",
                        tint = GuaColors.TextSecondary,
                        modifier = Modifier.size(20.dp)
                    )
                }

                Box(
                    modifier = Modifier
                        .size(34.dp)
                        .clip(CircleShape)
                        .background(
                            Brush.linearGradient(listOf(GuaColors.Accent, GuaColors.AccentEnd))
                        )
                        .clickable {
                            if (inputText.isNotBlank() && !overLimit && onSendText(inputText)) {
                                inputText = ""
                            }
                        },
                    contentAlignment = Alignment.Center
                ) {
                    Icon(
                        imageVector = Icons.AutoMirrored.Rounded.Send,
                        contentDescription = "发送",
                        tint = Color.White,
                        modifier = Modifier.size(16.dp)
                    )
                }
            }
        }

        // 「+」折叠面板：图片 / 文件 / 开播 / 小游戏
        if (bottomPanel == BottomPanel.PLUS) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(GuaColors.Surface)
                    .border(0.5.dp, GuaColors.Border)
                    .padding(horizontal = 16.dp, vertical = 18.dp),
                horizontalArrangement = Arrangement.SpaceEvenly
            ) {
                PlusActionTile(
                    icon = Icons.Rounded.Image,
                    tint = Color(0xFF38BDF8),
                    label = "图片/视频",
                    showDot = false,
                    onClick = {
                        bottomPanel = BottomPanel.NONE
                        mediaPicker.launch(
                            PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageAndVideo)
                        )
                    }
                )
                PlusActionTile(
                    icon = Icons.Rounded.Description,
                    tint = Color(0xFFA78BFA),
                    label = "文件",
                    showDot = false,
                    onClick = {
                        bottomPanel = BottomPanel.NONE
                        filePicker.launch("*/*")
                    }
                )
                PlusActionTile(
                    icon = Icons.Rounded.Videocam,
                    tint = Color(0xFFFB7185),
                    label = if (state.isBroadcastingLive) "直播中" else "开播",
                    showDot = state.isBroadcastingLive,
                    onClick = {
                        bottomPanel = BottomPanel.NONE
                        showObsSheet = true
                    }
                )
                PlusActionTile(
                    icon = Icons.Rounded.SportsEsports,
                    tint = GuaColors.AccentEnd,
                    label = "小游戏",
                    showDot = state.activeGameTables.isNotEmpty(),
                    onClick = {
                        bottomPanel = BottomPanel.NONE
                        showGamePicker = true
                    }
                )
            }
        }

        // 动图表情选择面板（纯图标网格，无文字说明）
        if (bottomPanel == BottomPanel.EMOJI) {
            LazyVerticalGrid(
                columns = GridCells.Adaptive(minSize = 46.dp),
                modifier = Modifier
                    .fillMaxWidth()
                    .height(224.dp)
                    .background(GuaColors.Surface)
                    .border(0.5.dp, GuaColors.Border),
                contentPadding = PaddingValues(horizontal = 12.dp, vertical = 10.dp),
                horizontalArrangement = Arrangement.spacedBy(4.dp),
                verticalArrangement = Arrangement.spacedBy(4.dp)
            ) {
                gridItems(CustomEmojis.ALL_CODES, key = { it }) { code ->
                    Box(
                        modifier = Modifier
                            .size(46.dp)
                            .clip(RoundedCornerShape(12.dp))
                            .clickable {
                                inputText = buildString {
                                    append(inputText)
                                    if (inputText.isNotEmpty() && !inputText.endsWith(" ")) append(" ")
                                    append("::$code::")
                                }
                            },
                        contentAlignment = Alignment.Center
                    ) {
                        CustomEmojiIcon(code = code, size = 34.dp)
                    }
                }
            }
        }
        }

        if (isLeaving) {
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .background(Color(0x990D0F16))
                    .clickable(
                        interactionSource = remember { MutableInteractionSource() },
                        indication = null,
                        onClick = {}
                    ),
                contentAlignment = Alignment.Center
            ) {
                Row(
                    modifier = Modifier
                        .clip(RoundedCornerShape(16.dp))
                        .background(GuaColors.Elevated)
                        .border(1.dp, GuaColors.Border, RoundedCornerShape(16.dp))
                        .padding(horizontal = 20.dp, vertical = 14.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp)
                ) {
                    CircularProgressIndicator(
                        color = GuaColors.Accent,
                        strokeWidth = 2.5.dp,
                        modifier = Modifier.size(20.dp)
                    )
                    Text(
                        text = "正在退出…",
                        color = GuaColors.TextPrimary,
                        fontSize = 14.sp,
                        fontWeight = FontWeight.Medium
                    )
                }
            }
        }
    }

    if (!isLeaving && showObsSheet) {
        ObsStreamSheet(
            getFreshCredentials = getFreshCredentials,
            isBroadcasting = state.isBroadcastingLive,
            onToggleBroadcast = onToggleBroadcast,
            onDismiss = { showObsSheet = false }
        )
    }

    if (!isLeaving && showGamePicker) {
        GamePickerSheet(
            catalog = state.gameCatalog,
            activeTables = state.activeGameTables,
            onCreateGame = onCreateGame,
            onJoinTable = onJoinGameTable,
            onDismiss = { showGamePicker = false }
        )
    }

    val activeFullscreenVideo = fullscreenVideo
    if (!isLeaving && activeFullscreenVideo != null) {
        val context = LocalContext.current
        VideoFullscreenDialog(
            file = activeFullscreenVideo,
            resolveMediaUrl = resolveMediaUrl,
            onOpenExternally = { target ->
                val freshUrl = resolveMediaUrl(target.url)
                runCatching {
                    val intent = Intent(Intent.ACTION_VIEW, Uri.parse(freshUrl)).apply {
                        addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                    }
                    context.startActivity(intent)
                }
            },
            onDismiss = { fullscreenVideo = null }
        )
    }
}

@Composable
private fun HeaderVoiceButton(
    icon: ImageVector,
    activeAlert: Boolean,
    alertColor: Color,
    onClick: () -> Unit
) {
    val bg = if (activeAlert) alertColor.copy(alpha = 0.2f) else GuaColors.Elevated
    val borderColor = if (activeAlert) alertColor.copy(alpha = 0.55f) else GuaColors.Border
    val iconTint = if (activeAlert) alertColor else GuaColors.TextPrimary

    Box(
        modifier = Modifier
            .size(36.dp)
            .clip(CircleShape)
            .background(bg)
            .border(1.dp, borderColor, CircleShape)
            .clickable { onClick() },
        contentAlignment = Alignment.Center
    ) {
        Icon(imageVector = icon, contentDescription = null, tint = iconTint, modifier = Modifier.size(18.dp))
    }
}

@Composable
private fun PlusActionTile(
    icon: ImageVector,
    tint: Color,
    label: String,
    showDot: Boolean,
    onClick: () -> Unit
) {
    Column(
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(6.dp),
        modifier = Modifier
            .clip(RoundedCornerShape(16.dp))
            .clickable { onClick() }
            .padding(horizontal = 12.dp, vertical = 6.dp)
    ) {
        Box(
            modifier = Modifier
                .size(50.dp)
                .clip(RoundedCornerShape(16.dp))
                .background(GuaColors.Elevated)
                .border(1.dp, GuaColors.Border, RoundedCornerShape(16.dp)),
            contentAlignment = Alignment.Center
        ) {
            Icon(imageVector = icon, contentDescription = label, tint = tint, modifier = Modifier.size(22.dp))
            if (showDot) {
                Box(
                    modifier = Modifier
                        .align(Alignment.TopEnd)
                        .padding(6.dp)
                        .size(8.dp)
                        .clip(CircleShape)
                        .background(GuaColors.LiveRed)
                )
            }
        }
        Text(text = label, color = Color(0xFFCBD5E1), fontSize = 12.sp)
    }
}

/**
 * 所有消息（包含自己发送的）统一左对齐渲染。
 */
@Composable
private fun LeftAlignedMessageRow(
    item: ChatItem,
    isSelf: Boolean,
    resolveMediaUrl: (String) -> String,
    onOpenFullscreenVideo: (FileBody) -> Unit
) {
    val timeText = remember(item.ts) {
        SimpleDateFormat("HH:mm", Locale.getDefault()).format(Date(item.ts))
    }

    Row(
        modifier = Modifier.fillMaxWidth(),
        horizontalArrangement = Arrangement.spacedBy(10.dp),
        verticalAlignment = Alignment.Top
    ) {
        PresetAvatar(
            avatarId = item.avatar,
            size = 32.dp,
            modifier = Modifier.padding(top = 2.dp)
        )

        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(3.dp)
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp)
            ) {
                Text(
                    text = item.name,
                    color = if (isSelf) GuaColors.SelfName else GuaColors.TextPrimary,
                    fontSize = 13.sp,
                    fontWeight = FontWeight.SemiBold
                )
                Text(
                    text = timeText,
                    color = GuaColors.TextSecondary,
                    fontSize = 11.sp,
                    fontFamily = FontFamily.Monospace
                )
            }

            when (item.type) {
                ChatTypes.TEXT -> {
                    val body = remember(item.id, item.body) {
                        runCatching {
                            JsonPacketCodec.DefaultProtocolJson.fromJsonObject<TextBody>(item.body)
                        }.getOrNull()
                    }
                    if (body != null) {
                        EmojiRichText(text = body.text)
                    }
                }
                ChatTypes.FILE -> {
                    val file = remember(item.id, item.body) {
                        runCatching {
                            JsonPacketCodec.DefaultProtocolJson.fromJsonObject<FileBody>(item.body)
                        }.getOrNull()
                    }
                    if (file != null) {
                        FileAttachmentCard(
                            file = file,
                            resolveMediaUrl = resolveMediaUrl,
                            onOpenFullscreenVideo = onOpenFullscreenVideo
                        )
                    }
                }
                else -> {
                    Text(
                        text = "[当前版本暂不支持此消息]",
                        color = GuaColors.TextSecondary,
                        fontSize = 13.sp
                    )
                }
            }
        }
    }
}

@Composable
private fun FileAttachmentCard(
    file: FileBody,
    resolveMediaUrl: (String) -> String,
    onOpenFullscreenVideo: (FileBody) -> Unit
) {
    val context = LocalContext.current
    val effectiveKind = remember(file.kind, file.mime, file.fileName) {
        if (file.kind == FileKinds.FILE) {
            OssUploader.resolveFileKind(
                file.mime.orEmpty(),
                OssUploader.sanitizeFileExtension(file.fileName)
            )
        } else {
            file.kind
        }
    }
    val signedUrl = remember(file.url) { resolveMediaUrl(file.url) }
    val openExternally = {
        val freshUrl = resolveMediaUrl(file.url)
        runCatching {
            val intent = Intent(Intent.ACTION_VIEW, Uri.parse(freshUrl)).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            context.startActivity(intent)
        }
        Unit
    }

    if (effectiveKind == FileKinds.IMAGE || effectiveKind == FileKinds.GIF) {
        val aspect = if ((file.w ?: 0) > 0 && (file.h ?: 0) > 0) {
            (file.w!!.toFloat() / file.h!!.toFloat()).coerceIn(0.6f, 2.2f)
        } else {
            16f / 9f
        }
        AsyncImage(
            model = signedUrl,
            contentDescription = file.fileName,
            contentScale = ContentScale.Crop,
            modifier = Modifier
                .padding(top = 4.dp)
                .widthIn(max = 220.dp)
                .fillMaxWidth()
                .aspectRatio(aspect)
                .clip(RoundedCornerShape(14.dp))
                .background(GuaColors.Surface)
                .border(1.dp, GuaColors.Border, RoundedCornerShape(14.dp))
                .clickable(onClick = openExternally)
        )
    } else if (effectiveKind == FileKinds.VIDEO) {
        InlineVideoAttachment(
            file = file,
            resolveMediaUrl = resolveMediaUrl,
            onOpenFullscreen = onOpenFullscreenVideo,
            onOpenExternally = openExternally
        )
    } else {
        Row(
            modifier = Modifier
                .padding(top = 4.dp)
                .widthIn(max = 240.dp)
                .clip(RoundedCornerShape(14.dp))
                .background(GuaColors.Surface)
                .border(1.dp, GuaColors.Border, RoundedCornerShape(14.dp))
                .clickable(onClick = openExternally)
                .padding(horizontal = 12.dp, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            Box(
                modifier = Modifier
                    .size(36.dp)
                    .clip(RoundedCornerShape(10.dp))
                    .background(GuaColors.Accent.copy(alpha = 0.16f)),
                contentAlignment = Alignment.Center
            ) {
                Icon(
                    imageVector = Icons.Rounded.Description,
                    contentDescription = null,
                    tint = Color(0xFF818CF8),
                    modifier = Modifier.size(18.dp)
                )
            }
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    text = file.fileName,
                    color = GuaColors.TextPrimary,
                    fontSize = 13.sp,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis
                )
                Text(
                    text = formatFileSize(file.size),
                    color = GuaColors.TextSecondary,
                    fontSize = 11.sp,
                    fontFamily = FontFamily.Monospace
                )
            }
        }
    }
}

@Composable
private fun PortraitLiveSection(
    hostName: String,
    liveVolume: Float,
    voiceVolume: Int,
    liveMuted: Boolean,
    playbackError: Boolean,
    mixerExpanded: Boolean,
    onAttachSurface: (Surface?) -> Unit,
    onSurfaceChanged: () -> Unit,
    onDetachSurface: (Surface) -> Unit,
    onRetryPlayback: () -> Unit,
    onToggleMixer: () -> Unit,
    onLiveVolumeChange: (Float) -> Unit,
    onVoiceVolumeChange: (Int) -> Unit,
    onToggleLiveMute: () -> Unit,
    onEnterFullscreen: () -> Unit,
    onClose: () -> Unit
) {
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .background(Color.Black)
    ) {
        Box(
            modifier = Modifier
                .fillMaxWidth()
                .aspectRatio(16f / 9f)
        ) {
            LiveSurfaceView(
                onAttachSurface = onAttachSurface,
                onSurfaceChanged = onSurfaceChanged,
                onDetachSurface = onDetachSurface,
                modifier = Modifier.fillMaxSize()
            )

            if (playbackError) {
                LiveErrorOverlay(
                    onRetry = onRetryPlayback,
                    modifier = Modifier.align(Alignment.Center)
                )
            }

            // 顶部信息条
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .align(Alignment.TopCenter)
                    .background(
                        Brush.verticalGradient(listOf(Color(0xAD000000), Color.Transparent))
                    )
                    .padding(horizontal = 10.dp, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp)
                ) {
                    Text(
                        text = "LIVE",
                        color = Color.White,
                        fontSize = 10.sp,
                        fontWeight = FontWeight.Bold,
                        modifier = Modifier
                            .clip(RoundedCornerShape(4.dp))
                            .background(GuaColors.LiveRed)
                            .padding(horizontal = 6.dp, vertical = 2.dp)
                    )
                    Text(
                        text = hostName,
                        color = Color.White,
                        fontSize = 13.sp,
                        fontWeight = FontWeight.SemiBold
                    )
                }

                Box(
                    modifier = Modifier
                        .size(28.dp)
                        .clip(CircleShape)
                        .background(GuaColors.Glass)
                        .clickable { onClose() },
                    contentAlignment = Alignment.Center
                ) {
                    Icon(
                        imageVector = Icons.Rounded.Close,
                        contentDescription = "关闭画面",
                        tint = Color.White,
                        modifier = Modifier.size(16.dp)
                    )
                }
            }

            // 底部控制条
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .align(Alignment.BottomCenter)
                    .background(
                        Brush.verticalGradient(listOf(Color.Transparent, Color(0xB8000000)))
                    )
                    .padding(horizontal = 10.dp, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween
            ) {
                Box(
                    modifier = Modifier
                        .size(32.dp)
                        .clip(CircleShape)
                        .background(GuaColors.Glass)
                        .clickable { onToggleMixer() },
                    contentAlignment = Alignment.Center
                ) {
                    Icon(
                        imageVector = Icons.Rounded.Tune,
                        contentDescription = "调节音量",
                        tint = Color.White,
                        modifier = Modifier.size(16.dp)
                    )
                }

                Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                    Box(
                        modifier = Modifier
                            .size(32.dp)
                            .clip(CircleShape)
                            .background(GuaColors.Glass)
                            .clickable { onToggleLiveMute() },
                        contentAlignment = Alignment.Center
                    ) {
                        Icon(
                            imageVector = if (liveMuted) Icons.AutoMirrored.Rounded.VolumeOff else Icons.AutoMirrored.Rounded.VolumeUp,
                            contentDescription = "静音直播",
                            tint = if (liveMuted) GuaColors.LiveRed else Color.White,
                            modifier = Modifier.size(16.dp)
                        )
                    }
                    Box(
                        modifier = Modifier
                            .size(32.dp)
                            .clip(CircleShape)
                            .background(GuaColors.Accent)
                            .clickable { onEnterFullscreen() },
                        contentAlignment = Alignment.Center
                    ) {
                        Icon(
                            imageVector = Icons.Rounded.Fullscreen,
                            contentDescription = "全屏",
                            tint = Color.White,
                            modifier = Modifier.size(18.dp)
                        )
                    }
                }
            }
        }

        // 双轨独立音量抽屉
        if (mixerExpanded) {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .background(GuaColors.Surface)
                    .padding(horizontal = 16.dp, vertical = 10.dp),
                verticalArrangement = Arrangement.spacedBy(6.dp)
            ) {
                val displayLiveVol = if (liveMuted) 0f else liveVolume
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text("直播音量", color = GuaColors.TextSecondary, fontSize = 12.sp, modifier = Modifier.width(60.dp))
                    Slider(
                        value = displayLiveVol,
                        onValueChange = onLiveVolumeChange,
                        valueRange = 0f..1f,
                        colors = SliderDefaults.colors(thumbColor = GuaColors.Accent, activeTrackColor = GuaColors.Accent),
                        modifier = Modifier.weight(1f)
                    )
                    Text("${(displayLiveVol * 100).toInt()}%", color = GuaColors.TextPrimary, fontSize = 12.sp, fontFamily = FontFamily.Monospace)
                }
                Row(verticalAlignment = Alignment.CenterVertically) {
                    Text("语音音量", color = GuaColors.TextSecondary, fontSize = 12.sp, modifier = Modifier.width(60.dp))
                    Slider(
                        value = voiceVolume.toFloat(),
                        onValueChange = { onVoiceVolumeChange(it.toInt()) },
                        valueRange = 0f..200f,
                        colors = SliderDefaults.colors(thumbColor = GuaColors.Speaking, activeTrackColor = GuaColors.Speaking),
                        modifier = Modifier.weight(1f)
                    )
                    Text("$voiceVolume%", color = GuaColors.TextPrimary, fontSize = 12.sp, fontFamily = FontFamily.Monospace)
                }
            }
        }
    }
}

@Composable
private fun LiveErrorOverlay(
    onRetry: () -> Unit,
    modifier: Modifier = Modifier
) {
    Column(
        modifier = modifier
            .clip(RoundedCornerShape(14.dp))
            .background(Color(0xB8000000))
            .padding(horizontal = 16.dp, vertical = 12.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        Text(
            text = "直播画面加载失败",
            color = Color.White,
            fontSize = 13.sp,
            fontWeight = FontWeight.Medium
        )
        Box(
            modifier = Modifier
                .clip(RoundedCornerShape(10.dp))
                .background(GuaColors.Accent)
                .clickable { onRetry() }
                .padding(horizontal = 14.dp, vertical = 6.dp),
            contentAlignment = Alignment.Center
        ) {
            Text(
                text = "重试",
                color = Color.White,
                fontSize = 12.sp,
                fontWeight = FontWeight.SemiBold
            )
        }
    }
}

@Composable
private fun LandscapeLiveOverlay(
    state: GuaUiState,
    onExitFullscreen: () -> Unit,
    onRetryPlayback: () -> Unit,
    onAttachSurface: (Surface?) -> Unit,
    onSurfaceChanged: () -> Unit,
    onDetachSurface: (Surface) -> Unit,
    onMemberClick: (VoiceMemberUi) -> Unit,
    onToggleDanmaku: () -> Unit,
    onLiveVolumeChange: (Float) -> Unit,
    onToggleMic: () -> Unit,
    onSendText: (String) -> Boolean
) {
    var quickInput by remember { mutableStateOf("") }

    Box(
        modifier = Modifier
            .fillMaxSize()
            .background(Color.Black)
    ) {
        LiveSurfaceView(
            onAttachSurface = onAttachSurface,
            onSurfaceChanged = onSurfaceChanged,
            onDetachSurface = onDetachSurface,
            modifier = Modifier.fillMaxSize()
        )

        if (state.livePlaybackError) {
            LiveErrorOverlay(
                onRetry = onRetryPlayback,
                modifier = Modifier.align(Alignment.Center)
            )
        }

        // 横屏弹幕层：严格仅消费 text 消息（忽略全部 file）
        if (state.danmakuEnabled) {
            val textOnly = remember(state.danmakuQueue) {
                state.danmakuQueue.filter { MessageValidator.isDanmakuEligible(it) }.takeLast(4)
            }
            Column(
                modifier = Modifier
                    .align(Alignment.TopStart)
                    .padding(top = 56.dp, start = 20.dp, end = 72.dp),
                verticalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                textOnly.forEach { msg ->
                    val body = remember(msg.id, msg.body) {
                        runCatching {
                            JsonPacketCodec.DefaultProtocolJson.fromJsonObject<TextBody>(msg.body)
                        }.getOrNull()
                    }
                    if (body != null) {
                        Row(
                            modifier = Modifier
                                .clip(RoundedCornerShape(14.dp))
                                .background(Color(0x66000000))
                                .padding(horizontal = 10.dp, vertical = 4.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(6.dp)
                        ) {
                            Text(
                                text = "${msg.name}:",
                                color = Color(0xCCFFFFFF),
                                fontSize = 13.sp,
                                fontWeight = FontWeight.Medium
                            )
                            EmojiRichText(
                                text = body.text,
                                color = Color.White,
                                fontSize = 13.sp,
                                allowLargeSingleEmoji = false
                            )
                        }
                    }
                }
            }
        }

        // 右侧迷你浮动头像（直接切主播视角）
        FloatingVoiceRail(
            members = state.members,
            activeLiveStream = state.watchingStream,
            collapsed = false,
            onToggleCollapse = {},
            onMemberClick = onMemberClick,
            showCollapseButton = false,
            modifier = Modifier
                .align(Alignment.CenterEnd)
                .padding(end = 12.dp)
        )

        // 顶部返回与主播名
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .align(Alignment.TopCenter)
                .background(Brush.verticalGradient(listOf(Color(0xB8000000), Color.Transparent)))
                .padding(horizontal = 16.dp, vertical = 12.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            Box(
                modifier = Modifier
                    .size(34.dp)
                    .clip(CircleShape)
                    .background(GuaColors.Glass)
                    .clickable { onExitFullscreen() },
                contentAlignment = Alignment.Center
            ) {
                Icon(
                    imageVector = Icons.AutoMirrored.Rounded.ArrowBack,
                    contentDescription = "退出全屏",
                    tint = Color.White,
                    modifier = Modifier.size(18.dp)
                )
            }
            Text(
                text = "LIVE",
                color = Color.White,
                fontSize = 11.sp,
                fontWeight = FontWeight.Bold,
                modifier = Modifier
                    .clip(RoundedCornerShape(4.dp))
                    .background(GuaColors.LiveRed)
                    .padding(horizontal = 6.dp, vertical = 2.dp)
            )
            Text(
                text = state.watchingHostName,
                color = Color.White,
                fontSize = 14.sp,
                fontWeight = FontWeight.SemiBold
            )
        }

        // 底部悬浮操控栏
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .align(Alignment.BottomCenter)
                .background(Brush.verticalGradient(listOf(Color.Transparent, Color(0xCC000000))))
                .navigationBarsPadding()
                .imePadding()
                .padding(horizontal = 16.dp, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp)
        ) {
            Box(
                modifier = Modifier
                    .clip(RoundedCornerShape(18.dp))
                    .background(GuaColors.Glass)
                    .clickable { onToggleDanmaku() }
                    .padding(horizontal = 12.dp, vertical = 7.dp)
            ) {
                Text(
                    text = if (state.danmakuEnabled) "弹幕 开" else "弹幕 关",
                    color = Color.White,
                    fontSize = 12.sp
                )
            }

            Row(
                modifier = Modifier
                    .weight(1f)
                    .clip(RoundedCornerShape(18.dp))
                    .background(GuaColors.Glass)
                    .padding(horizontal = 12.dp, vertical = 7.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Box(modifier = Modifier.weight(1f)) {
                    if (quickInput.isEmpty()) {
                        Text("发条弹幕...", color = Color(0x99FFFFFF), fontSize = 13.sp)
                    }
                    BasicTextField(
                        value = quickInput,
                        onValueChange = { quickInput = it },
                        singleLine = true,
                        cursorBrush = SolidColor(GuaColors.Accent),
                        textStyle = TextStyle(color = Color.White, fontSize = 13.sp),
                        modifier = Modifier.fillMaxWidth()
                    )
                }
                Icon(
                    imageVector = Icons.AutoMirrored.Rounded.Send,
                    contentDescription = "发送弹幕",
                    tint = Color.White,
                    modifier = Modifier
                        .size(16.dp)
                        .clickable {
                            if (quickInput.isNotBlank() && onSendText(quickInput)) {
                                quickInput = ""
                            }
                        }
                )
            }

            Slider(
                value = if (state.liveMuted) 0f else state.profile.liveVolume,
                onValueChange = onLiveVolumeChange,
                valueRange = 0f..1f,
                colors = SliderDefaults.colors(thumbColor = GuaColors.Accent, activeTrackColor = GuaColors.Accent),
                modifier = Modifier.width(100.dp)
            )

            HeaderVoiceButton(
                icon = if (state.micEnabled) Icons.Rounded.Mic else Icons.Rounded.MicOff,
                activeAlert = !state.micEnabled,
                alertColor = GuaColors.LiveRed,
                onClick = onToggleMic
            )
        }
    }
}

@Composable
private fun LiveSurfaceView(
    onAttachSurface: (Surface?) -> Unit,
    onSurfaceChanged: () -> Unit,
    onDetachSurface: (Surface) -> Unit,
    modifier: Modifier = Modifier
) {
    AndroidView(
        modifier = modifier,
        factory = { ctx ->
            SurfaceView(ctx).apply {
                holder.addCallback(object : SurfaceHolder.Callback {
                    override fun surfaceCreated(holder: SurfaceHolder) {
                        onAttachSurface(holder.surface)
                    }

                    override fun surfaceChanged(holder: SurfaceHolder, format: Int, width: Int, height: Int) {
                        onSurfaceChanged()
                    }

                    override fun surfaceDestroyed(holder: SurfaceHolder) {
                        onDetachSurface(holder.surface)
                    }
                })
            }
        }
    )
}

private fun formatFileSize(bytes: Long): String = when {
    bytes >= 1024L * 1024L * 1024L -> String.format(Locale.US, "%.2f GB", bytes / (1024.0 * 1024.0 * 1024.0))
    bytes >= 1024L * 1024L -> String.format(Locale.US, "%.1f MB", bytes / (1024.0 * 1024.0))
    bytes >= 1024L -> String.format(Locale.US, "%.0f KB", bytes / 1024.0)
    else -> "$bytes B"
}
