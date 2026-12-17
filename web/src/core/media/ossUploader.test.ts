import { createHash, createHmac } from 'node:crypto';
import { describe, expect, it } from 'vitest';
import {
  DEFAULT_CHUNK_SIZE_BYTES,
  buildCompleteMultipartXml,
  buildOssPresignedUrl,
  buildS3SigV4PresignedUrl,
  computeChunkSize,
  extractUploadIdFromXml,
  resolveFileKind,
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

  it('resolves file kinds cleanly', () => {
    expect(resolveFileKind('image/gif', 'a.gif')).toBe('gif');
    expect(resolveFileKind('image/webp', 'a.webp')).toBe('image');
    expect(resolveFileKind('video/mp4', 'clip.mp4')).toBe('video');
    expect(resolveFileKind('application/zip', 'modpack.zip')).toBe('file');
  });

  it('uses endpoint directly without bucket prefix when Aliyun OSS signingHost is set for ESA proxy', async () => {
    const { signedUrl, plainUrl } = await buildOssPresignedUrl({
      method: 'PUT',
      endpoint: 'https://upload.raynnj.top',
      bucket: 'my-bucket',
      objectKey: 'gua/20261217/a.png',
      contentType: 'image/png',
      accessKeyId: 'AK_TEST',
      accessKeySecret: 'SK_SECRET_123',
      signingHost: 'my-bucket.oss-cn-hangzhou.aliyuncs.com',
      expiresSec: 1765890000,
    });
    expect(plainUrl).toBe('https://upload.raynnj.top/gua/20261217/a.png');
    expect(new URL(signedUrl).host).toBe('upload.raynnj.top');
  });

  it('generates standard S3/R2 SigV4 presigned URLs for direct R2 and ESA proxy host rewrite', async () => {
    const fixedNow = new Date('2026-12-17T03:00:00Z');
    const rfc3986 = (s: string) =>
      encodeURIComponent(s).replace(/[!'()*]/g, (c) => `%${c.charCodeAt(0).toString(16).toUpperCase()}`);
    const refHmac = (key: string | Buffer, data: string) =>
      createHmac('sha256', key).update(data, 'utf8').digest();

    const cases = [
      {
        name: 'direct R2 single PUT',
        method: 'PUT' as const,
        endpoint: 'https://acc123.r2.cloudflarestorage.com',
        signingHost: '',
        expectedUrlHost: 'acc123.r2.cloudflarestorage.com',
        expectedSignHost: 'acc123.r2.cloudflarestorage.com',
        subResource: undefined,
      },
      {
        name: 'ESA proxy InitiateMultipartUpload',
        method: 'POST' as const,
        endpoint: 'https://upload.raynnj.top',
        signingHost: 'acc123.r2.cloudflarestorage.com',
        expectedUrlHost: 'upload.raynnj.top',
        expectedSignHost: 'acc123.r2.cloudflarestorage.com',
        subResource: 'uploads',
      },
      {
        name: 'ESA proxy UploadPart with special chars in uploadId',
        method: 'PUT' as const,
        endpoint: 'https://upload.raynnj.top',
        signingHost: 'acc123.r2.cloudflarestorage.com',
        expectedUrlHost: 'upload.raynnj.top',
        expectedSignHost: 'acc123.r2.cloudflarestorage.com',
        subResource: 'partNumber=2&uploadId=UID/999+==',
      },
      {
        name: 'ESA proxy CompleteMultipartUpload',
        method: 'POST' as const,
        endpoint: 'https://upload.raynnj.top',
        signingHost: 'acc123.r2.cloudflarestorage.com',
        expectedUrlHost: 'upload.raynnj.top',
        expectedSignHost: 'acc123.r2.cloudflarestorage.com',
        subResource: 'uploadId=UID/999+==',
      },
      {
        name: 'ESA proxy AbortMultipartUpload',
        method: 'DELETE' as const,
        endpoint: 'https://upload.raynnj.top',
        signingHost: 'acc123.r2.cloudflarestorage.com',
        expectedUrlHost: 'upload.raynnj.top',
        expectedSignHost: 'acc123.r2.cloudflarestorage.com',
        subResource: 'uploadId=UID/999+==',
      },
    ];

    for (const c of cases) {
      const { signedUrl, plainUrl } = await buildS3SigV4PresignedUrl({
        method: c.method,
        endpoint: c.endpoint,
        bucket: 'gua-media',
        objectKey: 'gua/20261217/abc123.mp4',
        accessKeyId: 'R2_AK_TEST',
        accessKeySecret: 'R2_SK_SECRET_456',
        region: 'auto',
        signingHost: c.signingHost,
        subResource: c.subResource,
        expiresInSec: 3600,
        now: fixedNow,
      });

      const parsed = new URL(signedUrl);
      expect(parsed.host, c.name).toBe(c.expectedUrlHost);
      expect(parsed.pathname, c.name).toBe('/gua-media/gua/20261217/abc123.mp4');
      expect(plainUrl, c.name).toBe(`https://${c.expectedUrlHost}/gua-media/gua/20261217/abc123.mp4`);

      // Independent reference SigV4 calculation
      const scope = '20261217/auto/s3/aws4_request';
      const pairs: Array<[string, string]> = [
        ['X-Amz-Algorithm', 'AWS4-HMAC-SHA256'],
        ['X-Amz-Credential', `R2_AK_TEST/${scope}`],
        ['X-Amz-Date', '20261217T030000Z'],
        ['X-Amz-Expires', '3600'],
        ['X-Amz-SignedHeaders', 'host'],
      ];
      if (c.subResource) {
        for (const p of c.subResource.split('&')) {
          const idx = p.indexOf('=');
          pairs.push(idx === -1 ? [p, ''] : [p.slice(0, idx), p.slice(idx + 1)]);
        }
      }
      const canonicalQuery = pairs
        .map(([k, v]) => [rfc3986(k), rfc3986(v)] as const)
        .sort((a, b) => (a[0] === b[0] ? (a[1] < b[1] ? -1 : 1) : a[0] < b[0] ? -1 : 1))
        .map(([k, v]) => `${k}=${v}`)
        .join('&');
      const canonicalRequest = [
        c.method,
        '/gua-media/gua/20261217/abc123.mp4',
        canonicalQuery,
        `host:${c.expectedSignHost}\n`,
        'host',
        'UNSIGNED-PAYLOAD',
      ].join('\n');
      const stringToSign = [
        'AWS4-HMAC-SHA256',
        '20261217T030000Z',
        scope,
        createHash('sha256').update(canonicalRequest, 'utf8').digest('hex'),
      ].join('\n');
      const kDate = refHmac('AWS4R2_SK_SECRET_456', '20261217');
      const kRegion = refHmac(kDate, 'auto');
      const kService = refHmac(kRegion, 's3');
      const kSigning = refHmac(kService, 'aws4_request');
      const expectedSig = refHmac(kSigning, stringToSign).toString('hex');

      expect(parsed.searchParams.get('X-Amz-Signature'), c.name).toBe(expectedSig);
      expect(parsed.searchParams.get('X-Amz-SignedHeaders'), c.name).toBe('host');
      if (c.name === 'ESA proxy UploadPart with special chars in uploadId') {
        expect(expectedSig).toBe('382d8c9d145432c3e6f8323943afefff2493b9f9db553f44a0570f7d14e6120a');
      }
    }
  });
});
