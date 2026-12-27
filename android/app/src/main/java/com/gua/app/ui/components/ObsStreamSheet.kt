package com.gua.app.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.foundation.layout.size
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalClipboardManager
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.gua.app.ui.room.BroadcastCredentials
import com.gua.app.ui.theme.GuaColors

/**
 * 房内底部开播弹窗（无直播标题输入，支持 OBS 自定义推流与 WHIP 推流复制及开关直播状态）。
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ObsStreamSheet(
    getFreshCredentials: suspend () -> BroadcastCredentials?,
    isBroadcasting: Boolean,
    onToggleBroadcast: () -> Unit,
    onDismiss: () -> Unit
) {
    val clipboard = LocalClipboardManager.current
    var loading by remember { mutableStateOf(true) }
    var credentials by remember { mutableStateOf<BroadcastCredentials?>(null) }
    var copiedKey by remember { mutableStateOf<String?>(null) }
    var reloadTrigger by remember { mutableStateOf(0) }

    LaunchedEffect(reloadTrigger) {
        loading = true
        credentials = getFreshCredentials()
        loading = false
    }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        containerColor = GuaColors.Surface,
        contentColor = GuaColors.TextPrimary
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 20.dp)
                .padding(bottom = 28.dp),
            verticalArrangement = Arrangement.spacedBy(14.dp)
        ) {
            Text(
                text = "OBS 推流",
                fontSize = 16.sp,
                fontWeight = FontWeight.SemiBold,
                color = GuaColors.TextPrimary
            )

            if (loading) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp)
                ) {
                    CircularProgressIndicator(
                        modifier = Modifier.size(16.dp),
                        strokeWidth = 2.dp,
                        color = GuaColors.Accent
                    )
                    Text(
                        text = "正在获取推流地址…",
                        fontSize = 13.sp,
                        color = GuaColors.TextSecondary
                    )
                }
            } else if (credentials == null) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween
                ) {
                    Text(
                        text = "暂未获取推流地址，请稍后重试",
                        fontSize = 13.sp,
                        color = GuaColors.TextSecondary
                    )
                    TextButton(onClick = { reloadTrigger++ }) {
                        Text(
                            text = "重试",
                            fontSize = 13.sp,
                            fontWeight = FontWeight.SemiBold,
                            color = GuaColors.Accent
                        )
                    }
                }
            } else {
                val activeCreds = credentials!!
                Text(
                    text = "方式一：自定义推流（eRTMP 推荐，OBS 服务选「自定义...」）",
                    fontSize = 12.sp,
                    fontWeight = FontWeight.Medium,
                    color = GuaColors.TextPrimary
                )
                CopyableFieldRow(
                    label = "服务器",
                    value = activeCreds.ertmp.server,
                    copied = copiedKey == "server",
                    onCopy = {
                        clipboard.setText(AnnotatedString(activeCreds.ertmp.server))
                        copiedKey = "server"
                    }
                )
                CopyableFieldRow(
                    label = "推流码",
                    value = activeCreds.ertmp.streamKey,
                    copied = copiedKey == "key",
                    onCopy = {
                        clipboard.setText(AnnotatedString(activeCreds.ertmp.streamKey))
                        copiedKey = "key"
                    }
                )

                Text(
                    text = "方式二：WHIP 推流（OBS 服务选 WHIP，Bearer Token 留空）",
                    fontSize = 12.sp,
                    fontWeight = FontWeight.Medium,
                    color = GuaColors.TextPrimary
                )
                CopyableFieldRow(
                    label = "推流地址",
                    value = activeCreds.whipUrl,
                    copied = copiedKey == "whip",
                    onCopy = {
                        clipboard.setText(AnnotatedString(activeCreds.whipUrl))
                        copiedKey = "whip"
                    }
                )
            }

            Button(
                onClick = {
                    onToggleBroadcast()
                    onDismiss()
                },
                enabled = credentials != null || isBroadcasting,
                shape = RoundedCornerShape(16.dp),
                colors = ButtonDefaults.buttonColors(
                    containerColor = if (isBroadcasting) GuaColors.LiveRed else GuaColors.Accent,
                    contentColor = Color.White,
                    disabledContainerColor = GuaColors.Elevated,
                    disabledContentColor = GuaColors.TextSecondary
                ),
                modifier = Modifier.fillMaxWidth()
            ) {
                Text(
                    text = if (isBroadcasting) "结束直播" else "开启直播",
                    fontSize = 14.sp,
                    fontWeight = FontWeight.SemiBold,
                    modifier = Modifier.padding(vertical = 4.dp)
                )
            }
        }
    }
}

@Composable
private fun CopyableFieldRow(
    label: String,
    value: String,
    copied: Boolean,
    onCopy: () -> Unit
) {
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Text(
            text = label,
            fontSize = 11.sp,
            color = GuaColors.TextSecondary
        )
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp)
        ) {
            Text(
                text = value,
                fontSize = 12.sp,
                fontFamily = FontFamily.Monospace,
                color = Color(0xFFA5B4FC),
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier
                    .weight(1f)
                    .clip(RoundedCornerShape(12.dp))
                    .background(GuaColors.InputBg)
                    .border(1.dp, GuaColors.Border, RoundedCornerShape(12.dp))
                    .padding(horizontal = 12.dp, vertical = 10.dp)
            )
            TextButton(
                onClick = onCopy,
                modifier = Modifier
                    .clip(RoundedCornerShape(12.dp))
                    .background(GuaColors.Elevated)
            ) {
                Text(
                    text = if (copied) "已复制" else "复制",
                    fontSize = 12.sp,
                    color = GuaColors.TextPrimary
                )
            }
        }
    }
}
