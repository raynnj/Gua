import { CloudConfig, isOssConfigured } from '../../config/cloudConfig';
import { FileBody, FileKind, FileKinds } from '../protocol/protocolModels';

export const MULTIPART_THRESHOLD_BYTES = 10 * 1024 * 1024; // 10 MB 以上自动启用分片上传与断点续传
export const DEFAULT_CHUNK_SIZE_BYTES = 5 * 1024 * 1024; // 5 MB / 片（最多 10,000 片 = 50 GB，单包兼容 ESA 透传）
const MAX_OSS_PARTS = 10_000;
const UPLOAD_CONCURRENCY = 3;
const PART_MAX_RETRIES = 3;
const CHECKPOINT_TTL_MS = 24 * 60 * 60 * 1000;
const CHECKPOINT_STORAGE_KEY = 'gua_oss_upload_checkpoints_v1';

export interface UploadProgress {
  fileName: string;
  uploadedBytes: number;
  totalBytes: number;
  percent: number;
  resumed: boolean;
}

export interface UploadCheckpoint {
  objectKey: string;
  uploadId: string;
  chunkSize: number;
  completedParts: Record<number, string>; // partNumber -> ETag
  updatedAt: number;
}

export function resolveFileKind(mime: string, fileName: string): FileKind {
  const lowerMime = mime.toLowerCase();
  const ext = fileName.includes('.') ? fileName.split('.').pop()!.toLowerCase() : '';
  if (lowerMime === 'image/gif' || ext === 'gif') return FileKinds.GIF;
  if (lowerMime.startsWith('image/')) return FileKinds.IMAGE;
  if (lowerMime.startsWith('video/')) return FileKinds.VIDEO;
  return FileKinds.FILE;
}

export function computeChunkSize(totalBytes: number): number {
  if (totalBytes <= DEFAULT_CHUNK_SIZE_BYTES * MAX_OSS_PARTS) {
    return DEFAULT_CHUNK_SIZE_BYTES;
  }
  const minRequired = Math.ceil(totalBytes / MAX_OSS_PARTS);
  const mb = 1024 * 1024;
  return Math.ceil(minRequired / mb) * mb;
}

export function buildCompleteMultipartXml(parts: Array<{ partNumber: number; etag: string }>): string {
  const sorted = [...parts].sort((a, b) => a.partNumber - b.partNumber);
  const items = sorted
    .map((p) => {
      const normalizedEtag = p.etag.startsWith('"') ? p.etag : `"${p.etag}"`;
      return `<Part><PartNumber>${p.partNumber}</PartNumber><ETag>${normalizedEtag}</ETag></Part>`;
    })
    .join('');
  return `<CompleteMultipartUpload>${items}</CompleteMultipartUpload>`;
}

export function extractUploadIdFromXml(xml: string): string | null {
  const match = xml.match(/<UploadId>([^<]+)<\/UploadId>/);
  return match ? match[1].trim() : null;
}

function toHex(bytes: Uint8Array): string {
  return Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
}

async function sha256Hex(message: string): Promise<string> {
  const digest = await globalThis.crypto.subtle.digest('SHA-256', new TextEncoder().encode(message));
  return toHex(new Uint8Array(digest));
}

async function hmacSha256Raw(keyBytes: Uint8Array, message: string): Promise<Uint8Array> {
  const rawKey = new Uint8Array(keyBytes.byteLength);
  rawKey.set(keyBytes);
  const key = await globalThis.crypto.subtle.importKey(
    'raw',
    rawKey,
    { name: 'HMAC', hash: 'SHA-256' },
    false,
    ['sign'],
  );
  const sig = await globalThis.crypto.subtle.sign('HMAC', key, new TextEncoder().encode(message));
  return new Uint8Array(sig);
}

async function hmacSha1Base64(secret: string, message: string): Promise<string> {
  const enc = new TextEncoder();
  const key = await globalThis.crypto.subtle.importKey(
    'raw',
    enc.encode(secret),
    { name: 'HMAC', hash: 'SHA-1' },
    false,
    ['sign'],
  );
  const sig = await globalThis.crypto.subtle.sign('HMAC', key, enc.encode(message));
  const bytes = new Uint8Array(sig);
  let binary = '';
  for (let i = 0; i < bytes.length; i++) {
    binary += String.fromCharCode(bytes[i]);
  }
  return btoa(binary);
}

