import { createHash } from 'node:crypto';
import { describe, expect, it } from 'vitest';
import {
  buildArtcBase64Token,
  buildRtsPlayUrl,
  buildWhipPushUrl,
  computeArtcTokenHash,
} from './aliyunSigner';
import { md5Hex } from './md5';

describe('aliyunSigner (specs/signing.md vectors)', () => {
  it('matches official Aliyun ARTC SHA-256 token vector', async () => {
    const hash = await computeArtcTokenHash('abc', 'abckey', 'abcChannel', 'abcUser', 1699423634, '');
    expect(hash).toBe('3c9ee8d9f8734f0b7560ed8022a0590659113955819724fc9345ab8eedf84f31');
  });

  it('builds single-parameter Base64 JSON token with lowercase keys', async () => {
    const b64 = await buildArtcBase64Token({
      appId: 'abc',
      appKey: 'abckey',
      channelId: 'abcChannel',
      userId: 'abcUser',
      timestampSec: 1699423634,
      nonce: '',
    });
    const decoded = JSON.parse(Buffer.from(b64, 'base64').toString('utf8'));
    expect(decoded).toEqual({
      appid: 'abc',
      channelid: 'abcChannel',
      userid: 'abcUser',
      nonce: '',
      timestamp: 1699423634,
      token: '3c9ee8d9f8734f0b7560ed8022a0590659113955819724fc9345ab8eedf84f31',
    });
  });

  it('matches OpenSSL MD5 for UTF-8 strings and specs/signing.md live auth vector', () => {
    const samples = [
      '',
      'abc',
      '你好Gua🔥',
      '/gua/laowang-1765803600-0-0-testLiveKey123',
    ];
    for (const s of samples) {
      const expected = createHash('md5').update(s, 'utf8').digest('hex');
      expect(md5Hex(s)).toBe(expected);
    }

    const expectedMd5 = createHash('md5')
      .update('/gua/laowang-1765803600-0-0-testLiveKey123', 'utf8')
      .digest('hex');

    const whip = buildWhipPushUrl({
      pushDomain: 'push.raynnj.top',
      appName: 'gua',
      streamName: 'laowang',
      authKey: 'testLiveKey123',
      timestampSec: 1765803600,
      rand: '0',
    });
    expect(whip).toBe(`https://push.raynnj.top/gua/laowang?auth_key=1765803600-0-0-${expectedMd5}`);

    const rts = buildRtsPlayUrl({
      playDomain: 'pull.raynnj.top',
      appName: 'gua',
      streamName: 'laowang',
      authKey: 'testLiveKey123',
      timestampSec: 1765803600,
      rand: '0',
    });
    expect(rts).toBe(`artc://pull.raynnj.top/gua/laowang?auth_key=1765803600-0-0-${expectedMd5}`);
  });
});
