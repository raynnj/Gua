package com.gua.app.ui.game

import android.annotation.SuppressLint
import android.graphics.Color as AndroidColor
import android.view.HapticFeedbackConstants
import android.webkit.PermissionRequest
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebView
import android.webkit.WebViewClient
import androidx.activity.compose.BackHandler
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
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
import androidx.compose.material.icons.rounded.Headset
import androidx.compose.material.icons.rounded.HeadsetOff
import androidx.compose.material.icons.rounded.KeyboardArrowDown
import androidx.compose.material.icons.rounded.KeyboardArrowUp
import androidx.compose.material.icons.rounded.Mic
import androidx.compose.material.icons.rounded.MicOff
import androidx.compose.material.icons.rounded.SentimentSatisfiedAlt
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Icon
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalView
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import androidx.webkit.JavaScriptReplyProxy
import androidx.webkit.WebViewAssetLoader
import androidx.webkit.WebViewCompat
import androidx.webkit.WebViewFeature
import com.gua.app.core.protocol.GameChatItem
import com.gua.app.core.protocol.GamePhases
import com.gua.app.core.protocol.GameRoles
import com.gua.app.core.protocol.MessageValidator
import com.gua.app.ui.components.CustomEmojiIcon
import com.gua.app.ui.components.CustomEmojis
import com.gua.app.ui.components.EmojiRichText
import com.gua.app.ui.components.PresetAvatar
import com.gua.app.ui.components.VoiceMemberUi
import com.gua.app.ui.theme.GuaColors
import kotlinx.coroutines.flow.SharedFlow
import org.json.JSONObject

data class ActiveSubRoomUi(
    val sid: String,
    val gid: String,
    val gameName: String,
    val entryPath: String,
    val hostUid: String,
    val role: String,
    val phase: String,
    val sfxMuted: Boolean = false
)

