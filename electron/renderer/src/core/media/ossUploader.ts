import { CloudConfig, isOssConfigured } from '../../config/cloudConfig';
import { FileBody, FileKind, FileKinds } from '../protocol/protocolModels';

export const MULTIPART_THRESHOLD_BYTES = 10 * 1024 * 1024; // 10 MB 以上自动启用分片上传与断点续传
export const DEFAULT_CHUNK_SIZE_BYTES = 5 * 1024 * 1024; // 5 MB / 片（最多 10,000 片 = 50 GB）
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

const IMAGE_EXTENSION_MIME_MAP: Record<string, string> = {
  gif: 'image/gif',
  jpg: 'image/jpeg',
  jpeg: 'image/jpeg',
  png: 'image/png',
  webp: 'image/webp',
  bmp: 'image/bmp',
  avif: 'image/avif',
  heic: 'image/heic',
  heif: 'image/heif',
};

const VIDEO_EXTENSION_MIME_MAP: Record<string, string> = {
  mp4: 'video/mp4',
  m4v: 'video/x-m4v',
  webm: 'video/webm',
  mov: 'video/quicktime',
  mkv: 'video/x-matroska',
  ogv: 'video/ogg',
  '3gp': 'video/3gpp',
  avi: 'video/x-msvideo',
  flv: 'video/x-flv',
  mpeg: 'video/mpeg',
  mpg: 'video/mpeg',
};

export function inferMimeType(rawMime: string | null | undefined, fileName: string): string {
  const trimmed = (rawMime ?? '').trim();
  if (trimmed && trimmed.toLowerCase() !== 'application/octet-stream') {
    return trimmed;
  }
  const ext = sanitizeFileExtension(fileName);
  if (ext) {
    return IMAGE_EXTENSION_MIME_MAP[ext] ?? VIDEO_EXTENSION_MIME_MAP[ext] ?? 'application/octet-stream';
  }
  return 'application/octet-stream';
}

