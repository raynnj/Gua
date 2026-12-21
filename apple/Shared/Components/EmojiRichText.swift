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
                let lines = tokenizeByLines(segments)
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, lineTokens in
                        if lineTokens.isEmpty {
                            Text(" ")
                                .font(.system(size: fontSize))
                        } else {
                            InlineEmojiFlowLayout(spacing: 0, lineSpacing: 4) {
                                ForEach(Array(lineTokens.enumerated()), id: \.offset) { _, token in
                                    switch token {
                                    case .word(let str):
                                        Text(str)
                                            .font(.system(size: fontSize))
                                            .foregroundStyle(textColor)
                                            .lineSpacing(fontSize * 0.25)
                                            .multilineTextAlignment(.leading)
                                    case .emoji(let code):
                                        CustomEmojiIconView(code: code, size: fontSize * 1.45)
                                            .padding(.horizontal, 1.5)
                                    }
                                }
                            }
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

    /// 将纯文本按换行符分行并合并连续非表情文本段（按空白切分以支持自然折行，同时消除中文逐字 2pt 间隙）。
    private func tokenizeByLines(_ segments: [TextSegment]) -> [[InlineToken]] {
        var lines: [[InlineToken]] = [[]]
        for seg in segments {
            switch seg {
            case .emoji(let code):
                lines[lines.count - 1].append(.emoji(code))
            case .plain(let raw):
                var buffer = ""
                for ch in raw {
                    if ch == "\r" { continue }
                    if ch == "\n" {
                        if !buffer.isEmpty {
                            appendCoalescedText(buffer, to: &lines[lines.count - 1])
                            buffer = ""
                        }
                        lines.append([])
                        continue
                    }
                    if ch.isWhitespace {
                        buffer.append(ch)
                        appendCoalescedText(buffer, to: &lines[lines.count - 1])
                        buffer = ""
                    } else {
                        buffer.append(ch)
                    }
                }
                if !buffer.isEmpty {
                    appendCoalescedText(buffer, to: &lines[lines.count - 1])
                }
            }
        }
        return lines
    }

    private func appendCoalescedText(_ str: String, to line: inout [InlineToken]) {
        guard !str.isEmpty else { return }
        line.append(.word(str))
    }
}

/// 轻量自折行流式布局，用于渲染行内文字与动图 WebP 表情；超宽词/URL 自动在容器宽度内折行。
private struct InlineEmojiFlowLayout: Layout {
    var spacing: CGFloat = 0
    var lineSpacing: CGFloat = 4

    private func measure(_ subview: LayoutSubview, maxWidth: CGFloat) -> CGSize {
        let natural = subview.sizeThatFits(.unspecified)
        if maxWidth.isFinite && maxWidth > 0 && natural.width > maxWidth {
            return subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
        }
        return natural
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .greatestFiniteMagnitude
        var currentX: CGFloat = 0
        var currentY: CGFloat = 0
        var lineHeight: CGFloat = 0
        var maxUsedWidth: CGFloat = 0

        for subview in subviews {
            let size = measure(subview, maxWidth: maxWidth)
            if currentX > 0 && currentX + size.width > maxWidth {
                currentY += lineHeight + lineSpacing
                currentX = 0
                lineHeight = 0
            }
            maxUsedWidth = max(maxUsedWidth, currentX + size.width)
            currentX += size.width + spacing
            lineHeight = max(lineHeight, size.height)
        }
        return CGSize(width: min(maxUsedWidth, maxWidth), height: currentY + lineHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width > 0 ? bounds.width : (proposal.width ?? .greatestFiniteMagnitude)
        var rows: [[(LayoutSubview, CGSize)]] = [[]]
        var currentX: CGFloat = 0

        for subview in subviews {
            let size = measure(subview, maxWidth: maxWidth)
            if currentX > 0 && currentX + size.width > maxWidth {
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
