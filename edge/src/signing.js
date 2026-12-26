/**
 * 阿里云签名算法纯 Web Crypto + 零依赖实现：
 * - ARTC 单参数 Base64 Token（SHA-256，见 specs/signing.md §1）
 * - 视频直播 A 类 URL 鉴权（MD5，见 specs/signing.md §2）
 * - OSS V1 Authorization 头签名（HMAC-SHA1）
 */

import { bytesToHexLower } from "./auth.js";

const encoder = new TextEncoder();

// ---------------------------------------------------------------------------
// 1. ARTC 单参数 Base64 Token (SHA-256)
// ---------------------------------------------------------------------------

export async function sha256Hex(input) {
  const digest = await crypto.subtle.digest("SHA-256", encoder.encode(input));
  return bytesToHexLower(new Uint8Array(digest));
}

function bytesToBase64(bytes) {
  let binary = "";
  const chunkSize = 0x8000;
  for (let i = 0; i < bytes.length; i += chunkSize) {
    const slice = bytes.subarray(i, i + chunkSize);
    binary += String.fromCharCode(...slice);
  }
  return btoa(binary);
}

export async function createArtcBase64Token({
  appId,
  appKey,
  channelId,
  userId,
  nonce = "",
  expireAtSeconds = Math.floor(Date.now() / 1000) + 24 * 3600,
}) {
  const raw = `${appId}${appKey}${channelId}${userId}${nonce}${expireAtSeconds}`;
  const token = await sha256Hex(raw);
  const payload = JSON.stringify({
    appid: appId,
    channelid: channelId,
    userid: userId,
    nonce,
    timestamp: expireAtSeconds,
    token,
  });
  return {
    token: bytesToBase64(encoder.encode(payload)),
    expireAt: expireAtSeconds,
  };
}

// ---------------------------------------------------------------------------
// 2. 阿里云视频直播 A 类 URL 鉴权 (标准 RFC 1321 MD5)
// ---------------------------------------------------------------------------

const MD5_S = [
  7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22, 7, 12, 17, 22,
  5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20, 5, 9, 14, 20,
  4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23, 4, 11, 16, 23,
  6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21, 6, 10, 15, 21,
];

const MD5_K = Array.from({ length: 64 }, (_, i) =>
  Math.floor(Math.abs(Math.sin(i + 1)) * 0x100000000) >>> 0
);

export function md5Hex(input) {
  const data = encoder.encode(input);
  const bitLen = data.length * 8;
  const paddedLen = (((data.length + 8) >> 6) + 1) << 6;
  const buf = new Uint8Array(paddedLen);
  buf.set(data);
  buf[data.length] = 0x80;

  const view = new DataView(buf.buffer);
  view.setUint32(paddedLen - 8, bitLen >>> 0, true);
  view.setUint32(paddedLen - 4, Math.floor(bitLen / 0x100000000) >>> 0, true);

  let a0 = 0x67452301;
  let b0 = 0xefcdab89;
  let c0 = 0x98badcfe;
  let d0 = 0x10325476;

  const m = new Uint32Array(16);

  for (let offset = 0; offset < paddedLen; offset += 64) {
    for (let j = 0; j < 16; j++) {
      m[j] = view.getUint32(offset + j * 4, true);
    }

    let a = a0;
    let b = b0;
    let c = c0;
    let d = d0;

    for (let i = 0; i < 64; i++) {
      let f;
      let g;
      if (i < 16) {
        f = (b & c) | (~b & d);
        g = i;
      } else if (i < 32) {
        f = (d & b) | (~d & c);
        g = (5 * i + 1) % 16;
      } else if (i < 48) {
        f = b ^ c ^ d;
        g = (3 * i + 5) % 16;
      } else {
        f = c ^ (b | ~d);
        g = (7 * i) % 16;
      }

      const sum = (a + f + MD5_K[i] + m[g]) >>> 0;
      const shift = MD5_S[i];
      const rotated = ((sum << shift) | (sum >>> (32 - shift))) >>> 0;
      a = d;
      d = c;
      c = b;
      b = (b + rotated) >>> 0;
    }

    a0 = (a0 + a) >>> 0;
    b0 = (b0 + b) >>> 0;
    c0 = (c0 + c) >>> 0;
    d0 = (d0 + d) >>> 0;
  }

  const out = new Uint8Array(16);
  const outView = new DataView(out.buffer);
  outView.setUint32(0, a0, true);
  outView.setUint32(4, b0, true);
  outView.setUint32(8, c0, true);
  outView.setUint32(12, d0, true);
  return bytesToHexLower(out);
}

export function buildLiveAuthKey({
  appName,
  streamName,
  authKey,
  expireAtSeconds = Math.floor(Date.now() / 1000) + 3600,
  rand = "0",
  uid = "0",
}) {
  const uri = `/${appName}/${streamName}`;
  const sstring = `${uri}-${expireAtSeconds}-${rand}-${uid}-${authKey}`;
  const hash = md5Hex(sstring);
  return `${expireAtSeconds}-${rand}-${uid}-${hash}`;
}

export function buildLivePushCredentials({
  pushDomain,
  appName,
  streamName,
  authKey,
  expireAtSeconds = Math.floor(Date.now() / 1000) + 3600,
  rand = "0",
  uid = "0",
}) {
  const domain = pushDomain.trim().replace(/^https?:\/\//i, "").replace(/\/+$/, "");
  const auth = buildLiveAuthKey({ appName, streamName, authKey, expireAtSeconds, rand, uid });
  const server = `rtmp://${domain}/${appName}`;
  const streamKey = `${streamName}?auth_key=${auth}`;
  const fullUrl = `${server}/${streamKey}`;
  const whipUrl = `https://${domain}/${appName}/${streamKey}`;
  return {
    ertmp: { server, streamKey, fullUrl },
    whipUrl,
    expireAt: expireAtSeconds,
  };
}

export function buildRtsPlayUrl({
  playDomain,
  appName,
  streamName,
  authKey,
  expireAtSeconds = Math.floor(Date.now() / 1000) + 3600,
  rand = "0",
  uid = "0",
}) {
  const domain = playDomain.trim().replace(/^https?:\/\//i, "").replace(/\/+$/, "");
  const auth = buildLiveAuthKey({ appName, streamName, authKey, expireAtSeconds, rand, uid });
  return {
    playUrl: `artc://${domain}/${appName}/${streamName}?auth_key=${auth}`,
    expireAt: expireAtSeconds,
  };
}

// ---------------------------------------------------------------------------
// 3. 阿里云 OSS V1 Authorization 头签名 (HMAC-SHA1)
// ---------------------------------------------------------------------------

export function formatRfc1123Date(date = new Date()) {
  return date.toUTCString();
}

export async function buildOssV1Authorization({
  accessKeyId,
  accessKeySecret,
  method,
  contentType = "",
  gmtDate,
  bucket,
  objectKey,
  subResource = "",
}) {
  const suffix = subResource ? `?${subResource}` : "";
  const stringToSign = `${method}\n\n${contentType}\n${gmtDate}\n/${bucket}/${objectKey}${suffix}`;
  const key = await crypto.subtle.importKey(
    "raw",
    encoder.encode(accessKeySecret),
    { name: "HMAC", hash: "SHA-1" },
    false,
    ["sign"]
  );
  const sigBuffer = await crypto.subtle.sign("HMAC", key, encoder.encode(stringToSign));
  const signature = bytesToBase64(new Uint8Array(sigBuffer));
  return `OSS ${accessKeyId}:${signature}`;
}
