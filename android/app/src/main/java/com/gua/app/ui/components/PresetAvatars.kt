package com.gua.app.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.unit.Dp
import coil.compose.AsyncImage
import coil.request.ImageRequest
import com.gua.app.core.protocol.AvatarSpec

data class AvatarCategory(
    val id: String,
    val label: String
)

data class PresetAvatarInfo(
    val id: Int,
    val key: String,
    val label: String,
    val category: String,
    val bgHex: Long
)

/**
 * 36 套跨端共享多元预设头像目录（编号 0..35，与 shared/avatars/manifest.json 严格一致）。
 */
object PresetAvatarCatalog {
    val CATEGORIES = listOf(
        AvatarCategory("all", "全部"),
        AvatarCategory("animals", "萌宠"),
        AvatarCategory("personas", "人物"),
        AvatarCategory("fantasy", "奇幻"),
        AvatarCategory("food", "美食"),
        AvatarCategory("vibes", "潮玩")
    )

    val ITEMS = listOf(
        PresetAvatarInfo(0, "orange_cat", "橘猫", "animals", 0xFFFFEDD5),
        PresetAvatarInfo(1, "shiba", "柴犬", "animals", 0xFFFEF9C3),
        PresetAvatarInfo(2, "cool_frog", "墨镜青蛙", "animals", 0xFFDCFCE7),
        PresetAvatarInfo(3, "gamer_bear", "耳机小熊", "animals", 0xFFF3E8FF),
        PresetAvatarInfo(4, "astronaut", "宇航员", "personas", 0xFF1E1B4B),
        PresetAvatarInfo(5, "penguin", "企鹅", "animals", 0xFFE0F2FE),
        PresetAvatarInfo(6, "ghost", "小幽灵", "fantasy", 0xFF312E81),
        PresetAvatarInfo(7, "fox", "樱花狐狸", "animals", 0xFFFFE4E6),
        PresetAvatarInfo(8, "cyber_punk", "赛博酷客", "personas", 0xFF0F172A),
        PresetAvatarInfo(9, "knight", "铁甲骑士", "personas", 0xFF1E293B),
        PresetAvatarInfo(10, "wizard", "星空法师", "personas", 0xFF2E1065),
        PresetAvatarInfo(11, "ninja", "暗影忍者", "personas", 0xFF18181B),
        PresetAvatarInfo(12, "pirate", "航海船长", "personas", 0xFF0C4A6E),
        PresetAvatarInfo(13, "chef", "甜点主厨", "personas", 0xFFFFF1F2),
        PresetAvatarInfo(14, "detective", "大侦探", "personas", 0xFFFEF3C7),
        PresetAvatarInfo(15, "lofi_girl", "耳机少女", "personas", 0xFFFCE7F3),
        PresetAvatarInfo(16, "retro_robot", "复古机器人", "fantasy", 0xFF0F172A),
        PresetAvatarInfo(17, "alien", "外星访客", "fantasy", 0xFF064E3B),
        PresetAvatarInfo(18, "slime", "蓝莓史莱姆", "fantasy", 0xFFDBEAFE),
        PresetAvatarInfo(19, "dragon", "翡翠小龙", "fantasy", 0xFFECFCCB),
        PresetAvatarInfo(20, "pumpkin", "万圣南瓜", "fantasy", 0xFF3B0764),
        PresetAvatarInfo(21, "neon_skull", "霓虹骷髅", "fantasy", 0xFF111827),
        PresetAvatarInfo(22, "ramen", "豚骨拉面", "food", 0xFFFEF3C7),
        PresetAvatarInfo(23, "boba_tea", "珍珠奶茶", "food", 0xFFFFEDD5),
        PresetAvatarInfo(24, "burger", "芝士汉堡", "food", 0xFFFEF9C3),
        PresetAvatarInfo(25, "sushi", "三文鱼寿司", "food", 0xFFE0F2FE),
        PresetAvatarInfo(26, "strawberry_cake", "草莓蛋糕", "food", 0xFFFFE4E6),
        PresetAvatarInfo(27, "avocado", "元气牛油果", "food", 0xFFDCFCE7),
        PresetAvatarInfo(28, "gamepad", "游戏手柄", "vibes", 0xFF1E1B4B),
        PresetAvatarInfo(29, "vinyl", "黑胶唱片", "vibes", 0xFF18181B),
        PresetAvatarInfo(30, "potion", "魔法药水", "vibes", 0xFF1E1B4B),
        PresetAvatarInfo(31, "camera", "复古相机", "vibes", 0xFFF1F5F9),
        PresetAvatarInfo(32, "sakura_moon", "樱月夜景", "vibes", 0xFF172554),
        PresetAvatarInfo(33, "sunset_wave", "落日山海", "vibes", 0xFF4C1D95),
        PresetAvatarInfo(34, "cactus", "墨镜仙人掌", "vibes", 0xFFFEF9C3),
        PresetAvatarInfo(35, "crown", "黄金王冠", "vibes", 0xFF3B0764)
    )

    fun byId(avatarId: Int): PresetAvatarInfo =
        ITEMS[avatarId.coerceIn(0, AvatarSpec.MAX_AVATAR_ID)]

    fun filterByCategory(categoryId: String): List<PresetAvatarInfo> =
        if (categoryId == "all") ITEMS else ITEMS.filter { it.category == categoryId }
}

/**
 * 36 套多元预设头像（直接从 shared/avatars/avatar_N.svg 资产渲染，与桌面端 100% 视觉一致）。
 */
@Composable
fun PresetAvatar(
    avatarId: Int,
    size: Dp,
    modifier: Modifier = Modifier
) {
    val info = PresetAvatarCatalog.byId(avatarId)
    val context = LocalContext.current
    val request = remember(info.id) {
        ImageRequest.Builder(context)
            .data("file:///android_asset/avatars/avatar_${info.id}.svg")
            .build()
    }
    Box(
        modifier = modifier
            .size(size)
            .clip(CircleShape)
            .background(Color(info.bgHex)),
        contentAlignment = Alignment.Center
    ) {
        AsyncImage(
            model = request,
            contentDescription = info.label,
            contentScale = ContentScale.Crop,
            modifier = Modifier.fillMaxSize()
        )
    }
}
