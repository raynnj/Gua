import { CloudConfig, isOssConfigured } from '../../config/cloudConfig';
import { FileBody, FileKind, FileKinds } from '../protocol/protocolModels';

export function resolveFileKind(mime: string, fileName: string): FileKind {
  const lowerMime = mime.toLowerCase();
  const ext = fileName.includes('.') ? fileName.split('.').pop()!.toLowerCase() : '';
  if (lowerMime === 'image/gif' || ext === 'gif') return FileKinds.GIF;
  if (lowerMime.startsWith('image/')) return FileKinds.IMAGE;
  if (lowerMime.startsWith('video/')) return FileKinds.VIDEO;
  return FileKinds.FILE;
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

export async function buildOssPresignedPutUrl(params: {
  endpoint: string;
  bucket: string;
  objectKey: string;
  contentType: string;
  accessKeyId: string;
  accessKeySecret: string;
  expiresSec?: number;
}): Promise<{ putUrl: string; plainUrl: string }> {
  const expires = params.expiresSec ?? Math.floor(Date.now() / 1000) + 600;
  const endpointHost = params.endpoint.replace(/^https?:\/\//, '').replace(/\/+$/, '');
  const stringToSign = `PUT\n\n${params.contentType}\n${expires}\n/${params.bucket}/${params.objectKey}`;
  const signature = await hmacSha1Base64(params.accessKeySecret, stringToSign);
  const plainUrl = `https://${params.bucket}.${endpointHost}/${params.objectKey}`;
  const putUrl =
    `${plainUrl}?OSSAccessKeyId=${encodeURIComponent(params.accessKeyId)}` +
    `&Expires=${expires}&Signature=${encodeURIComponent(signature)}`;
  return { putUrl, plainUrl };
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

/**
 * 浏览器直传阿里云 OSS（V1 Presigned PUT + Web Crypto HMAC-SHA1），
 * 上传后返回跨端统一 FileBody 元数据供 DataChannel 广播。
 */
export async function uploadFileToOss(config: CloudConfig, file: File): Promise<FileBody> {
  if (!isOssConfigured(config)) {
    throw new Error('暂未启用文件上传功能');
  }

  const mime = file.type || 'application/octet-stream';
  const kind = resolveFileKind(mime, file.name);
  const ext = file.name.includes('.') ? file.name.split('.').pop()!.toLowerCase() : '';
  const suffix = ext && ext.length <= 8 ? `.${ext}` : '';
  const objectKey = `gua/${formatUtcDay(new Date())}/${randomHex12()}${suffix}`;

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

  const { putUrl, plainUrl } = await buildOssPresignedPutUrl({
    endpoint: config.ossEndpoint,
    bucket: config.ossBucket,
    objectKey,
    contentType: mime,
    accessKeyId: config.ossAccessKeyId,
    accessKeySecret: config.ossAccessKeySecret,
  });

  const resp = await fetch(putUrl, {
    method: 'PUT',
    headers: { 'Content-Type': mime },
    body: file,
  });

  if (!resp.ok) {
    throw new Error(`上传失败 (${resp.status})`);
  }

  const publicUrl = config.ossPublicBaseUrl
    ? `${config.ossPublicBaseUrl.replace(/\/+$/, '')}/${objectKey}`
    : plainUrl;

  return {
    kind,
    url: publicUrl,
    fileName: file.name,
    mime,
    size: file.size,
    w,
    h,
    dur,
  };
}
