import { md5Hex } from './md5';

export async function sha256Hex(input: string): Promise<string> {
  const bytes = new TextEncoder().encode(input);
  const digest = await globalThis.crypto.subtle.digest('SHA-256', bytes);
  return Array.from(new Uint8Array(digest), (b) => b.toString(16).padStart(2, '0')).join('');
}

function toBase64Utf8(text: string): string {
  const bytes = new TextEncoder().encode(text);
  let binary = '';
  for (let i = 0; i < bytes.length; i++) {
    binary += String.fromCharCode(bytes[i]);
  }
  return btoa(binary);
}

export async function computeArtcTokenHash(
  appId: string,
  appKey: string,
  channelId: string,
  userId: string,
  timestampSec: number,
  nonce = '',
): Promise<string> {
  const raw = `${appId}${appKey}${channelId}${userId}${nonce}${timestampSec}`;
  return sha256Hex(raw);
}

/**
 * 阿里云 ARTC 单参数 Base64 Token（与 specs/signing.md 100% 对齐）
 */
export async function buildArtcBase64Token(params: {
  appId: string;
  appKey: string;
  channelId: string;
  userId: string;
  timestampSec?: number;
  nonce?: string;
}): Promise<string> {
  const timestamp = params.timestampSec ?? Math.floor(Date.now() / 1000) + 24 * 3600;
  const nonce = params.nonce ?? '';
  const token = await computeArtcTokenHash(
    params.appId,
    params.appKey,
    params.channelId,
    params.userId,
    timestamp,
    nonce,
  );
  const payload = JSON.stringify({
    appid: params.appId,
    channelid: params.channelId,
    userid: params.userId,
    nonce,
    timestamp,
    token,
  });
  return toBase64Utf8(payload);
}

/**
 * 阿里云视频直播 A 类 URL 鉴权 auth_key（与 specs/signing.md 100% 对齐）
 */
export function buildLiveAuthKey(params: {
  appName: string;
  streamName: string;
  authKey: string;
  timestampSec?: number;
  rand?: string;
  uid?: string;
}): string {
  const timestamp = params.timestampSec ?? Math.floor(Date.now() / 1000) + 3600;
  const rand = params.rand ?? '0';
  const uid = params.uid ?? '0';
  const uri = `/${params.appName}/${params.streamName}`;
  const sstring = `${uri}-${timestamp}-${rand}-${uid}-${params.authKey}`;
  const md5hash = md5Hex(sstring);
  return `${timestamp}-${rand}-${uid}-${md5hash}`;
}

export function buildWhipPushUrl(params: {
  pushDomain: string;
  appName: string;
  streamName: string;
  authKey: string;
  timestampSec?: number;
  rand?: string;
}): string {
  const domain = params.pushDomain.replace(/^https?:\/\//, '').replace(/\/+$/, '');
  const auth = buildLiveAuthKey(params);
  return `https://${domain}/${params.appName}/${params.streamName}?auth_key=${auth}`;
}

export function buildRtsPlayUrl(params: {
  playDomain: string;
  appName: string;
  streamName: string;
  authKey: string;
  timestampSec?: number;
  rand?: string;
}): string {
  const domain = params.playDomain.replace(/^(artc|https?):\/\//, '').replace(/\/+$/, '');
  const auth = buildLiveAuthKey(params);
  return `artc://${domain}/${params.appName}/${params.streamName}?auth_key=${auth}`;
}