function encodeRfc3986(value: string): string {
  return encodeURIComponent(value).replace(
    /[!'()*]/g,
    (ch) => `%${ch.charCodeAt(0).toString(16).toUpperCase()}`,
  );
}

function encodeS3Path(path: string): string {
  return path
    .split('/')
    .map((seg) => encodeRfc3986(seg))
    .join('/');
}

function formatAmzDate(date: Date): { amzDate: string; dateStamp: string } {
  const y = date.getUTCFullYear();
  const mo = String(date.getUTCMonth() + 1).padStart(2, '0');
  const d = String(date.getUTCDate()).padStart(2, '0');
  const h = String(date.getUTCHours()).padStart(2, '0');
  const mi = String(date.getUTCMinutes()).padStart(2, '0');
  const s = String(date.getUTCSeconds()).padStart(2, '0');
  const dateStamp = `${y}${mo}${d}`;
  return { amzDate: `${dateStamp}T${h}${mi}${s}Z`, dateStamp };
}

function stripHost(endpoint: string): string {
  return endpoint.replace(/^https?:\/\//, '').replace(/\/+$/, '');
}

/**
 * 阿里云 OSS V1 预签名请求地址（HMAC-SHA1，支持直接上传或 ESA 透传）
 */
export async function buildOssPresignedUrl(params: {
  method: 'PUT' | 'POST' | 'DELETE';
  endpoint: string;
  bucket: string;
  objectKey: string;
  contentType: string;
  accessKeyId: string;
  accessKeySecret: string;
  subResource?: string;
  signingHost?: string;
  expiresSec?: number;
}): Promise<{ signedUrl: string; plainUrl: string }> {
  const expires = params.expiresSec ?? Math.floor(Date.now() / 1000) + 3600;
  const endpointHost = stripHost(params.endpoint);
  const sub = params.subResource ? `?${params.subResource}` : '';
  const canonicalResource = `/${params.bucket}/${params.objectKey}${sub}`;
  const stringToSign = `${params.method}\n\n${params.contentType}\n${expires}\n${canonicalResource}`;
  const signature = await hmacSha1Base64(params.accessKeySecret, stringToSign);

  // 若配置了 ESA 自定义加速域名（signingHost 非空时说明 endpoint 本身已是回源该 Bucket 的透传域名），直接走 endpointHost
  const requestBaseHost = params.signingHost?.trim()
    ? endpointHost
    : `${params.bucket}.${endpointHost}`;
  const plainUrl = `https://${requestBaseHost}/${params.objectKey}`;
  const querySep = params.subResource ? '&' : '?';
  const signedUrl =
    `${plainUrl}${sub}${querySep}OSSAccessKeyId=${encodeURIComponent(params.accessKeyId)}` +
    `&Expires=${expires}&Signature=${encodeURIComponent(signature)}`;

  return { signedUrl, plainUrl };
}

/**
 * 标准 AWS S3 / Cloudflare R2 SigV4 预签名请求地址（AWS4-HMAC-SHA256 + UNSIGNED-PAYLOAD）：
 * - 支持直接请求 R2（endpoint = <account_id>.r2.cloudflarestorage.com）
 * - 支持阿里云 ESA 透传 R2：endpoint 填 ESA 域名（如 upload.raynnj.top），
 *   signingHost 填 R2 源站域名（<account_id>.r2.cloudflarestorage.com），
 *   ESA 回源时改写 Host 为 R2 源站域名即可 100% 验签通过。
 */
export async function buildS3SigV4PresignedUrl(params: {
  method: 'PUT' | 'POST' | 'DELETE';
  endpoint: string;
  bucket: string;
  objectKey: string;
  accessKeyId: string;
  accessKeySecret: string;
  region?: string;
  signingHost?: string;
  subResource?: string;
  expiresInSec?: number;
  now?: Date;
}): Promise<{ signedUrl: string; plainUrl: string }> {
  const requestHost = stripHost(params.endpoint);
  const signHost = stripHost(params.signingHost?.trim() || requestHost).toLowerCase();
  const region = (params.region ?? 'auto').trim() || 'auto';
  const expiresIn = params.expiresInSec ?? 3600;
  const { amzDate, dateStamp } = formatAmzDate(params.now ?? new Date());
  const credentialScope = `${dateStamp}/${region}/s3/aws4_request`;

  const canonicalUri = `/${encodeS3Path(params.bucket)}/${encodeS3Path(params.objectKey)}`;

  const queryPairs: Array<[string, string]> = [
    ['X-Amz-Algorithm', 'AWS4-HMAC-SHA256'],
    ['X-Amz-Credential', `${params.accessKeyId}/${credentialScope}`],
    ['X-Amz-Date', amzDate],
    ['X-Amz-Expires', String(expiresIn)],
    ['X-Amz-SignedHeaders', 'host'],
  ];

  if (params.subResource) {
    for (const part of params.subResource.split('&')) {
      if (!part) continue;
      const eqIdx = part.indexOf('=');
      if (eqIdx === -1) {
        queryPairs.push([part, '']);
      } else {
        queryPairs.push([part.slice(0, eqIdx), part.slice(eqIdx + 1)]);
      }
    }
  }

  const encodedSortedQuery = queryPairs
    .map(([k, v]) => [encodeRfc3986(k), encodeRfc3986(v)] as const)
    .sort((a, b) => (a[0] === b[0] ? (a[1] < b[1] ? -1 : a[1] > b[1] ? 1 : 0) : a[0] < b[0] ? -1 : 1))
    .map(([k, v]) => `${k}=${v}`)
    .join('&');

  const canonicalHeaders = `host:${signHost}\n`;
  const canonicalRequest = [
    params.method,
    canonicalUri,
    encodedSortedQuery,
    canonicalHeaders,
    'host',
    'UNSIGNED-PAYLOAD',
  ].join('\n');

  const hashedCanonicalRequest = await sha256Hex(canonicalRequest);
  const stringToSign = [
    'AWS4-HMAC-SHA256',
    amzDate,
    credentialScope,
    hashedCanonicalRequest,
  ].join('\n');

  const enc = new TextEncoder();
  const kDate = await hmacSha256Raw(enc.encode(`AWS4${params.accessKeySecret}`), dateStamp);
  const kRegion = await hmacSha256Raw(kDate, region);
  const kService = await hmacSha256Raw(kRegion, 's3');
  const kSigning = await hmacSha256Raw(kService, 'aws4_request');
  const signature = toHex(await hmacSha256Raw(kSigning, stringToSign));

  const plainUrl = `https://${requestHost}${canonicalUri}`;
  const signedUrl = `${plainUrl}?${encodedSortedQuery}&X-Amz-Signature=${signature}`;
  return { signedUrl, plainUrl };
}

async function buildSignedStorageUrl(
  config: CloudConfig,
  method: 'PUT' | 'POST' | 'DELETE',
  objectKey: string,
  contentType: string,
  subResource?: string,
): Promise<{ signedUrl: string; plainUrl: string }> {
  if (config.ossProvider === 'r2' || config.ossProvider === 's3') {
    return buildS3SigV4PresignedUrl({
      method,
      endpoint: config.ossEndpoint,
      bucket: config.ossBucket,
      objectKey,
      accessKeyId: config.ossAccessKeyId,
      accessKeySecret: config.ossAccessKeySecret,
      region: config.ossRegion,
      signingHost: config.ossSigningHost,
      subResource,
    });
  }
  return buildOssPresignedUrl({
    method,
    endpoint: config.ossEndpoint,
    bucket: config.ossBucket,
    objectKey,
    contentType,
    accessKeyId: config.ossAccessKeyId,
    accessKeySecret: config.ossAccessKeySecret,
    signingHost: config.ossSigningHost,
    subResource,
  });
}

export async function buildOssPresignedPutUrl(params: {
  endpoint: string;
  bucket: string;
  objectKey: string;
  contentType: string;
  accessKeyId: string;
  accessKeySecret: string;
  expiresSec?: number;
}): Promise<{ putUrl: string; plainUrl: string }> {
  const { signedUrl, plainUrl } = await buildOssPresignedUrl({
    ...params,
    method: 'PUT',
  });
  return { putUrl: signedUrl, plainUrl };
}

function loadAllCheckpoints(): Record<string, UploadCheckpoint> {
  try {
    const raw = globalThis.localStorage?.getItem(CHECKPOINT_STORAGE_KEY);
    if (!raw) return {};
    const parsed = JSON.parse(raw) as Record<string, UploadCheckpoint>;
    const now = Date.now();
    const fresh: Record<string, UploadCheckpoint> = {};
    for (const [k, v] of Object.entries(parsed)) {
      if (v && now - v.updatedAt <= CHECKPOINT_TTL_MS) {
        fresh[k] = v;
      }
    }
    return fresh;
  } catch {
    return {};
  }
}

function saveCheckpoint(fingerprint: string, checkpoint: UploadCheckpoint): void {
  try {
    const all = loadAllCheckpoints();
    all[fingerprint] = { ...checkpoint, updatedAt: Date.now() };
    globalThis.localStorage?.setItem(CHECKPOINT_STORAGE_KEY, JSON.stringify(all));
  } catch {
    // ignore storage errors
  }
}

function removeCheckpoint(fingerprint: string): void {
  try {
    const all = loadAllCheckpoints();
    delete all[fingerprint];
    globalThis.localStorage?.setItem(CHECKPOINT_STORAGE_KEY, JSON.stringify(all));
  } catch {
    // ignore storage errors
  }
}

function getFileFingerprint(config: CloudConfig, file: File): string {
  return `${config.ossProvider}|${config.ossBucket}|${file.name}|${file.size}|${file.lastModified}`;
}

function readImageDimensions(file: File): Promise<{ w: number; h: number } | null> {
  return new Promise((resolve) => {
    if (typeof Image === 'undefined' || typeof URL === 'undefined') {
      resolve(null);
      return;
    }
    const url = URL.createObjectURL(file);
    const img = new Image();
    img.onload = () => {
      URL.revokeObjectURL(url);
      resolve({ w: img.naturalWidth, h: img.naturalHeight });
    };
    img.onerror = () => {
      URL.revokeObjectURL(url);
      resolve(null);
    };
    img.src = url;
  });
}

function readVideoMeta(file: File): Promise<{ w: number; h: number; dur: number } | null> {
  return new Promise((resolve) => {
    if (typeof document === 'undefined' || typeof URL === 'undefined') {
      resolve(null);
      return;
    }
    const url = URL.createObjectURL(file);
    const video = document.createElement('video');
    video.preload = 'metadata';
    video.onloadedmetadata = () => {
      URL.revokeObjectURL(url);
      resolve({
        w: video.videoWidth || 0,
        h: video.videoHeight || 0,
        dur: Number.isFinite(video.duration) ? Math.round(video.duration * 1000) : 0,
      });
    };
    video.onerror = () => {
      URL.revokeObjectURL(url);
      resolve(null);
    };
    video.src = url;
  });
}

function formatUtcDay(date: Date): string {
  const y = date.getUTCFullYear();
  const m = String(date.getUTCMonth() + 1).padStart(2, '0');
  const d = String(date.getUTCDate()).padStart(2, '0');
  return `${y}${m}${d}`;
}

function randomHex12(): string {
  const bytes = new Uint8Array(6);
  globalThis.crypto.getRandomValues(bytes);
  return Array.from(bytes, (b) => b.toString(16).padStart(2, '0')).join('');
}

function sleep(ms: number, signal?: AbortSignal): Promise<void> {
  return new Promise((resolve, reject) => {
    if (signal?.aborted) {
      reject(new DOMException('上传已取消', 'AbortError'));
      return;
    }
    const timer = setTimeout(() => {
      signal?.removeEventListener('abort', onAbort);
      resolve();
    }, ms);
    const onAbort = () => {
      clearTimeout(timer);
      reject(new DOMException('上传已取消', 'AbortError'));
    };
    signal?.addEventListener('abort', onAbort, { once: true });
  });
}

interface XhrUploadResult {
  status: number;
  etag: string | null;
  responseText: string;
}

function xhrPutBlob(params: {
  url: string;
  body: Blob;
  contentType: string;
  signal?: AbortSignal;
  onProgress?: (loaded: number) => void;
}): Promise<XhrUploadResult> {
  return new Promise((resolve, reject) => {
    if (params.signal?.aborted) {
      reject(new DOMException('上传已取消', 'AbortError'));
      return;
    }

    const xhr = new XMLHttpRequest();
    xhr.open('PUT', params.url, true);
    xhr.setRequestHeader('Content-Type', params.contentType);

    const onAbort = () => {
      xhr.abort();
      reject(new DOMException('上传已取消', 'AbortError'));
    };
    params.signal?.addEventListener('abort', onAbort, { once: true });

    xhr.upload.onprogress = (ev) => {
      if (ev.lengthComputable) {
        params.onProgress?.(ev.loaded);
      }
    };

    xhr.onload = () => {
      params.signal?.removeEventListener('abort', onAbort);
      resolve({
        status: xhr.status,
        etag: xhr.getResponseHeader('ETag') || xhr.getResponseHeader('etag'),
        responseText: xhr.responseText ?? '',
      });
    };

    xhr.onerror = () => {
      params.signal?.removeEventListener('abort', onAbort);
      reject(new Error('网络连接中断，可重新选择同一文件断点续传'));
    };

    xhr.onabort = () => {
      params.signal?.removeEventListener('abort', onAbort);
      reject(new DOMException('上传已取消', 'AbortError'));
    };

    xhr.send(params.body);
  });
}

async function abortRemoteMultipart(
  config: CloudConfig,
  objectKey: string,
  uploadId: string,
): Promise<void> {
  try {
    const { signedUrl } = await buildSignedStorageUrl(
      config,
      'DELETE',
      objectKey,
      '',
      `uploadId=${uploadId}`,
    );
    await fetch(signedUrl, { method: 'DELETE' });
  } catch {
    // ignore cleanup errors
  }
}

async function initiateMultipart(
  config: CloudConfig,
  objectKey: string,
  mime: string,
  signal?: AbortSignal,
): Promise<string> {
  const { signedUrl } = await buildSignedStorageUrl(config, 'POST', objectKey, mime, 'uploads');

  const resp = await fetch(signedUrl, {
    method: 'POST',
    headers: { 'Content-Type': mime },
    signal,
  });
  if (!resp.ok) {
    throw new Error(`初始化上传失败 (${resp.status})`);
  }
  const xml = await resp.text();
  const uploadId = extractUploadIdFromXml(xml);
  if (!uploadId) {
    throw new Error('初始化分片上传失败');
  }
  return uploadId;
}

async function completeMultipart(
  config: CloudConfig,
  objectKey: string,
  uploadId: string,
  completedParts: Record<number, string>,
  signal?: AbortSignal,
): Promise<void> {
  const xmlBody = buildCompleteMultipartXml(
    Object.entries(completedParts).map(([num, etag]) => ({
      partNumber: Number(num),
      etag,
    })),
  );
  const { signedUrl } = await buildSignedStorageUrl(
    config,
    'POST',
    objectKey,
    'application/xml',
    `uploadId=${uploadId}`,
  );

  const resp = await fetch(signedUrl, {
    method: 'POST',
    headers: { 'Content-Type': 'application/xml' },
    body: xmlBody,
    signal,
  });
  if (!resp.ok) {
    throw new Error(`合并分片失败 (${resp.status})`);
  }
}

export interface UploadFileOptions {
  signal?: AbortSignal;
  onProgress?: (progress: UploadProgress) => void;
}

/**
 * 浏览器 / Electron 通用对象存储直传（同时支持阿里云 OSS 与 Cloudflare R2 / S3，兼容 ESA 透传）：
 * - < 10 MB：单次流式 PUT（带实时字节进度与取消）
 * - >= 10 MB：自动切换分片并发上传（5 MB 切片、3 并发、单片重试、24h 断点续传）
 */
export async function uploadFileToOss(
  config: CloudConfig,
  file: File,
  options: UploadFileOptions = {},
): Promise<FileBody> {
  if (!isOssConfigured(config)) {
    throw new Error('暂未启用文件上传功能');
  }

  const { signal, onProgress } = options;
  const mime = file.type || 'application/octet-stream';
  const kind = resolveFileKind(mime, file.name);
  const ext = file.name.includes('.') ? file.name.split('.').pop()!.toLowerCase() : '';
  const suffix = ext && ext.length <= 8 ? `.${ext}` : '';

  let w: number | null = null;
  let h: number | null = null;
  let dur: number | null = null;

  if (kind === FileKinds.IMAGE || kind === FileKinds.GIF) {
    const dim = await readImageDimensions(file);
    if (dim) {
      w = dim.w;
      h = dim.h;
    }
  } else if (kind === FileKinds.VIDEO) {
    const meta = await readVideoMeta(file);
    if (meta) {
      w = meta.w;
      h = meta.h;
      dur = meta.dur;
    }
  }

  const makePublicUrl = (key: string, fallbackPlainUrl: string) =>
    config.ossPublicBaseUrl
      ? `${config.ossPublicBaseUrl.replace(/\/+$/, '')}/${key}`
      : fallbackPlainUrl;

  // 1) 小文件（< 10 MB）：单次直传 PUT
  if (file.size < MULTIPART_THRESHOLD_BYTES) {
    const objectKey = `gua/${formatUtcDay(new Date())}/${randomHex12()}${suffix}`;
    const { signedUrl, plainUrl } = await buildSignedStorageUrl(config, 'PUT', objectKey, mime);

    onProgress?.({
      fileName: file.name,
      uploadedBytes: 0,
      totalBytes: file.size,
      percent: 0,
      resumed: false,
    });

    const res = await xhrPutBlob({
      url: signedUrl,
      body: file,
      contentType: mime,
      signal,
      onProgress: (loaded) => {
        onProgress?.({
          fileName: file.name,
          uploadedBytes: loaded,
          totalBytes: file.size,
          percent: file.size > 0 ? Math.min(99, Math.floor((loaded / file.size) * 100)) : 100,
          resumed: false,
        });
      },
    });

    if (res.status < 200 || res.status >= 300) {
      throw new Error(`上传失败 (${res.status})`);
    }

    onProgress?.({
      fileName: file.name,
      uploadedBytes: file.size,
      totalBytes: file.size,
      percent: 100,
      resumed: false,
    });

    return {
      kind,
      url: makePublicUrl(objectKey, plainUrl),
      fileName: file.name,
      mime,
      size: file.size,
      w,
      h,
      dur,
    };
  }

  // 2) 超大文件（>= 10 MB）：分片并发上传 + 断点续传
  const fingerprint = getFileFingerprint(config, file);
  const existing = loadAllCheckpoints()[fingerprint];
  let resumed = false;
  let checkpoint: UploadCheckpoint;

  if (existing && existing.uploadId && existing.objectKey && existing.chunkSize > 0) {
    checkpoint = existing;
    resumed = Object.keys(existing.completedParts).length > 0;
  } else {
    const objectKey = `gua/${formatUtcDay(new Date())}/${randomHex12()}${suffix}`;
    const chunkSize = computeChunkSize(file.size);
    const uploadId = await initiateMultipart(config, objectKey, mime, signal);
    checkpoint = {
      objectKey,
      uploadId,
      chunkSize,
      completedParts: {},
      updatedAt: Date.now(),
    };
    saveCheckpoint(fingerprint, checkpoint);
  }

  const runMultipart = async (cp: UploadCheckpoint, isResumed: boolean): Promise<string> => {
    const totalParts = Math.ceil(file.size / cp.chunkSize);
    const inFlightBytes = new Map<number, number>();

    const partSizeOf = (partNumber: number) => {
      const start = (partNumber - 1) * cp.chunkSize;
      return Math.min(cp.chunkSize, file.size - start);
    };

    const emitProgress = () => {
      let uploaded = 0;
      for (const partNumStr of Object.keys(cp.completedParts)) {
        uploaded += partSizeOf(Number(partNumStr));
      }
      for (const loaded of inFlightBytes.values()) {
        uploaded += loaded;
      }
      const clamped = Math.min(file.size, uploaded);
      onProgress?.({
        fileName: file.name,
        uploadedBytes: clamped,
        totalBytes: file.size,
        percent: file.size > 0 ? Math.min(99, Math.floor((clamped / file.size) * 100)) : 100,
        resumed: isResumed,
      });
    };

    emitProgress();

    const pendingParts: number[] = [];
    for (let partNumber = 1; partNumber <= totalParts; partNumber++) {
      if (!cp.completedParts[partNumber]) {
        pendingParts.push(partNumber);
      }
    }

    let cursor = 0;
    let uploadExpired = false;

    const worker = async () => {
      while (cursor < pendingParts.length) {
        if (signal?.aborted) {
          throw new DOMException('上传已取消', 'AbortError');
        }
        const partNumber = pendingParts[cursor++];
        const start = (partNumber - 1) * cp.chunkSize;
        const end = Math.min(file.size, start + cp.chunkSize);
        const blob = file.slice(start, end);

        let lastErr: Error | null = null;
        for (let attempt = 1; attempt <= PART_MAX_RETRIES; attempt++) {
          try {
            const { signedUrl } = await buildSignedStorageUrl(
              config,
              'PUT',
              cp.objectKey,
              'application/octet-stream',
              `partNumber=${partNumber}&uploadId=${cp.uploadId}`,
            );

            const res = await xhrPutBlob({
              url: signedUrl,
              body: blob,
              contentType: 'application/octet-stream',
              signal,
              onProgress: (loaded) => {
                inFlightBytes.set(partNumber, loaded);
                emitProgress();
              },
            });

            inFlightBytes.delete(partNumber);

            if (res.status === 404 && res.responseText.includes('NoSuchUpload')) {
              uploadExpired = true;
              throw new Error('NO_SUCH_UPLOAD');
            }
            if (res.status < 200 || res.status >= 300) {
              throw new Error(`分片 #${partNumber} 上传失败 (${res.status})`);
            }
            if (!res.etag) {
              throw new Error('未能读取分片校验信息，请检查跨域 ExposeHeaders 是否包含 ETag');
            }

            cp.completedParts[partNumber] = res.etag;
            saveCheckpoint(fingerprint, cp);
            emitProgress();
            lastErr = null;
            break;
          } catch (err) {
            inFlightBytes.delete(partNumber);
            if (err instanceof DOMException && err.name === 'AbortError') {
              throw err;
            }
            if (uploadExpired) {
              throw err;
            }
            lastErr = err instanceof Error ? err : new Error('分片上传出错');
            if (attempt < PART_MAX_RETRIES) {
              await sleep(attempt * 1000, signal);
            }
          }
        }
        if (lastErr) {
          throw lastErr;
        }
      }
    };

    try {
      const workers = Array.from(
        { length: Math.min(UPLOAD_CONCURRENCY, Math.max(1, pendingParts.length)) },
        () => worker(),
      );
      await Promise.all(workers);
      await completeMultipart(config, cp.objectKey, cp.uploadId, cp.completedParts, signal);
      removeCheckpoint(fingerprint);
      onProgress?.({
        fileName: file.name,
        uploadedBytes: file.size,
        totalBytes: file.size,
        percent: 100,
        resumed: isResumed,
      });
      return cp.objectKey;
    } catch (err) {
      if (err instanceof DOMException && err.name === 'AbortError') {
        removeCheckpoint(fingerprint);
        void abortRemoteMultipart(config, cp.objectKey, cp.uploadId);
      }
      throw err;
    }
  };

  let finalObjectKey: string;
  try {
    finalObjectKey = await runMultipart(checkpoint, resumed);
  } catch (err) {
    if (err instanceof Error && err.message === 'NO_SUCH_UPLOAD') {
      removeCheckpoint(fingerprint);
      const freshKey = `gua/${formatUtcDay(new Date())}/${randomHex12()}${suffix}`;
      const chunkSize = computeChunkSize(file.size);
      const uploadId = await initiateMultipart(config, freshKey, mime, signal);
      const freshCp: UploadCheckpoint = {
        objectKey: freshKey,
        uploadId,
        chunkSize,
        completedParts: {},
        updatedAt: Date.now(),
      };
      saveCheckpoint(fingerprint, freshCp);
      finalObjectKey = await runMultipart(freshCp, false);
    } else {
      throw err;
    }
  }

  const { plainUrl } = await buildSignedStorageUrl(config, 'PUT', finalObjectKey, mime);
  return {
    kind,
    url: makePublicUrl(finalObjectKey, plainUrl),
    fileName: file.name,
    mime,
    size: file.size,
    w,
    h,
    dur,
  };
}
