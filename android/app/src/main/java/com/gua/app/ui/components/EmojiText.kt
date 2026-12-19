package com.gua.app.ui.components

import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.text.InlineTextContent
import androidx.compose.foundation.text.appendInlineContent
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.Placeholder
import androidx.compose.ui.text.PlaceholderVerticalAlign
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import coil.compose.AsyncImage
import coil.request.ImageRequest
import com.gua.app.core.protocol.MessageValidator
import com.gua.app.core.protocol.TextSegment
import com.gua.app.ui.theme.GuaColors

/**
 * 68 套跨端共享动图表情目录（含 64 套常用小黄脸与 4 套经典编码，与 shared/emojis/manifest.json 一致）。
 */
object CustomEmojis {
    val ALL_CODES = listOf(
        "grin", "joy", "rofl", "laugh", "grin_sweat", "blush", "wink", "chuckle", "party", "star_struck",
        "love", "heart_eyes", "kiss", "hug", "relieved", "halo",
        "cool", "smirk", "yum", "drool", "tongue", "zany", "nerd", "money",
        "salute", "nod", "shake_head", "thinking", "eyebrow", "monocle", "shush", "zipper", "peeking", "flushed",
        "melting", "upside_down", "grimace", "unamused", "eye_roll", "expressionless", "exhale", "yawn",
        "pleading", "holding_tears", "happy_cry", "cry", "sob", "anxious",
        "scream", "mind_blown", "shaking", "dizzy", "woozy", "angry", "rage", "cursing", "triumph",
        "hot", "cold", "sleep", "vomit", "clown", "devil", "skull",
        "heart", "fire", "doge", "gg"
    )
    val KNOWN_SET = ALL_CODES.toSet()
}

@Composable
fun CustomEmojiIcon(
    code: String,
    size: Dp,
    modifier: Modifier = Modifier
) {
    val context = LocalContext.current
    val request = remember(code) {
        ImageRequest.Builder(context)
            .data("file:///android_asset/emojis/$code.webp")
            .build()
    }
    AsyncImage(
        model = request,
        contentDescription = code,
        contentScale = ContentScale.Fit,
        modifier = modifier.size(size)
    )
}

/**
 * 渲染支持 ::code:: 行内动图表情的文字；
 * 若去空格后仅含单个已知表情，在聊天流中自动放大展示。
 */
@Composable
fun EmojiRichText(
    text: String,
    color: Color = GuaColors.TextPrimary,
    fontSize: TextUnit = 14.sp,
    allowLargeSingleEmoji: Boolean = true,
    modifier: Modifier = Modifier
) {
    val singleCode = if (allowLargeSingleEmoji) {
        MessageValidator.extractSingleEmojiCode(text, CustomEmojis.KNOWN_SET)
    } else {
        null
    }
    if (singleCode != null) {
        Box(modifier = modifier.padding(top = 4.dp)) {
            CustomEmojiIcon(code = singleCode, size = 52.dp)
        }
        return
    }

    val segments = remember(text) { MessageValidator.parseTextSegments(text, CustomEmojis.KNOWN_SET) }
    val usedCodes = remember(segments) {
        segments.filterIsInstance<TextSegment.Emoji>().map { it.code }.toSet()
    }
    val annotated = remember(segments) {
        buildAnnotatedString {
            for (seg in segments) {
                when (seg) {
                    is TextSegment.Plain -> append(seg.text)
                    is TextSegment.Emoji -> appendInlineContent(seg.code, "::${seg.code}::")
                }
            }
        }
    }
    val inlineContent = remember(usedCodes, fontSize) {
        usedCodes.associateWith { code ->
            val slotSp = (fontSize.value * 1.4f).sp
            InlineTextContent(
                placeholder = Placeholder(
                    width = slotSp,
                    height = slotSp,
                    placeholderVerticalAlign = PlaceholderVerticalAlign.TextCenter
                )
            ) {
                Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                    CustomEmojiIcon(code = code, size = (fontSize.value * 1.3f).dp)
                }
            }
        }
    }

    Text(
        text = annotated,
        inlineContent = inlineContent,
        color = color,
        fontSize = fontSize,
        lineHeight = (fontSize.value * 1.45f).sp,
        modifier = modifier
    )
}
