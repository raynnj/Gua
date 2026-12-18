import { describe, expect, it } from 'vitest';
import validFixtures from '@shared/protocol-fixtures/valid_packets.json';
import {
  MAX_TEXT_UTF8_BYTES,
  extractSingleEmojiCode,
  tokenizeEmojiText,
  trimToUtf8Bytes,
  utf8ByteLength,
  validateTextMessage,
} from './messageValidator';
import { JsonPacketCodec, isFileChat, isTextChat } from './protocolModels';

describe('protocolModels & shared fixtures', () => {
  const codec = new JsonPacketCodec();

  it('round-trips every shared cross-platform protocol fixture', () => {
    for (const [name, fixture] of Object.entries(validFixtures)) {
      const encoded = codec.encode(fixture);
      expect(encoded.length, `${name} must fit within 900B`).toBeLessThanOrEqual(900);
      const decoded = codec.decode(encoded);
      expect(decoded).toEqual(fixture);
    }
  });

  it('ignores unknown keys safely when decoding forward-compatible packets', () => {
    const raw = new TextEncoder().encode(
      JSON.stringify({
        v: 1,
        k: 'presence',
        uid: 'u_1',
        ts: 1765800000000,
        extraRoot: true,
        d: { name: '测试', avatar: 1, joinedAt: 100, futureField: 'ok' },
      }),
    );
    const decoded = codec.decode(raw);
    expect(decoded).not.toBeNull();
    expect(decoded?.k).toBe('presence');
  });

  it('distinguishes text and file messages for danmaku filtering', () => {
    expect(isTextChat(validFixtures.chat_text.d as never)).toBe(true);
    expect(isFileChat(validFixtures.chat_text.d as never)).toBe(false);
    expect(isTextChat(validFixtures.chat_file_image.d as never)).toBe(false);
    expect(isFileChat(validFixtures.chat_file_image.d as never)).toBe(true);
  });
});

describe('messageValidator (UTF-8 bytes & inline emoji)', () => {
  it('enforces 680 UTF-8 bytes rather than JS UTF-16 string length', () => {
    // 226 个汉字 = 678 字节（合法），227 个汉字 = 681 字节（超限）
    const okChinese = '瓜'.repeat(226);
    expect(utf8ByteLength(okChinese)).toBe(678);
    expect(validateTextMessage(okChinese)).toEqual({ ok: true, byteLength: 678 });

    const tooLongChinese = '瓜'.repeat(227);
    expect(utf8ByteLength(tooLongChinese)).toBe(681);
    expect(validateTextMessage(tooLongChinese)).toEqual({
      ok: false,
      reason: 'too_long',
      byteLength: 681,
    });

    // 4-byte emoji (170 * 4 = 680 ok, 171 * 4 = 684 rejected)
    const okEmoji = '🔥'.repeat(170);
    expect(utf8ByteLength(okEmoji)).toBe(MAX_TEXT_UTF8_BYTES);
    expect(validateTextMessage(okEmoji).ok).toBe(true);

    const tooLongEmoji = '🔥'.repeat(171);
    expect(validateTextMessage(tooLongEmoji).ok).toBe(false);
  });

  it('detects single-emoji messages and tokenizes mixed text/emoji cleanly', () => {
    expect(extractSingleEmojiCode('  ::heart::  ')).toBe('heart');
    expect(extractSingleEmojiCode('你好::heart::')).toBeNull();
    expect(extractSingleEmojiCode('::heart::::gg::')).toBeNull();

    expect(tokenizeEmojiText('快上线::heart::冲::fire::!')).toEqual([
      { type: 'text', value: '快上线' },
      { type: 'emoji', code: 'heart', raw: '::heart::' },
      { type: 'text', value: '冲' },
      { type: 'emoji', code: 'fire', raw: '::fire::' },
      { type: 'text', value: '!' },
    ]);
  });

  it('truncates UTF-8 strings safely without splitting multi-byte CJK or emoji surrogate pairs', () => {
    expect(trimToUtf8Bytes('瓜瓜瓜', 6)).toBe('瓜瓜');
    expect(trimToUtf8Bytes('瓜瓜瓜', 7)).toBe('瓜瓜');
    expect(trimToUtf8Bytes('🔥A🔥', 5)).toBe('🔥A');
    expect(trimToUtf8Bytes('🔥A🔥', 8)).toBe('🔥A');
    expect(utf8ByteLength(trimToUtf8Bytes('🔥瓜'.repeat(50), 25))).toBeLessThanOrEqual(25);
  });
});
