export const MAX_TEXT_UTF8_BYTES = 680;
export const MAX_PACKET_UTF8_BYTES = 900;
export const MAX_SYNC_BATCH_UTF8_BYTES = 880;
export const EMOJI_PATTERN = /::([a-zA-Z0-9_-]{1,24})::/g;
const SINGLE_EMOJI_PATTERN = /^::([a-zA-Z0-9_-]{1,24})::$/;

const encoder = new TextEncoder();

export function utf8ByteLength(text: string): number {
  return encoder.encode(text).length;
}

export function trimToUtf8Bytes(text: string, maxBytes: number): string {
  if (utf8ByteLength(text) <= maxBytes) return text;
  let result = '';
  let used = 0;
  for (const ch of text) {
    const chBytes = utf8ByteLength(ch);
    if (used + chBytes > maxBytes) break;
    result += ch;
    used += chBytes;
  }
  return result;
}

export type TextValidationResult =
  | { ok: true; byteLength: number }
  | { ok: false; reason: 'empty' | 'too_long'; byteLength: number };

export function validateTextMessage(text: string): TextValidationResult {
  const trimmed = text.trim();
  if (trimmed.length === 0) {
    return { ok: false, reason: 'empty', byteLength: 0 };
  }
  const byteLength = utf8ByteLength(text);
  if (byteLength > MAX_TEXT_UTF8_BYTES) {
    return { ok: false, reason: 'too_long', byteLength };
  }
  return { ok: true, byteLength };
}

export function extractSingleEmojiCode(text: string): string | null {
  const match = text.trim().match(SINGLE_EMOJI_PATTERN);
  return match ? match[1] : null;
}

export type RichTextSegment =
  | { type: 'text'; value: string }
  | { type: 'emoji'; code: string; raw: string };

export function tokenizeEmojiText(text: string): RichTextSegment[] {
  const segments: RichTextSegment[] = [];
  const regex = new RegExp(EMOJI_PATTERN.source, 'g');
  let lastIndex = 0;
  let match: RegExpExecArray | null;

  while ((match = regex.exec(text)) !== null) {
    if (match.index > lastIndex) {
      segments.push({ type: 'text', value: text.slice(lastIndex, match.index) });
    }
    segments.push({ type: 'emoji', code: match[1], raw: match[0] });
    lastIndex = match.index + match[0].length;
  }

  if (lastIndex < text.length) {
    segments.push({ type: 'text', value: text.slice(lastIndex) });
  }
  return segments;
}