export function resolveFileKind(mime: string, fileName: string): FileKind {
  const lowerMime = mime.trim().toLowerCase();
  const ext = sanitizeFileExtension(fileName);
  if (lowerMime === 'image/gif' || ext === 'gif') return FileKinds.GIF;
  if (lowerMime.startsWith('image/') || ext in IMAGE_EXTENSION_MIME_MAP) return FileKinds.IMAGE;
  if (lowerMime.startsWith('video/') || ext in VIDEO_EXTENSION_MIME_MAP) return FileKinds.VIDEO;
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

export function sanitizeFileExtension(fileName: string): string {
  if (!fileName.includes('.')) return '';
  const raw = fileName.split('.').pop()!.toLowerCase();
  return /^[a-z0-9]{1,8}$/.test(raw) ? raw : '';
}

function escapeXml(value: string): string {
  return value
    .replace(/&/g, '&amp;')
    .replace(/</g, '&lt;')
    .replace(/>/g, '&gt;');
}

export function buildCompleteMultipartXml(parts: Array<{ partNumber: number; etag: string }>): string {
  const sorted = [...parts].sort((a, b) => a.partNumber - b.partNumber);
  const items = sorted
    .map((p) => {
      const normalizedEtag = p.etag.startsWith('"') ? p.etag : `"${p.etag}"`;
      return `<Part><PartNumber>${p.partNumber}</PartNumber><ETag>${escapeXml(normalizedEtag)}</ETag></Part>`;
    })
    .join('');
  return `<CompleteMultipartUpload>${items}</CompleteMultipartUpload>`;
}

export function extractUploadIdFromXml(xml: string): string | null {
  const match = xml.match(/<UploadId>([^<]+)<\/UploadId>/);
  return match ? match[1].trim() : null;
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

/**
 * 生成标准阿里云 OSS V1 预签名请求地址（兼容浏览器、Electron 与原生端，避免 Forbidden Date Header）
 * 注意：subResource 若含多个参数必须按字典序排列（如 partNumber=1&uploadId=xxx）
 */
export async function buildOssPresignedUrl(params: {
  method: 'GET' | 'PUT' | 'POST' | 'DELETE';
  endpoint: string;
  bucket: string;
  objectKey: string;
  contentType: string;
  accessKeyId: string;
  accessKeySecret: string;
  subResource?: string;
  expiresSec?: number;
  baseUrlOverride?: string;
}): Promise<{ signedUrl: string; plainUrl: string }> {
  const expires = params.expiresSec ?? Math.floor(Date.now() / 1000) + 3600;
  const endpointHost = params.endpoint.replace(/^https?:\/\//, '').replace(/\/+$/, '');
  const sub = params.subResource ? `?${params.subResource}` : '';
  const canonicalResource = `/${params.bucket}/${params.objectKey}${sub}`;
  const stringToSign = `${params.method}\n\n${params.contentType}\n${expires}\n${canonicalResource}`;
  const signature = await hmacSha1Base64(params.accessKeySecret, stringToSign);

  const base = params.baseUrlOverride
    ? params.baseUrlOverride.replace(/\/+$/, '')
    : `https://${params.bucket}.${endpointHost}`;
  const plainUrl = `${base}/${params.objectKey}`;
  const querySep = params.subResource ? `&` : `?`;
  const signedUrl =
    `${plainUrl}${sub}${querySep}OSSAccessKeyId=${encodeURIComponent(params.accessKeyId)}` +
    `&Expires=${expires}&Signature=${encodeURIComponent(signature)}`;

  return { signedUrl, plainUrl };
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

const SIGNED_GET_WINDOW_SEC = 1800; // 30 分钟对齐窗口，确保同一窗口内 URL 稳定以命中浏览器缓存
const signedGetCache = new Map<string, string>();

export function extractOssObjectTarget(
  config: CloudConfig,
  rawUrl: string,
): { objectKey: string; baseUrl: string } | null {
  if (!rawUrl || !isOssConfigured(config)) return null;
  if (rawUrl.includes('Signature=')) return null;

  const trimmedPublic = config.ossPublicBaseUrl.replace(/\/+$/, '');
  if (trimmedPublic && rawUrl.startsWith(`${trimmedPublic}/`)) {
    const rest = rawUrl.slice(trimmedPublic.length + 1).split(/[?#]/)[0];
    if (rest) {
      return { objectKey: rest, baseUrl: trimmedPublic };
    }
  }

  try {
    const parsed = new URL(rawUrl);
    const endpointHost = config.ossEndpoint.replace(/^https?:\/\//, '').replace(/\/+$/, '');
    const bucketHost = `${config.ossBucket}.${endpointHost}`.toLowerCase();
    if (parsed.host.toLowerCase() === bucketHost) {
      const objectKey = parsed.pathname.replace(/^\/+/, '');
      if (objectKey) {
        return { objectKey, baseUrl: `${parsed.protocol}//${parsed.host}` };
      }
    }
  } catch {
    return null;
  }

  return null;
}

/**
 * 为私有 Bucket 中的 OSS 文件自动生成带时效签名的 GET 链接（30~60 分钟有效）。
 * 外部非本 Bucket 链接或已带签名的链接会原样返回。
 */
export async function resolveSignedOssGetUrl(
  config: CloudConfig,
  rawUrl: string,
  options?: { nowSec?: number; expiresSec?: number },
): Promise<string> {
  const target = extractOssObjectTarget(config, rawUrl);
  if (!target) return rawUrl;

  const nowSec = options?.nowSec ?? Math.floor(Date.now() / 1000);
  const expiresSec =
    options?.expiresSec ?? (Math.floor(nowSec / SIGNED_GET_WINDOW_SEC) + 2) * SIGNED_GET_WINDOW_SEC;
  const cacheKey = `${target.baseUrl}/${target.objectKey}@${expiresSec}`;

  const cached = signedGetCache.get(cacheKey);
  if (cached) return cached;

  const { signedUrl } = await buildOssPresignedUrl({
    method: 'GET',
    endpoint: config.ossEndpoint,
    bucket: config.ossBucket,
    objectKey: target.objectKey,
    contentType: '',
    accessKeyId: config.ossAccessKeyId,
    accessKeySecret: config.ossAccessKeySecret,
    expiresSec,
    baseUrlOverride: target.baseUrl,
  });

  if (signedGetCache.size > 500) {
    signedGetCache.clear();
  }
  signedGetCache.set(cacheKey, signedUrl);
  return signedUrl;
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

function getFileFingerprint(bucket: string, file: File): string {
  return `${bucket}|${file.name}|${file.size}|${file.lastModified}`;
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
    const { signedUrl } = await buildOssPresignedUrl({
      method: 'DELETE',
      endpoint: config.ossEndpoint,
      bucket: config.ossBucket,
      objectKey,
      contentType: '',
      accessKeyId: config.ossAccessKeyId,
      accessKeySecret: config.ossAccessKeySecret,
      subResource: `uploadId=${uploadId}`,
    });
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
  const { signedUrl } = await buildOssPresignedUrl({
    method: 'POST',
    endpoint: config.ossEndpoint,
    bucket: config.ossBucket,
    objectKey,
    contentType: mime,
    accessKeyId: config.ossAccessKeyId,
    accessKeySecret: config.ossAccessKeySecret,
    subResource: 'uploads',
  });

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
  const { signedUrl } = await buildOssPresignedUrl({
    method: 'POST',
    endpoint: config.ossEndpoint,
    bucket: config.ossBucket,
    objectKey,
    contentType: 'application/xml',
    accessKeyId: config.ossAccessKeyId,
    accessKeySecret: config.ossAccessKeySecret,
    subResource: `uploadId=${uploadId}`,
  });

  const resp = await fetch(signedUrl, {
    method: 'POST',
    headers: { 'Content-Type': 'application/xml' },
    body: xmlBody,
    signal,
  });
  if (!resp.ok) {
    const errText = await resp.text().catch(() => '');
    if (resp.status === 404 && errText.includes('NoSuchUpload')) {
      throw new Error('NO_SUCH_UPLOAD');
    }
    throw new Error(`合并分片失败 (${resp.status})`);
  }
}

export interface UploadFileOptions {
  signal?: AbortSignal;
  onProgress?: (progress: UploadProgress) => void;
}

/**
 * 浏览器 / Electron 直传阿里云 OSS：
 * - < 10 MB：单次流式 PUT（带实时字节进度与取消）
 * - >= 10 MB：自动切换 OSS 分片上传（5 MB 切片、3 并发、单片失败重试、localStorage 24h 断点续传）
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
  const mime = inferMimeType(file.type, file.name);
  const kind = resolveFileKind(mime, file.name);
  const ext = sanitizeFileExtension(file.name);
  const suffix = ext ? `.${ext}` : '';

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

  const endpointHost = config.ossEndpoint.replace(/^https?:\/\//, '').replace(/\/+$/, '');
  const makePublicUrl = (key: string) =>
    config.ossPublicBaseUrl
      ? `${config.ossPublicBaseUrl.replace(/\/+$/, '')}/${key}`
      : `https://${config.ossBucket}.${endpointHost}/${key}`;

  // 1) 小文件（< 10 MB）：单次直传 PUT
  if (file.size < MULTIPART_THRESHOLD_BYTES) {
    const objectKey = `gua/${formatUtcDay(new Date())}/${randomHex12()}${suffix}`;
    const { putUrl } = await buildOssPresignedPutUrl({
      endpoint: config.ossEndpoint,
      bucket: config.ossBucket,
      objectKey,
      contentType: mime,
      accessKeyId: config.ossAccessKeyId,
      accessKeySecret: config.ossAccessKeySecret,
    });

    onProgress?.({
      fileName: file.name,
      uploadedBytes: 0,
      totalBytes: file.size,
      percent: 0,
      resumed: false,
    });

    const res = await xhrPutBlob({
      url: putUrl,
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
      url: makePublicUrl(objectKey),
      fileName: file.name,
      mime,
      size: file.size,
      w,
      h,
      dur,
    };
  }

  // 2) 超大文件（>= 10 MB）：分片并发上传 + 断点续传
  const fingerprint = getFileFingerprint(config.ossBucket, file);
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
    const workerController = new AbortController();
    const onExternalAbort = () => workerController.abort();
    if (signal?.aborted) {
      workerController.abort();
    } else {
      signal?.addEventListener('abort', onExternalAbort, { once: true });
    }
    const effectiveSignal = workerController.signal;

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
        if (effectiveSignal.aborted) {
          throw new DOMException('上传已取消', 'AbortError');
        }
        const partNumber = pendingParts[cursor++];
        const start = (partNumber - 1) * cp.chunkSize;
        const end = Math.min(file.size, start + cp.chunkSize);
        const blob = file.slice(start, end);

        let lastErr: Error | null = null;
        for (let attempt = 1; attempt <= PART_MAX_RETRIES; attempt++) {
          try {
            const { signedUrl } = await buildOssPresignedUrl({
              method: 'PUT',
              endpoint: config.ossEndpoint,
              bucket: config.ossBucket,
              objectKey: cp.objectKey,
              contentType: 'application/octet-stream',
              accessKeyId: config.ossAccessKeyId,
              accessKeySecret: config.ossAccessKeySecret,
              subResource: `partNumber=${partNumber}&uploadId=${cp.uploadId}`,
            });

            const res = await xhrPutBlob({
              url: signedUrl,
              body: blob,
              contentType: 'application/octet-stream',
              signal: effectiveSignal,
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
              throw new Error('上传校验失败，请稍后重试');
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
              await sleep(attempt * 1000, effectiveSignal);
            }
          }
        }
        if (lastErr) {
          workerController.abort();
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
      await completeMultipart(config, cp.objectKey, cp.uploadId, cp.completedParts, effectiveSignal);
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
      workerController.abort();
      if (signal?.aborted) {
        // 仅在用户主动取消上传时清理远端碎片与本地断点；网络报错保留断点以便续传
        removeCheckpoint(fingerprint);
        void abortRemoteMultipart(config, cp.objectKey, cp.uploadId);
      }
      throw err;
    } finally {
      signal?.removeEventListener('abort', onExternalAbort);
    }
  };

  let finalObjectKey: string;
  try {
    finalObjectKey = await runMultipart(checkpoint, resumed);
  } catch (err) {
    // 若旧断点已在云端被生命周期回收（NoSuchUpload），自动清断点后重新开传一次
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

  return {
    kind,
    url: makePublicUrl(finalObjectKey),
    fileName: file.name,
    mime,
    size: file.size,
    w,
    h,
    dur,
  };
}
