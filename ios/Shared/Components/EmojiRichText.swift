import GuaCore
import SwiftUI

/// 支持行内 ::code:: 动图表情的富文本组件：
/// - 去首尾空格后仅含单个已知表情时，在聊天流自动放大为 52pt 渲染
/// - 图文混排时使用轻量行内流式布局渲染真实动图 WebP
public struct EmojiRichTextView: View {
    public let text: String
    public var textColor: Color = GuaColors.textPrimary
    public var fontSize: CGFloat = 14
    public var allowLargeSingleEmoji: Bool = true

    public init(
        text: String,
        textColor: Color = GuaColors.textPrimary,
        fontSize: CGFloat = 14,
        allowLargeSingleEmoji: Bool = true
    ) {
        self.text = text
        self.textColor = textColor
        self.fontSize = fontSize
        self.allowLargeSingleEmoji = allowLargeSingleEmoji
    }

    public var body: some View {
        if allowLargeSingleEmoji,
           let singleCode = MessageValidator.extractSingleEmojiCode(text, knownCodes: CustomEmojis.knownSet) {
            CustomEmojiIconView(code: singleCode, size: 52)
                .padding(.top, 4)
        } else {
            let segments = MessageValidator.parseTextSegments(text, knownCodes: CustomEmojis.knownSet)
            let hasEmoji = segments.contains { if case .emoji = $0 { return true }; return false }
            if !hasEmoji {
                Text(text)
                    .font(.system(size: fontSize))
                    .foregroundStyle(textColor)
                    .lineSpacing(fontSize * 0.35)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                InlineEmojiFlowLayout(spacing: 2, lineSpacing: 4) {
                    ForEach(Array(tokenize(segments).enumerated()), id: \.offset) { _, token in
                        switch token {
                        case .word(let str):
                            Text(str)
                                .font(.system(size: fontSize))
                                .foregroundStyle(textColor)
                        case .emoji(let code):
                            CustomEmojiIconView(code: code, size: fontSize * 1.45)
                        }
                    }
                }
            }
        }
    }

    private enum InlineToken {
        case word(String)
        case emoji(String)
    }

    /// 将纯文本按空白/CJK 单字自然切分，使图文混排在窄屏和横屏弹幕都能流畅折行。
    private func tokenize(_ segments: [TextSegment]) -> [InlineToken] {
        var tokens: [InlineToken] = []
        for seg in segments {
            switch seg {
            case .emoji(let code):
                tokens.append(.emoji(code))
            case .plain(let raw):
                var buffer = ""
                for ch in raw {
                    let isAsciiWord = ch.isASCII && !ch.isWhitespace
                    if isAsciiWord {
                        buffer.append(ch)
                    } else {
                        if !buffer.isEmpty {
                            tokens.append(.word(buffer))
                            buffer = ""
                        }
                        if ch == "\n" {
                            continue
                        }
                        tokens.append(.word(String(ch)))
                    }
                }
                if !buffer.isEmpty {
                    tokens.append(.word(buffer))
                }
            }
        }
        return tokens
    }
}

/// 轻量自折行流式布局，用于渲染行内文字与动图 WebP 表情。
private struct InlineEmojiFlowLayout: Layout {
    var spacing: CGFloat = 2
    var lineSpacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .greatestFiniteMagnitude
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var lineHeight: CGFloat = 0
        var maxUsedWidth: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > 0 && currentX + size.width > maxWidth {
                currentY += lineHeight + lineSpacing
                currentX = 0
                lineHeight = 0
            }
            maxUsedWidth = max(maxUsedWidth, currentX + size.width)
            currentX += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
        return CGSize(width: maxUsedWidth, height: currentY + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var rows: [[(LayoutSubview, CGSize)]] = [[]]
        var currentX: CGFloat = 0

        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            if currentX > 0 && currentX + size.width > bounds.width {
                rows.append([])
                currentX = 0
            }
            rows[rows.count - 1].append((subview, size))
            currentX += size.width + spacing
        }

        var y = bounds.minY
        for row in rows {
            let rowHeight = row.map(\.1.height).max() ?? 0
            var x = bounds.minX
            for (subview, size) in row {
                let centeredY = y + (rowHeight - size.height) / 2
                subview.place(
                    at: CGPoint(x: x, y: centeredY),
                    proposal: ProposedViewSize(width: size.width, height: size.height)
                )
                x += size.width + spacing
            }
            y += rowHeight + lineSpacing
        }
    }
}
