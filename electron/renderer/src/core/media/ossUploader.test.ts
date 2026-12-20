import { createHmac } from 'node:crypto';
import { describe, expect, it } from 'vitest';
import type { CloudConfig } from '../../config/cloudConfig';
import {
  DEFAULT_CHUNK_SIZE_BYTES,
  buildCompleteMultipartXml,
  buildOssPresignedUrl,
  computeChunkSize,
  extractUploadIdFromXml,
  inferMimeType,
  resolveFileKind,
  resolveSignedOssGetUrl,
  sanitizeFileExtension,
} from './ossUploader';

describe('ossUploader multipart helpers & OSS V1 signatures', () => {
  it('computes 5MB chunks up to 50GB and scales up cleanly beyond 50GB', () => {
    expect(computeChunkSize(20 * 1024 * 1024)).toBe(DEFAULT_CHUNK_SIZE_BYTES);
    expect(computeChunkSize(45 * 1024 * 1024 * 1024)).toBe(DEFAULT_CHUNK_SIZE_BYTES);
    // 80 GB / 10,000 parts = 8.192 MB -> 9 MB chunks so part count <= 10,000
    const chunk80G = computeChunkSize(80 * 1024 * 1024 * 1024);
    expect(chunk80G).toBeGreaterThan(DEFAULT_CHUNK_SIZE_BYTES);
    expect(Math.ceil((80 * 1024 * 1024 * 1024) / chunk80G)).toBeLessThanOrEqual(10_000);
  });

  it('generates exact OSS V1 presigned signatures for Initiate, UploadPart, Complete, and Abort', async () => {
    const expires = 1765890000;
    const cases = [
      {
        method: 'POST' as const,
        contentType: 'video/mp4',
        subResource: 'uploads',
        canonical: '/my-bucket/gua/20261217/abc123.mp4?uploads',
      },
      {
        method: 'PUT' as const,
        contentType: 'application/octet-stream',
        subResource: 'partNumber=2&uploadId=UID_999',
        canonical: '/my-bucket/gua/20261217/abc123.mp4?partNumber=2&uploadId=UID_999',
      },
      {
        method: 'POST' as const,
        contentType: 'application/xml',
        subResource: 'uploadId=UID_999',
        canonical: '/my-bucket/gua/20261217/abc123.mp4?uploadId=UID_999',
      },
      {
        method: 'DELETE' as const,
        contentType: '',
        subResource: 'uploadId=UID_999',
        canonical: '/my-bucket/gua/20261217/abc123.mp4?uploadId=UID_999',
      },
    ];

    for (const c of cases) {
      const { signedUrl } = await buildOssPresignedUrl({
        method: c.method,
        endpoint: 'https://oss-cn-hangzhou.aliyuncs.com',
        bucket: 'my-bucket',
        objectKey: 'gua/20261217/abc123.mp4',
        contentType: c.contentType,
        accessKeyId: 'AK_TEST',
        accessKeySecret: 'SK_SECRET_123',
        subResource: c.subResource,
        expiresSec: expires,
      });

      const stringToSign = `${c.method}\n\n${c.contentType}\n${expires}\n${c.canonical}`;
      const expectedSig = createHmac('sha1', 'SK_SECRET_123')
        .update(stringToSign, 'utf8')
        .digest('base64');

      const parsed = new URL(signedUrl);
      expect(parsed.searchParams.get('OSSAccessKeyId')).toBe('AK_TEST');
      expect(parsed.searchParams.get('Expires')).toBe(String(expires));
      expect(parsed.searchParams.get('Signature')).toBe(expectedSig);
    }
  });

  it('extracts UploadId and serializes CompleteMultipartUpload XML sorted by PartNumber', () => {
    const xmlResp =
      '<?xml version="1.0" encoding="UTF-8"?><InitiateMultipartUploadResult><UploadId>0004B9894A22E5B1888A1E29F8236E2D</UploadId></InitiateMultipartUploadResult>';
    expect(extractUploadIdFromXml(xmlResp)).toBe('0004B9894A22E5B1888A1E29F8236E2D');

    const body = buildCompleteMultipartXml([
      { partNumber: 3, etag: 'CCC' },
      { partNumber: 1, etag: '"AAA"' },
      { partNumber: 2, etag: 'BBB' },
    ]);
    expect(body).toBe(
      '<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>"AAA"</ETag></Part><Part><PartNumber>2</PartNumber><ETag>"BBB"</ETag></Part><Part><PartNumber>3</PartNumber><ETag>"CCC"</ETag></Part></CompleteMultipartUpload>',
    );
  });

  it('resolves file kinds and infers MIME types from extensions when MIME is missing or generic', () => {
    expect(resolveFileKind('image/gif', 'a.gif')).toBe('gif');
    expect(resolveFileKind('image/webp', 'a.webp')).toBe('image');
    expect(resolveFileKind('video/mp4', 'clip.mp4')).toBe('video');
    expect(resolveFileKind('', 'recording.MOV')).toBe('video');
    expect(resolveFileKind('application/octet-stream', 'highlight.mkv')).toBe('video');
    expect(resolveFileKind('application/octet-stream', 'shot.png')).toBe('image');
    expect(resolveFileKind('application/zip', 'modpack.zip')).toBe('file');
    expect(resolveFileKind('', 'notes.ts')).toBe('file');

    expect(inferMimeType('', 'clip.mp4')).toBe('video/mp4');
    expect(inferMimeType('application/octet-stream', 'clip.MOV')).toBe('video/quicktime');
    expect(inferMimeType('video/webm', 'clip.mp4')).toBe('video/webm');
    expect(inferMimeType('', 'shot.webp')).toBe('image/webp');
    expect(inferMimeType('', 'readme.pdf')).toBe('application/octet-stream');
  });

  it('signs private OSS bucket GET URLs with 30-min quantized expiry and ignores external URLs', async () => {
    const cfg: CloudConfig = {
      artcAppId: '',
      artcAppKey: '',
      livePushDomain: '',
      livePlayDomain: '',
      liveAppName: 'gua',
      liveAuthKey: '',
      ossEndpoint: 'https://oss-cn-shanghai.aliyuncs.com',
      ossBucket: 'misc-raynnj',
      ossAccessKeyId: 'AK_TEST',
      ossAccessKeySecret: 'SK_SECRET_123',
      ossPublicBaseUrl: 'https://files.raynnj.top',
    };
    const nowSec = 1765980000;
    const expectedExpires = (Math.floor(nowSec / 1800) + 2) * 1800;
    const expectedSig = createHmac('sha1', 'SK_SECRET_123')
      .update(`GET\n\n\n${expectedExpires}\n/misc-raynnj/gua/20261217/pic.png`, 'utf8')
      .digest('base64');

    const rawDefault = 'https://misc-raynnj.oss-cn-shanghai.aliyuncs.com/gua/20261217/pic.png';
    const signedDefault = await resolveSignedOssGetUrl(cfg, rawDefault, { nowSec });
    expect(signedDefault).toBe(
      `${rawDefault}?OSSAccessKeyId=AK_TEST&Expires=${expectedExpires}&Signature=${encodeURIComponent(expectedSig)}`,
    );

    const rawCustom = 'https://files.raynnj.top/gua/20261217/pic.png';
    const signedCustom = await resolveSignedOssGetUrl(cfg, rawCustom, { nowSec });
    expect(signedCustom).toBe(
      `${rawCustom}?OSSAccessKeyId=AK_TEST&Expires=${expectedExpires}&Signature=${encodeURIComponent(expectedSig)}`,
    );

    // Already signed or external URLs stay untouched
    expect(await resolveSignedOssGetUrl(cfg, signedDefault, { nowSec })).toBe(signedDefault);
    expect(await resolveSignedOssGetUrl(cfg, 'https://example.com/other.png', { nowSec })).toBe(
      'https://example.com/other.png',
    );
  });

  it('sanitizes file extensions and XML-escapes ETag values', () => {
    expect(sanitizeFileExtension('boss.WEBP')).toBe('webp');
    expect(sanitizeFileExtension('weird.a?b=1')).toBe('');
    expect(sanitizeFileExtension('space.a b')).toBe('');
    expect(sanitizeFileExtension('cjk.图片')).toBe('');
    expect(sanitizeFileExtension('noext')).toBe('');

    const xml = buildCompleteMultipartXml([{ partNumber: 1, etag: 'a&b<c>' }]);
    expect(xml).toBe(
      '<CompleteMultipartUpload><Part><PartNumber>1</PartNumber><ETag>"a&amp;b&lt;c&gt;"</ETag></Part></CompleteMultipartUpload>',
    );
  });
});
