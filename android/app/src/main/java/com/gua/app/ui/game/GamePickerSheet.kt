package com.gua.app.ui.game

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.grid.GridCells
import androidx.compose.foundation.lazy.grid.LazyVerticalGrid
import androidx.compose.foundation.lazy.grid.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.rounded.Close
import androidx.compose.material.icons.rounded.SportsEsports
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import coil.compose.AsyncImage
import coil.decode.SvgDecoder
import coil.request.ImageRequest
import com.gua.app.core.game.ActiveGameTableUi
import com.gua.app.core.game.GameManifestEntry
import com.gua.app.core.protocol.GamePhases
import com.gua.app.ui.components.PresetAvatar
import com.gua.app.ui.theme.GuaColors

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun GamePickerSheet(
    catalog: List<GameManifestEntry>,
    activeTables: List<ActiveGameTableUi>,
    onCreateGame: (GameManifestEntry) -> Unit,
    onJoinTable: (ActiveGameTableUi) -> Unit,
    onDismiss: () -> Unit
) {
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = GuaColors.Surface,
        contentColor = GuaColors.TextPrimary
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .navigationBarsPadding()
                .padding(horizontal = 16.dp)
                .padding(bottom = 20.dp),
            verticalArrangement = Arrangement.spacedBy(14.dp)
        ) {
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    Icon(
                        imageVector = Icons.Rounded.SportsEsports,
                        contentDescription = null,
                        tint = GuaColors.AccentEnd,
                        modifier = Modifier.size(20.dp)
                    )
                    Text(
                        text = "小游戏",
                        color = GuaColors.TextPrimary,
                        fontSize = 17.sp,
                        fontWeight = FontWeight.SemiBold
                    )
                }
                Box(
                    modifier = Modifier
                        .size(32.dp)
                        .clip(CircleShape)
                        .clickable { onDismiss() },
                    contentAlignment = Alignment.Center
                ) {
                    Icon(
                        imageVector = Icons.Rounded.Close,
                        contentDescription = "关闭",
                        tint = GuaColors.TextSecondary,
                        modifier = Modifier.size(18.dp)
                    )
                }
            }

            if (activeTables.isNotEmpty()) {
                Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                    Text(
                        text = "房间进行中（${activeTables.size} 桌）",
                        color = GuaColors.TextSecondary,
                        fontSize = 12.sp,
                        fontWeight = FontWeight.Medium
                    )
                    activeTables.forEach { table ->
                        ActiveTableRow(
                            table = table,
                            onJoin = {
                                onDismiss()
                                onJoinTable(table)
                            }
                        )
                    }
                }
            }

            Text(
                text = "开一局新游戏",
                color = GuaColors.TextSecondary,
                fontSize = 12.sp,
                fontWeight = FontWeight.Medium
            )

            if (catalog.isEmpty()) {
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(vertical = 24.dp),
                    contentAlignment = Alignment.Center
                ) {
                    Text(
                        text = "暂无可用小游戏",
                        color = GuaColors.TextSecondary,
                        fontSize = 13.sp
                    )
                }
            } else {
                LazyVerticalGrid(
                    columns = GridCells.Fixed(2),
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                    verticalArrangement = Arrangement.spacedBy(10.dp),
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(((catalog.size + 1) / 2 * 116).coerceIn(120, 320).dp)
                ) {
                    items(catalog, key = { it.id }) { game ->
                        GameCatalogCard(
                            game = game,
                            onClick = {
                                onDismiss()
                                onCreateGame(game)
                            }
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun ActiveTableRow(
    table: ActiveGameTableUi,
    onJoin: () -> Unit
) {
    val phaseLabel = when (table.phase) {
        GamePhases.PLAYING -> "对战中"
        GamePhases.ENDED -> "结算中"
        else -> "等人中"
    }
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(14.dp))
            .background(GuaColors.Elevated)
            .border(1.dp, GuaColors.AccentEnd.copy(alpha = 0.35f), RoundedCornerShape(14.dp))
            .clickable { onJoin() }
            .padding(horizontal = 12.dp, vertical = 10.dp),
        horizontalArrangement = Arrangement.SpaceBetween,
        verticalAlignment = Alignment.CenterVertically
    ) {
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(6.dp)
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp)
            ) {
                Text(
                    text = table.gameName,
                    color = GuaColors.TextPrimary,
                    fontSize = 14.sp,
                    fontWeight = FontWeight.SemiBold,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis
                )
                Text(
                    text = "$phaseLabel · ${table.players.size}/${table.maxPlayers}",
                    color = GuaColors.AccentEnd,
                    fontSize = 11.sp,
                    modifier = Modifier
                        .clip(RoundedCornerShape(6.dp))
                        .background(GuaColors.AccentEnd.copy(alpha = 0.16f))
                        .padding(horizontal = 6.dp, vertical = 2.dp)
                )
            }
            Row(
                horizontalArrangement = Arrangement.spacedBy(4.dp),
                verticalAlignment = Alignment.CenterVertically
            ) {
                table.players.take(5).forEach { p ->
                    PresetAvatar(avatarId = p.avatarId, size = 22.dp)
                }
                if (table.spectatorCount > 0) {
                    Text(
                        text = "+${table.spectatorCount} 观战",
                        color = GuaColors.TextSecondary,
                        fontSize = 11.sp,
                        modifier = Modifier.padding(start = 4.dp)
                    )
                }
            }
        }

        Box(
            modifier = Modifier
                .clip(RoundedCornerShape(10.dp))
                .background(
                    if (table.canJoinAsPlayer) {
                        Brush.linearGradient(listOf(GuaColors.Accent, GuaColors.AccentEnd))
                    } else {
                        Brush.linearGradient(listOf(GuaColors.Surface, GuaColors.Surface))
                    }
                )
                .border(
                    width = if (table.canJoinAsPlayer) 0.dp else 1.dp,
                    color = GuaColors.Border,
                    shape = RoundedCornerShape(10.dp)
                )
                .padding(horizontal = 12.dp, vertical = 7.dp)
        ) {
            Text(
                text = if (table.canJoinAsPlayer) "加入" else "观战",
                color = Color.White,
                fontSize = 12.sp,
                fontWeight = FontWeight.SemiBold
            )
        }
    }
}

