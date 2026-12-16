import { extractSingleEmojiCode, tokenizeEmojiText } from '../../core/protocol/messageValidator';
import { getEmojiByCode } from '../assets/sharedAssets';

interface EmojiRichTextProps {
  text: string;
  allowEnlargeSingle?: boolean;
  className?: string;
}

export function EmojiRichText({
  text,
  allowEnlargeSingle = true,
  className = 'text-sm text-slate-200 leading-relaxed break-words whitespace-pre-wrap',
}: EmojiRichTextProps) {
  if (allowEnlargeSingle) {
    const singleCode = extractSingleEmojiCode(text);
    const singleEmoji = singleCode ? getEmojiByCode(singleCode) : undefined;
    if (singleEmoji) {
      return (
        <div className="py-0.5">
          <img
            src={singleEmoji.src}
            alt={singleEmoji.label}
            title={`:${singleEmoji.code}:`}
            className="w-11 h-11 object-contain select-none"
          />
        </div>
      );
    }
  }

  const segments = tokenizeEmojiText(text);
  return (
    <span className={className}>
      {segments.map((seg, idx) => {
        if (seg.type === 'text') {
          return <span key={idx}>{seg.value}</span>;
        }
        const emoji = getEmojiByCode(seg.code);
        if (!emoji) {
          return <span key={idx}>{seg.raw}</span>;
        }
        return (
          <img
            key={idx}
            src={emoji.src}
            alt={emoji.label}
            className="inline-block align-middle w-5 h-5 mx-0.5 object-contain select-none"
          />
        );
      })}
    </span>
  );
}