@SuppressLint("SetJavaScriptEnabled")
@Composable
fun GameSubRoomScreen(
    subRoom: ActiveSubRoomUi,
    subRoomMembers: List<VoiceMemberUi>,
    chatMessages: List<GameChatItem>,
    micEnabled: Boolean,
    deafened: Boolean,
    outboundToWeb: SharedFlow<String>,
    onWebMessage: (String) -> Unit,
    onSendSubRoomChat: (String) -> Boolean,
    onToggleMic: () -> Unit,
    onToggleDeafen: () -> Unit,
    onToggleSfxMute: () -> Unit,
    onLeaveSubRoom: () -> Unit
) {
    var inputText by remember { mutableStateOf("") }
    var chatCollapsed by remember { mutableStateOf(false) }
    var emojiOpen by remember { mutableStateOf(false) }
    var showExitConfirm by remember { mutableStateOf(false) }

    val view = LocalView.current
    val webViewHolder = remember { arrayOfNulls<WebView>(1) }
    val replyProxyHolder = remember { arrayOfNulls<JavaScriptReplyProxy>(1) }

    fun requestLeave() {
        val needConfirm = subRoom.role == GameRoles.HOST ||
            (subRoom.role == GameRoles.PLAYER && subRoom.phase == GamePhases.PLAYING)
        if (needConfirm) {
            showExitConfirm = true
        } else {
            onLeaveSubRoom()
        }
    }

    BackHandler {
        if (emojiOpen) {
            emojiOpen = false
        } else {
            requestLeave()
        }
    }

    LaunchedEffect(subRoom.sid, outboundToWeb) {
        outboundToWeb.collect { jsonPayload ->
            val proxy = replyProxyHolder[0]
            if (proxy != null) {
                runCatching { proxy.postMessage(jsonPayload) }
            } else {
                val wv = webViewHolder[0]
                if (wv != null) {
                    val quoted = JSONObject.quote(jsonPayload)
                    wv.post {
                        wv.evaluateJavascript("window.__guaOnNativeMessage && window.__guaOnNativeMessage($quoted);", null)
                    }
                }
            }
        }
    }

    DisposableEffect(subRoom.sid) {
        onDispose {
            replyProxyHolder[0] = null
            webViewHolder[0]?.let { wv ->
                runCatching { wv.stopLoading() }
                runCatching { wv.loadUrl("about:blank") }
                runCatching { wv.destroy() }
            }
            webViewHolder[0] = null
        }
    }

    val chatListState = rememberLazyListState()
    LaunchedEffect(chatMessages.size) {
        if (chatMessages.isNotEmpty() && !chatCollapsed) {
            chatListState.animateScrollToItem(chatMessages.lastIndex)
        }
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(GuaColors.Background)
            .statusBarsPadding()
            .navigationBarsPadding()
            .imePadding()
    ) {
        // 1. 子房间顶栏（仅展示本桌成员与语音/音效控制）
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .background(GuaColors.Surface)
                .border(0.5.dp, GuaColors.Border)
                .padding(horizontal = 8.dp, vertical = 8.dp),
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
                        .size(34.dp)
                        .clip(CircleShape)
                        .clickable { requestLeave() },
                    contentAlignment = Alignment.Center
                ) {
                    Icon(
                        imageVector = Icons.AutoMirrored.Rounded.ArrowBack,
                        contentDescription = "退出游戏",
                        tint = GuaColors.TextPrimary,
                        modifier = Modifier.size(20.dp)
                    )
                }

                Column(modifier = Modifier.weight(1f, fill = false)) {
                    Text(
                        text = subRoom.gameName,
                        color = GuaColors.TextPrimary,
                        fontSize = 14.sp,
                        fontWeight = FontWeight.SemiBold,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis
                    )
                    Text(
                        text = "${subRoomMembers.size} 人在桌",
                        color = GuaColors.TextSecondary,
                        fontSize = 10.sp
                    )
                }

                Row(
                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    modifier = Modifier.padding(start = 6.dp)
                ) {
                    subRoomMembers.take(5).forEach { m ->
                        val ringColor = if (m.isSpeaking && !m.isMuted) GuaColors.Speaking else Color(0x28FFFFFF)
                        PresetAvatar(
                            avatarId = m.avatarId,
                            size = 24.dp,
                            modifier = Modifier.border(
                                width = if (m.isSpeaking && !m.isMuted) 2.dp else 1.dp,
                                color = ringColor,
                                shape = CircleShape
                            )
                        )
                    }
                }
            }

            Row(horizontalArrangement = Arrangement.spacedBy(6.dp)) {
                SubRoomTopIconButton(
                    icon = if (micEnabled) Icons.Rounded.Mic else Icons.Rounded.MicOff,
                    activeAlert = !micEnabled,
                    alertColor = GuaColors.LiveRed,
                    onClick = onToggleMic
                )
                SubRoomTopIconButton(
                    icon = if (deafened) Icons.Rounded.HeadsetOff else Icons.Rounded.Headset,
                    activeAlert = deafened,
                    alertColor = GuaColors.DeafenAmber,
                    onClick = onToggleDeafen
                )
                SubRoomTopIconButton(
                    icon = if (subRoom.sfxMuted) Icons.AutoMirrored.Rounded.VolumeOff else Icons.AutoMirrored.Rounded.VolumeUp,
                    activeAlert = subRoom.sfxMuted,
                    alertColor = GuaColors.TextSecondary,
                    onClick = onToggleSfxMute
                )
            }
        }

        // 2. 中区 flex-1：2D 游戏画布（WebView + WebViewAssetLoader）
        Box(
            modifier = Modifier
                .weight(1f)
                .fillMaxWidth()
                .background(GuaColors.Background)
        ) {
            AndroidView(
                factory = { ctx ->
                    val assetLoader = WebViewAssetLoader.Builder()
                        .setDomain("games.gua.local")
                        .addPathHandler("/", WebViewAssetLoader.AssetsPathHandler(ctx))
                        .build()

                    WebView(ctx).apply {
                        setBackgroundColor(AndroidColor.parseColor("#0D0F16"))
                        settings.javaScriptEnabled = true
                        settings.domStorageEnabled = false
                        settings.allowFileAccess = false
                        settings.allowContentAccess = false
                        settings.setSupportZoom(false)
                        settings.builtInZoomControls = false
                        settings.displayZoomControls = false

                        webChromeClient = object : WebChromeClient() {
                            override fun onPermissionRequest(request: PermissionRequest?) {
                                // 严禁游戏 WebView 触碰麦克风或摄像头，保障 ARTC 语音通道纯净
                                request?.deny()
                            }
                        }

                        webViewClient = object : WebViewClient() {
                            override fun shouldInterceptRequest(
                                view: WebView,
                                request: WebResourceRequest
                            ): WebResourceResponse? = assetLoader.shouldInterceptRequest(request.url)

                            override fun shouldOverrideUrlLoading(
                                view: WebView,
                                request: WebResourceRequest
                            ): Boolean {
                                return request.url.host != "games.gua.local"
                            }
                        }

                        if (WebViewFeature.isFeatureSupported(WebViewFeature.WEB_MESSAGE_LISTENER)) {
                            WebViewCompat.addWebMessageListener(
                                this,
                                "guaAndroidBridge",
                                setOf("https://games.gua.local")
                            ) { _, message, _, _, replyProxy ->
                                replyProxyHolder[0] = replyProxy
                                val raw = message.data ?: return@addWebMessageListener
                                // 在本地优先处理音效与触感，其余交 ViewModel
                                val handledLocally = runCatching {
                                    val json = JSONObject(raw)
                                    when (json.optString("type")) {
                                        "game_sfx" -> {
                                            if (!subRoom.sfxMuted) {
                                                GameSfxPlayer.play(
                                                    json.optJSONObject("payload")?.optString("name", "click") ?: "click"
                                                )
                                            }
                                            true
                                        }
                                        "game_haptic" -> {
                                            val style = json.optJSONObject("payload")?.optString("style", "light")
                                            val code = when (style) {
                                                "heavy" -> HapticFeedbackConstants.LONG_PRESS
                                                "medium" -> HapticFeedbackConstants.CONTEXT_CLICK
                                                else -> HapticFeedbackConstants.CLOCK_TICK
                                            }
                                            view.post { view.performHapticFeedback(code) }
                                            true
                                        }
                                        else -> false
                                    }
                                }.getOrDefault(false)
                                if (!handledLocally) {
                                    onWebMessage(raw)
                                }
                            }
                        }

                        webViewHolder[0] = this
                        loadUrl("https://games.gua.local/games/${subRoom.entryPath}")
                    }
                },
                modifier = Modifier.fillMaxSize()
            )
        }

        // 3. 底栏：宿主统一渲染的子房间独立紧凑聊天框
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .background(GuaColors.Surface)
                .border(0.5.dp, GuaColors.Border)
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .clickable { chatCollapsed = !chatCollapsed }
                    .padding(horizontal = 12.dp, vertical = 5.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween
            ) {
                val preview = chatMessages.lastOrNull()?.let { "${it.name}: ${it.text}" } ?: "桌内聊天"
                Text(
                    text = if (chatCollapsed) preview else "桌内聊天",
                    color = GuaColors.TextSecondary,
                    fontSize = 11.sp,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f)
                )
                Icon(
                    imageVector = if (chatCollapsed) Icons.Rounded.KeyboardArrowUp else Icons.Rounded.KeyboardArrowDown,
                    contentDescription = if (chatCollapsed) "展开聊天" else "折叠聊天",
                    tint = GuaColors.TextSecondary,
                    modifier = Modifier.size(16.dp)
                )
            }

            if (!chatCollapsed) {
                LazyColumn(
                    state = chatListState,
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(92.dp)
                        .padding(horizontal = 10.dp),
                    contentPadding = PaddingValues(vertical = 3.dp),
                    verticalArrangement = Arrangement.spacedBy(4.dp)
                ) {
                    if (chatMessages.isEmpty()) {
                        item {
                            Text(
                                text = "仅本桌可见的语音与文字聊天",
                                color = Color(0xFF64748B),
                                fontSize = 11.sp,
                                modifier = Modifier.padding(vertical = 6.dp)
                            )
                        }
                    } else {
                        items(chatMessages, key = { it.id }) { msg ->
                            Row(
                                verticalAlignment = Alignment.Top,
                                horizontalArrangement = Arrangement.spacedBy(6.dp),
                                modifier = Modifier.fillMaxWidth()
                            ) {
                                PresetAvatar(avatarId = msg.avatar, size = 18.dp)
                                Text(
                                    text = "${msg.name}:",
                                    color = GuaColors.AccentEnd,
                                    fontSize = 12.sp,
                                    fontWeight = FontWeight.SemiBold,
                                    maxLines = 1
                                )
                                EmojiRichText(
                                    text = msg.text,
                                    modifier = Modifier.weight(1f)
                                )
                            }
                        }
                    }
                }
            }

            val byteLen = MessageValidator.utf8ByteLength(inputText.trim())
            val overLimit = byteLen > MessageValidator.MAX_GAME_CHAT_UTF8_BYTES

            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 10.dp, vertical = 6.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(20.dp))
                        .background(GuaColors.InputBg)
                        .border(1.dp, GuaColors.Border, RoundedCornerShape(20.dp))
                        .padding(horizontal = 8.dp, vertical = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(4.dp)
                ) {
                    Box(
                        modifier = Modifier
                            .weight(1f)
                            .padding(horizontal = 4.dp),
                        contentAlignment = Alignment.CenterStart
                    ) {
                        if (inputText.isEmpty()) {
                            Text(
                                text = "桌内发消息...",
                                color = Color(0xFF64748B),
                                fontSize = 13.sp
                            )
                        }
                        BasicTextField(
                            value = inputText,
                            onValueChange = { inputText = it },
                            cursorBrush = SolidColor(GuaColors.Accent),
                            textStyle = TextStyle(color = GuaColors.TextPrimary, fontSize = 13.sp),
                            maxLines = 2,
                            modifier = Modifier.fillMaxWidth()
                        )
                    }

                    Box(
                        modifier = Modifier
                            .size(30.dp)
                            .clip(CircleShape)
                            .clickable { emojiOpen = !emojiOpen },
                        contentAlignment = Alignment.Center
                    ) {
                        Icon(
                            imageVector = Icons.Rounded.SentimentSatisfiedAlt,
                            contentDescription = "表情",
                            tint = if (emojiOpen) GuaColors.AccentEnd else GuaColors.TextSecondary,
                            modifier = Modifier.size(18.dp)
                        )
                    }

                    Box(
                        modifier = Modifier
                            .size(30.dp)
                            .clip(CircleShape)
                            .background(Brush.linearGradient(listOf(GuaColors.Accent, GuaColors.AccentEnd)))
                            .clickable {
                                if (inputText.isNotBlank() && !overLimit && onSendSubRoomChat(inputText)) {
                                    inputText = ""
                                    emojiOpen = false
                                }
                            },
                        contentAlignment = Alignment.Center
                    ) {
                        Icon(
                            imageVector = Icons.AutoMirrored.Rounded.Send,
                            contentDescription = "发送",
                            tint = Color.White,
                            modifier = Modifier.size(14.dp)
                        )
                    }
                }
            }

            if (emojiOpen) {
                LazyVerticalGrid(
                    columns = GridCells.Adaptive(minSize = 44.dp),
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(176.dp)
                        .background(GuaColors.Surface),
                    contentPadding = PaddingValues(8.dp),
                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                    verticalArrangement = Arrangement.spacedBy(4.dp)
                ) {
                    gridItems(CustomEmojis.ALL_CODES, key = { it }) { code ->
                        Box(
                            modifier = Modifier
                                .size(42.dp)
                                .clip(RoundedCornerShape(10.dp))
                                .clickable { inputText += "::$code::" },
                            contentAlignment = Alignment.Center
                        ) {
                            CustomEmojiIcon(code = code, size = 30.dp)
                        }
                    }
                }
            }
        }
    }

    if (showExitConfirm) {
        AlertDialog(
            onDismissRequest = { showExitConfirm = false },
            containerColor = GuaColors.Elevated,
            title = {
                Text(
                    text = "退出游戏？",
                    color = GuaColors.TextPrimary,
                    fontSize = 16.sp,
                    fontWeight = FontWeight.SemiBold
                )
            },
            text = {
                Text(
                    text = if (subRoom.role == GameRoles.HOST) {
                        "你是当前房主，退出将结束本桌对局并返回房间语音。"
                    } else {
                        "当前对局正在进行中，确定退出并返回房间语音吗？"
                    },
                    color = GuaColors.TextSecondary,
                    fontSize = 13.sp
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        showExitConfirm = false
                        onLeaveSubRoom()
                    }
                ) {
                    Text("退出游戏", color = GuaColors.LiveRed)
                }
            },
            dismissButton = {
                TextButton(onClick = { showExitConfirm = false }) {
                    Text("继续游玩", color = GuaColors.TextSecondary)
                }
            }
        )
    }
}

@Composable
private fun SubRoomTopIconButton(
    icon: androidx.compose.ui.graphics.vector.ImageVector,
    activeAlert: Boolean,
    alertColor: Color,
    onClick: () -> Unit
) {
    val bg = if (activeAlert) alertColor.copy(alpha = 0.18f) else GuaColors.Elevated
    val tint = if (activeAlert) alertColor else GuaColors.TextPrimary
    Box(
        modifier = Modifier
            .size(34.dp)
            .clip(CircleShape)
            .background(bg)
            .border(1.dp, GuaColors.Border, CircleShape)
            .clickable { onClick() },
        contentAlignment = Alignment.Center
    ) {
        Icon(
            imageVector = icon,
            contentDescription = null,
            tint = tint,
            modifier = Modifier.size(17.dp)
        )
    }
}
