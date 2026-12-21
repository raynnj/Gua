package com.gua.app.ui.join

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Casino
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.gua.app.ui.components.PresetAvatar
import com.gua.app.ui.components.PresetAvatarCatalog
import com.gua.app.ui.theme.GuaColors
import kotlin.random.Random

/**
 * 极简首屏：包含 36 套多元预设头像（按分类筛选）、昵称、空白临时房间号（不记历史）、进房默认开麦开关与「进入房间」按钮。
 */
@Composable
fun JoinScreen(
    nickname: String,
    avatarId: Int,
    joinMicEnabled: Boolean,
    isEntering: Boolean = false,
    onNicknameChange: (String) -> Unit,
    onAvatarSelect: (Int) -> Unit,
    onJoinMicToggle: (Boolean) -> Unit,
    onEnterRoom: (roomCode: String) -> Unit
) {
    var roomCode by remember { mutableStateOf("") }
    var nicknameInput by remember { mutableStateOf(nickname) }
    var nicknameEdited by remember { mutableStateOf(false) }
    var activeCategory by remember { mutableStateOf("all") }
    val filteredAvatars = remember(activeCategory) {
        PresetAvatarCatalog.filterByCategory(activeCategory)
    }

    LaunchedEffect(nickname) {
        if (!nicknameEdited) {
            nicknameInput = nickname
        }
    }

    Column(
        modifier = Modifier
            .fillMaxSize()
            .background(GuaColors.Background)
            .statusBarsPadding()
            .navigationBarsPadding()
            .imePadding()
            .padding(horizontal = 24.dp, vertical = 20.dp)
            .verticalScroll(rememberScrollState()),
        verticalArrangement = Arrangement.SpaceBetween,
        horizontalAlignment = Alignment.CenterHorizontally
    ) {
        Column(
            modifier = Modifier.fillMaxWidth(),
            horizontalAlignment = Alignment.CenterHorizontally,
            verticalArrangement = Arrangement.spacedBy(20.dp)
        ) {
            Spacer(modifier = Modifier.height(12.dp))

            // 选中头像预览 + 品牌名
            Column(
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(10.dp)
            ) {
                PresetAvatar(
                    avatarId = avatarId,
                    size = 84.dp,
                    modifier = Modifier.border(3.dp, GuaColors.Accent, CircleShape)
                )
                Text(
                    text = "Gua",
                    color = GuaColors.TextPrimary,
                    fontSize = 22.sp,
                    fontWeight = FontWeight.Bold
                )
            }

            // 36 套多元本地预设头像 + 昵称输入卡片
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(20.dp))
                    .background(GuaColors.Surface)
                    .border(1.dp, GuaColors.Border, RoundedCornerShape(20.dp))
                    .padding(14.dp),
                verticalArrangement = Arrangement.spacedBy(12.dp)
            ) {
                LazyRow(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                    contentPadding = PaddingValues(horizontal = 2.dp)
                ) {
                    items(PresetAvatarCatalog.CATEGORIES, key = { it.id }) { cat ->
                        val active = cat.id == activeCategory
                        Box(
                            modifier = Modifier
                                .clip(RoundedCornerShape(50))
                                .background(
                                    if (active) GuaColors.Accent.copy(alpha = 0.25f) else Color.Transparent
                                )
                                .then(
                                    if (active) {
                                        Modifier.border(
                                            1.dp,
                                            GuaColors.Accent.copy(alpha = 0.6f),
                                            RoundedCornerShape(50)
                                        )
                                    } else {
                                        Modifier
                                    }
                                )
                                .clickable(enabled = !isEntering) { activeCategory = cat.id }
                                .padding(horizontal = 10.dp, vertical = 5.dp),
                            contentAlignment = Alignment.Center
                        ) {
                            Text(
                                text = cat.label,
                                color = if (active) Color(0xFFC7D2FE) else GuaColors.TextSecondary,
                                fontSize = 12.sp,
                                fontWeight = if (active) FontWeight.SemiBold else FontWeight.Normal
                            )
                        }
                    }
                }

                LazyVerticalGrid(
                    columns = GridCells.Fixed(6),
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(174.dp),
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                    contentPadding = PaddingValues(2.dp)
                ) {
                    items(filteredAvatars, key = { it.id }) { item ->
                        val selected = item.id == avatarId
                        Box(
                            modifier = Modifier
                                .size(46.dp)
                                .clip(CircleShape)
                                .then(
                                    if (selected) {
                                        Modifier.border(2.5.dp, Color.White, CircleShape)
                                    } else {
                                        Modifier.alpha(0.72f)
                                    }
                                )
                                .clickable(enabled = !isEntering) { onAvatarSelect(item.id) },
                            contentAlignment = Alignment.Center
                        ) {
                            PresetAvatar(avatarId = item.id, size = 42.dp)
                        }
                    }
                }

                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(14.dp))
                        .background(GuaColors.InputBg)
                        .border(1.dp, GuaColors.Border, RoundedCornerShape(14.dp))
                        .padding(horizontal = 14.dp, vertical = 12.dp),
                    contentAlignment = Alignment.Center
                ) {
                    if (nicknameInput.isEmpty()) {
                        Text(
                            text = "你的昵称",
                            color = GuaColors.TextSecondary,
                            fontSize = 15.sp
                        )
                    }
                    BasicTextField(
                        value = nicknameInput,
                        onValueChange = {
                            if (it.length <= 16) {
                                nicknameEdited = true
                                nicknameInput = it
                                onNicknameChange(it)
                            }
                        },
                        enabled = !isEntering,
                        singleLine = true,
                        cursorBrush = SolidColor(GuaColors.Accent),
                        textStyle = TextStyle(
                            color = GuaColors.TextPrimary,
                            fontSize = 15.sp,
                            fontWeight = FontWeight.Medium,
                            textAlign = TextAlign.Center
                        ),
                        modifier = Modifier.fillMaxWidth()
                    )
                }
            }

            // 空白临时房间号 + 进房默认开麦
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .clip(RoundedCornerShape(20.dp))
                    .background(GuaColors.Surface)
                    .border(1.dp, GuaColors.Border, RoundedCornerShape(20.dp))
                    .padding(16.dp),
                verticalArrangement = Arrangement.spacedBy(14.dp)
            ) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .clip(RoundedCornerShape(14.dp))
                        .background(GuaColors.InputBg)
                        .border(1.dp, GuaColors.Border, RoundedCornerShape(14.dp))
                        .padding(start = 14.dp, end = 8.dp, top = 8.dp, bottom = 8.dp),
                    verticalAlignment = Alignment.CenterVertically
                ) {
                    Box(modifier = Modifier.weight(1f)) {
                        if (roomCode.isEmpty()) {
                            Text(
                                text = "输入房间号",
                                color = GuaColors.TextSecondary,
                                fontSize = 15.sp
                            )
                        }
                        BasicTextField(
                            value = roomCode,
                            onValueChange = { input ->
                                val filtered = input.filter { ch ->
                                    ch in 'a'..'z' || ch in 'A'..'Z' || ch in '0'..'9' || ch == '-' || ch == '_'
                                }.take(32)
                                roomCode = filtered
                            },
                            enabled = !isEntering,
                            singleLine = true,
                            cursorBrush = SolidColor(GuaColors.Accent),
                            textStyle = TextStyle(
                                color = GuaColors.TextPrimary,
                                fontSize = 16.sp,
                                fontWeight = FontWeight.SemiBold,
                                fontFamily = FontFamily.Monospace
                            ),
                            modifier = Modifier.fillMaxWidth()
                        )
                    }

                    Box(
                        modifier = Modifier
                            .size(34.dp)
                            .clip(RoundedCornerShape(10.dp))
                            .background(Color(0x0FFFFFFF))
                            .clickable(enabled = !isEntering) {
                                roomCode = Random.nextInt(1000, 10000).toString()
                            },
                        contentAlignment = Alignment.Center
                    ) {
                        Icon(
                            imageVector = Icons.Rounded.Casino,
                            contentDescription = "随机房间号",
                            tint = Color(0xFFA5B4FC),
                            modifier = Modifier.size(18.dp)
                        )
                    }
                }

                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween
                ) {
                    Text(
                        text = "进房开启麦克风",
                        color = Color(0xFFCBD5E1),
                        fontSize = 13.sp
                    )
                    Switch(
                        checked = joinMicEnabled,
                        onCheckedChange = onJoinMicToggle,
                        enabled = !isEntering,
                        colors = SwitchDefaults.colors(
                            checkedThumbColor = Color.White,
                            checkedTrackColor = GuaColors.Accent,
                            uncheckedThumbColor = Color.White,
                            uncheckedTrackColor = Color(0xFF334155)
                        )
                    )
                }
            }
        }

        Spacer(modifier = Modifier.height(24.dp))

        // 主进房按钮（进房准备期锁定表单并显示转圈 +「正在进入…」）
        Button(
            onClick = {
                val targetRoom = roomCode.trim().ifBlank {
                    Random.nextInt(1000, 10000).toString().also { roomCode = it }
                }
                onEnterRoom(targetRoom)
            },
            enabled = !isEntering,
            shape = RoundedCornerShape(18.dp),
            colors = ButtonDefaults.buttonColors(
                containerColor = Color.Transparent,
                disabledContainerColor = Color.Transparent
            ),
            modifier = Modifier
                .fillMaxWidth()
                .height(52.dp)
                .alpha(if (isEntering) 0.78f else 1f)
                .clip(RoundedCornerShape(18.dp))
                .background(
                    Brush.linearGradient(listOf(GuaColors.Accent, GuaColors.AccentEnd))
                )
        ) {
            if (isEntering) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    CircularProgressIndicator(
                        color = Color.White,
                        strokeWidth = 2.dp,
                        modifier = Modifier.size(16.dp)
                    )
                    Text(
                        text = "正在进入…",
                        color = Color.White,
                        fontSize = 15.sp,
                        fontWeight = FontWeight.SemiBold
                    )
                }
            } else {
                Text(
                    text = "进入房间",
                    color = Color.White,
                    fontSize = 15.sp,
                    fontWeight = FontWeight.SemiBold
                )
            }
        }
    }
}