@Composable
private fun GameCatalogCard(
    game: GameManifestEntry,
    onClick: () -> Unit
) {
    val context = LocalContext.current
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(14.dp))
            .background(GuaColors.Elevated)
            .border(1.dp, GuaColors.Border, RoundedCornerShape(14.dp))
            .clickable { onClick() }
            .padding(12.dp),
        verticalArrangement = Arrangement.spacedBy(8.dp)
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically
        ) {
            if (game.icon.isNotBlank()) {
                AsyncImage(
                    model = ImageRequest.Builder(context)
                        .data("file:///android_asset/games/${game.icon}")
                        .decoderFactory(SvgDecoder.Factory())
                        .build(),
                    contentDescription = game.name,
                    contentScale = ContentScale.Fit,
                    modifier = Modifier
                        .size(40.dp)
                        .clip(RoundedCornerShape(10.dp))
                )
            } else {
                Box(
                    modifier = Modifier
                        .size(40.dp)
                        .clip(RoundedCornerShape(10.dp))
                        .background(GuaColors.Accent.copy(alpha = 0.2f)),
                    contentAlignment = Alignment.Center
                ) {
                    Icon(
                        imageVector = Icons.Rounded.SportsEsports,
                        contentDescription = null,
                        tint = GuaColors.AccentEnd,
                        modifier = Modifier.size(22.dp)
                    )
                }
            }
            Text(
                text = "${game.minPlayers}-${game.maxPlayers}人",
                color = GuaColors.TextSecondary,
                fontSize = 11.sp,
                modifier = Modifier
                    .clip(RoundedCornerShape(999.dp))
                    .background(Color.White.copy(alpha = 0.06f))
                    .padding(horizontal = 7.dp, vertical = 2.dp)
            )
        }
        Column {
            Text(
                text = game.name,
                color = GuaColors.TextPrimary,
                fontSize = 14.sp,
                fontWeight = FontWeight.SemiBold,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis
            )
            if (game.subtitle.isNotBlank()) {
                Spacer(modifier = Modifier.height(2.dp))
                Text(
                    text = game.subtitle,
                    color = GuaColors.TextSecondary,
                    fontSize = 11.sp,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis
                )
            }
        }
    }
}
