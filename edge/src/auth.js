/**
 * 鉴权工具（恒定时间比对 + Web Crypto HMAC-SHA256 边缘媒体 URL 签名校验）。
 * 签名算法规范见 specs/signing.md §3 与 specs/edge-api.md §3.3。
 */

const encoder = new TextEncoder();
const MAX_MEDIA_EXP_WINDOW_SEC = 7200;

export function timingSafeEqual(a, b) {
  if (typeof a !== "string" || typeof b !== "string") return false;
  const aBytes = encoder.encode(a);
  const bBytes = encoder.encode(b);
  const len = Math.max(aBytes.length, bBytes.length);
  let diff = aBytes.length ^ bBytes.length;
  for (let i = 0; i < len; i++) {
    diff |= (aBytes[i] ?? 0) ^ (bBytes[i] ?? 0);
  }
  return diff === 0;
}

export function bytesToHexLower(bytes) {
  let out = "";
  for (let i = 0; i < bytes.length; i++) {
    out += bytes[i].toString(16).padStart(2, "0");
  }
  return out;
}

export function verifyHeaderToken(request, appToken) {
  if (!appToken) return false;
  const provided = request.headers.get("X-Gua-Token") ?? "";
  return provided.length > 0 && timingSafeEqual(provided, appToken);
}

/**
 * 计算边缘存储读链接签名：
 * sig = hexLower(HMAC-SHA256(appToken, "storage/" + storagePath + ":" + expSec))
 */
export async function computeMediaSignature(appToken, storagePath, expSec) {
  const key = await crypto.subtle.importKey(
    "raw",
    encoder.encode(appToken),
    { name: "HMAC", hash: "SHA-256" },
    false,
    ["sign"]
  );
  const payload = `storage/${storagePath}:${expSec}`;
  const sigBuffer = await crypto.subtle.sign("HMAC", key, encoder.encode(payload));
  return bytesToHexLower(new Uint8Array(sigBuffer));
}

/**
 * 校验 GET / HEAD 媒体读取请求：
 * 1. 支持 Header: X-Gua-Token 直接鉴权；
 * 2. 支持查询参数 ?exp=<unixSec>&sig=<64位小写hex> 签名鉴权。
 */
export async function verifyMediaReadAuth(request, url, storagePath, appToken, nowSec = Math.floor(Date.now() / 1000)) {
  if (!appToken) return false;
  if (verifyHeaderToken(request, appToken)) {
    return true;
  }

  const expStr = url.searchParams.get("exp") ?? "";
  const sig = (url.searchParams.get("sig") ?? "").toLowerCase();
  if (!/^[0-9]{9,12}$/.test(expStr) || !/^[0-9a-f]{64}$/.test(sig)) {
    return false;
  }

  const expSec = Number(expStr);
  if (!Number.isSafeInteger(expSec)) return false;
  if (expSec < nowSec || expSec > nowSec + MAX_MEDIA_EXP_WINDOW_SEC) {
    return false;
  }

  const expected = await computeMediaSignature(appToken, storagePath, expSec);
  return timingSafeEqual(sig, expected);
}
