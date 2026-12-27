/**
 * OSS 边缘代理与旁路鉴权处理：
 * - 上传写操作（PUT / POST / DELETE /storage/<yyyyMMdd>/<file>）：
 *   校验 X-Gua-Token + 路径与子资源白名单，现场签发 OSS V1 Authorization 并流式转发到私有 OSS。
 * - 读取操作（GET / HEAD /storage/<yyyyMMdd>/<file>?exp=...&sig=...）：
 *   - bypass 模式（默认）：仅做毫秒级验签，通过返回 200 放行至 ESA 原生边缘缓存 + 私有 OSS 回源，失败返回 403；
 *   - proxy 模式（可选单函数兜底）：验签后查 ESA Cache API（http:// 规范 Key），未命中签名回源 OSS 并缓存 <= 50MB 响应，Range 206 原样透传。
 */

import { verifyHeaderToken, verifyMediaReadAuth } from "./auth.js";
import { buildOssV1Authorization, formatRfc1123Date } from "./signing.js";

const STORAGE_PATH_REGEX = /^[0-9]{8}\/[a-zA-Z0-9._-]{1,64}$/;
const UPLOAD_ID_REGEX = /^[a-zA-Z0-9._-]{1,128}$/;
const MAX_EDGE_CACHE_BYTES = 50 * 1024 * 1024;
const EDGE_CACHE_TTL_SEC = 7 * 24 * 3600;

function jsonError(status, error, message) {
  return new Response(JSON.stringify({ error, message }), {
    status,
    headers: {
      "Content-Type": "application/json; charset=utf-8",
      "Cache-Control": "no-store",
    },
  });
}

export function isValidStoragePath(storagePath) {
  if (typeof storagePath !== "string") return false;
  if (!STORAGE_PATH_REGEX.test(storagePath)) return false;
  if (storagePath.includes("..")) return false;
  return true;
}

/**
 * 校验并归一化 OSS 分片上传允许的子资源参数，严格防止参数注入。
 * 返回 { ok: true, subResource } 或 { ok: false, status, error, message }。
 */
export function resolveWriteSubResource(method, url) {
  const params = url.searchParams;
  const keys = Array.from(new Set(params.keys()));

  if (method === "PUT") {
    if (keys.length === 0) {
      return { ok: true, subResource: "" };
    }
    if (keys.length === 2 && params.has("partNumber") && params.has("uploadId")) {
      const partStr = params.get("partNumber") ?? "";
      const uploadId = params.get("uploadId") ?? "";
      if (!/^[1-9][0-9]{0,4}$/.test(partStr)) {
        return { ok: false, status: 400, error: "BAD_REQUEST", message: "Invalid partNumber" };
      }
      const partNum = Number(partStr);
      if (partNum < 1 || partNum > 10000 || !UPLOAD_ID_REGEX.test(uploadId)) {
        return { ok: false, status: 400, error: "BAD_REQUEST", message: "Invalid multipart parameters" };
      }
      // OSS V1 规范：子资源按字典序排列（partNumber < uploadId）
      return { ok: true, subResource: `partNumber=${partNum}&uploadId=${uploadId}` };
    }
    return { ok: false, status: 400, error: "BAD_REQUEST", message: "Unsupported PUT query parameters" };
  }

  if (method === "POST") {
    if (keys.length === 1 && keys[0] === "uploads" && (params.get("uploads") ?? "") === "") {
      return { ok: true, subResource: "uploads" };
    }
    if (keys.length === 1 && keys[0] === "uploadId") {
      const uploadId = params.get("uploadId") ?? "";
      if (!UPLOAD_ID_REGEX.test(uploadId)) {
        return { ok: false, status: 400, error: "BAD_REQUEST", message: "Invalid uploadId" };
      }
      return { ok: true, subResource: `uploadId=${uploadId}` };
    }
    return { ok: false, status: 400, error: "BAD_REQUEST", message: "Unsupported POST query parameters" };
  }

  if (method === "DELETE") {
    if (keys.length === 1 && keys[0] === "uploadId") {
      const uploadId = params.get("uploadId") ?? "";
      if (!UPLOAD_ID_REGEX.test(uploadId)) {
        return { ok: false, status: 400, error: "BAD_REQUEST", message: "Invalid uploadId" };
      }
      return { ok: true, subResource: `uploadId=${uploadId}` };
    }
    return { ok: false, status: 400, error: "BAD_REQUEST", message: "Unsupported DELETE query parameters" };
  }

  return { ok: false, status: 405, error: "METHOD_NOT_ALLOWED", message: "Method not allowed" };
}

export function buildOssTargetUrl(config, objectKey, subResource = "") {
  const endpointHost = config.ossEndpoint
    .trim()
    .replace(/^https?:\/\//i, "")
    .replace(/\/+$/, "");
  const suffix = subResource ? `?${subResource}` : "";
  return `https://${config.ossBucket.trim()}.${endpointHost}/${objectKey}${suffix}`;
}

function isNullBodyStatus(status) {
  return status === 204 || status === 205 || status === 304;
}

async function handleStorageWrite(request, url, storagePath, config, deps) {
  if (!verifyHeaderToken(request, config.appToken)) {
    return jsonError(401, "UNAUTHORIZED", "Missing or invalid token");
  }
  if (!config.isOssEnabled) {
    return jsonError(503, "FEATURE_DISABLED", "Storage service is not configured");
  }

  const subRes = resolveWriteSubResource(request.method, url);
  if (!subRes.ok) {
    return jsonError(subRes.status, subRes.error, subRes.message);
  }

  const objectKey = `${config.ossKeyPrefix}${storagePath}`;
  const contentType = request.method === "DELETE"
    ? ""
    : (request.headers.get("Content-Type") ?? "");
  const gmtDate = formatRfc1123Date(deps.nowDate());
  const authorization = await buildOssV1Authorization({
    accessKeyId: config.ossAccessKeyId,
    accessKeySecret: config.ossAccessKeySecret,
    method: request.method,
    contentType,
    gmtDate,
    bucket: config.ossBucket,
    objectKey,
    subResource: subRes.subResource,
  });

  // 严格白名单构造转发头，避免触发 ESA Fetch 黑名单头（host/connection/keep-alive 等）
  const outHeaders = new Headers();
  outHeaders.set("Date", gmtDate);
  outHeaders.set("Authorization", authorization);
  if (contentType) {
    outHeaders.set("Content-Type", contentType);
  }

  const hasBody = request.method === "PUT" || request.method === "POST";
  if (hasBody) {
    const contentLength = request.headers.get("Content-Length");
    if (contentLength !== null && /^[0-9]+$/.test(contentLength.trim())) {
      outHeaders.set("Content-Length", contentLength.trim());
    } else if (request.body === null) {
      // HTTP/2 空体 POST(?uploads) / 0B PUT 显式补 Content-Length: 0，避免 OSS 返回 411 Length Required
      outHeaders.set("Content-Length", "0");
    }
  }

  const fetchInit = {
    method: request.method,
    headers: outHeaders,
    decompress: "manual",
    redirect: "manual",
  };
  if (hasBody && request.body !== null) {
    fetchInit.body = request.body;
    fetchInit.duplex = "half";
  }

  const ossUrl = buildOssTargetUrl(config, objectKey, subRes.subResource);
  let upstream;
  try {
    upstream = await deps.fetch(ossUrl, fetchInit);
  } catch (err) {
    console.error("[gua-edge] OSS write upstream failed:", request.method, err?.message ?? String(err));
    return jsonError(502, "UPSTREAM_ERROR", "Upstream storage unreachable");
  }

  const respHeaders = new Headers();
  respHeaders.set("Cache-Control", "no-store");
  for (const h of ["ETag", "Content-Type", "Content-Length", "x-oss-request-id"]) {
    const val = upstream.headers.get(h);
    if (val !== null) {
      respHeaders.set(h, val);
    }
  }

  const nullBody = isNullBodyStatus(upstream.status);
  if (nullBody && upstream.body !== null) {
    upstream.body.cancel?.().catch(() => {});
  }
  return new Response(nullBody ? null : upstream.body, {
    status: upstream.status,
    headers: respHeaders,
  });
}

async function handleStorageRead(request, url, storagePath, config, deps) {
  const authorized = await verifyMediaReadAuth(
    request,
    url,
    storagePath,
    config.appToken,
    deps.nowSec()
  );
  if (!authorized) {
    return jsonError(403, "FORBIDDEN", "Invalid or expired media signature");
  }

  // 旁路模式（默认）：仅返回 200 放行，由 ESA 原生边缘缓存 + 私有 OSS 原生回源直接服务媒体字节流
  if (config.storageReadMode === "bypass") {
    return new Response(null, {
      status: 200,
      headers: {
        "Cache-Control": "no-store",
        "X-Gua-Auth": "ok",
      },
    });
  }

  // 代理模式（可选单函数兜底）：使用 ESA Cache API（严格 http:// 规范 Key）+ 私有 OSS 回源
  if (!config.isOssEnabled) {
    return jsonError(503, "FEATURE_DISABLED", "Storage service is not configured");
  }

  const objectKey = `${config.ossKeyPrefix}${storagePath}`;
  const isRangeRequest = request.headers.has("Range");
  const isCacheableGet = request.method === "GET" && !isRangeRequest;
  // ESA Cache API 仅支持 http:// 协议作为 Key，并剥离 exp/sig 保证不同好友命中同一缓存
  const cacheKey = `http://gua-oss-cache.internal/${objectKey}`;
  const edgeCache = deps.cache;

  if (isCacheableGet && edgeCache && typeof edgeCache.get === "function") {
    try {
      const cached = await edgeCache.get(cacheKey);
      if (cached) {
        const hitHeaders = new Headers(cached.headers);
        hitHeaders.set("Cache-Control", "private, max-age=1800");
        hitHeaders.set("X-Gua-Cache", "HIT");
        return new Response(cached.body, {
          status: cached.status,
          headers: hitHeaders,
        });
      }
    } catch (err) {
      // 缓存读取异常或并发锁直接回源降级
      console.warn("[gua-edge] Edge cache get failed:", err?.message ?? String(err));
    }
  }

  const gmtDate = formatRfc1123Date(deps.nowDate());
  const authorization = await buildOssV1Authorization({
    accessKeyId: config.ossAccessKeyId,
    accessKeySecret: config.ossAccessKeySecret,
    method: request.method,
    contentType: "",
    gmtDate,
    bucket: config.ossBucket,
    objectKey,
  });

  const outHeaders = new Headers();
  outHeaders.set("Date", gmtDate);
  outHeaders.set("Authorization", authorization);
  for (const h of ["Range", "If-Range", "If-None-Match", "If-Modified-Since"]) {
    const val = request.headers.get(h);
    if (val !== null) {
      outHeaders.set(h, val);
    }
  }

  const ossUrl = buildOssTargetUrl(config, objectKey);
  let upstream;
  try {
    upstream = await deps.fetch(ossUrl, {
      method: request.method,
      headers: outHeaders,
      decompress: "manual",
      redirect: "manual",
    });
  } catch (err) {
    console.error("[gua-edge] OSS read upstream failed:", request.method, err?.message ?? String(err));
    return jsonError(502, "UPSTREAM_ERROR", "Upstream storage unreachable");
  }

  const passHeaders = new Headers();
  for (const h of [
    "Content-Type",
    "Content-Length",
    "Content-Range",
    "Accept-Ranges",
    "ETag",
    "Last-Modified",
    "Content-Disposition",
  ]) {
    const val = upstream.headers.get(h);
    if (val !== null) {
      passHeaders.set(h, val);
    }
  }
  const cacheableStatus = upstream.status === 200 || upstream.status === 206 || upstream.status === 304;
  passHeaders.set("Cache-Control", cacheableStatus ? "private, max-age=1800" : "no-store");
  passHeaders.set("X-Gua-Cache", "MISS");

  const nullBody = request.method === "HEAD" || isNullBodyStatus(upstream.status);
  if (nullBody && upstream.body !== null) {
    upstream.body.cancel?.().catch(() => {});
  }
  const clientResp = new Response(
    nullBody ? null : upstream.body,
    {
      status: upstream.status,
      headers: passHeaders,
    }
  );

  // 非 Range 的 200 响应且体积 <= 50MB 时写入 ESA 边缘缓存
  const contentLenNum = Number(upstream.headers.get("Content-Length") ?? "NaN");
  if (
    isCacheableGet &&
    upstream.status === 200 &&
    Number.isFinite(contentLenNum) &&
    contentLenNum > 0 &&
    contentLenNum <= MAX_EDGE_CACHE_BYTES &&
    edgeCache &&
    typeof edgeCache.put === "function"
  ) {
    try {
      const toCache = clientResp.clone();
      const cacheHeaders = new Headers(toCache.headers);
      cacheHeaders.set("Cache-Control", `public, max-age=${EDGE_CACHE_TTL_SEC}`);
      cacheHeaders.delete("X-Gua-Cache");
      const cacheEntry = new Response(toCache.body, {
        status: 200,
        headers: cacheHeaders,
      });
      const cacheWrite = Promise.resolve()
        .then(() => edgeCache.put(cacheKey, cacheEntry))
        .catch((err) => {
          // Cache 配额超限或并发写锁不影响正常返回
          console.warn("[gua-edge] Edge cache put failed:", err?.message ?? String(err));
        });
      if (typeof deps.waitUntil === "function") {
        deps.waitUntil(cacheWrite);
      } else {
        await cacheWrite;
      }
    } catch (err) {
      console.warn("[gua-edge] Edge cache clone/put failed:", err?.message ?? String(err));
    }
  }

  return clientResp;
}

export async function handleStorageRequest(request, url, storagePath, config, deps) {
  if (!isValidStoragePath(storagePath)) {
    return jsonError(403, "FORBIDDEN", "Invalid storage object path");
  }

  if (request.method === "GET" || request.method === "HEAD") {
    return handleStorageRead(request, url, storagePath, config, deps);
  }
  if (request.method === "PUT" || request.method === "POST" || request.method === "DELETE") {
    return handleStorageWrite(request, url, storagePath, config, deps);
  }
  return jsonError(405, "METHOD_NOT_ALLOWED", "Method not allowed");
}
