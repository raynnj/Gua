/**
 * Gua 阿里云 ESA 边缘函数入口。
 * 注意：ESA 运行时 fetch 签名固定为 fetch(request, context, env)，env 为第 3 参数。
 */

import { resolveRuntimeConfig } from "./config.js";
import { verifyHeaderToken } from "./auth.js";
import {
  buildLivePushCredentials,
  buildRtsPlayUrl,
  createArtcBase64Token,
} from "./signing.js";
import { handleStorageRequest } from "./oss-proxy.js";

const CHANNEL_ID_REGEX = /^[a-zA-Z0-9_-]{1,32}$/;
const STREAM_NAME_REGEX = /^[a-zA-Z0-9_-]{1,64}$/;

function jsonResponse(status, body) {
  return new Response(JSON.stringify(body), {
    status,
    headers: {
      "Content-Type": "application/json; charset=utf-8",
      "Cache-Control": "no-store",
    },
  });
}

async function readJsonBody(request) {
  try {
    const body = await request.json();
    return body && typeof body === "object" ? body : null;
  } catch {
    return null;
  }
}

export function stripBasePath(pathname, basePath) {
  if (!basePath) {
    return pathname;
  }
  if (pathname === basePath) {
    return "/";
  }
  if (pathname.startsWith(`${basePath}/`)) {
    return pathname.slice(basePath.length);
  }
  return null;
}

export async function handleRequest(request, context, env, injectedDeps = {}) {
  const deps = {
    fetch: injectedDeps.fetch ?? globalThis.fetch.bind(globalThis),
    cache: injectedDeps.cache ?? (typeof globalThis.cache !== "undefined" ? globalThis.cache : undefined),
    EdgeKV: injectedDeps.EdgeKV ?? globalThis.EdgeKV,
    waitUntil: injectedDeps.waitUntil ?? (typeof context?.waitUntil === "function" ? context.waitUntil.bind(context) : undefined),
    nowSec: injectedDeps.nowSec ?? (() => Math.floor(Date.now() / 1000)),
    nowDate: injectedDeps.nowDate ?? (() => new Date()),
  };

  try {
    const config = await resolveRuntimeConfig(env, { EdgeKV: deps.EdgeKV });
    const url = new URL(request.url);
    const routePath = stripBasePath(url.pathname, config.basePath);
    if (routePath === null) {
      return jsonResponse(404, { error: "NOT_FOUND", message: "Route not found" });
    }

    // 1. 存储加速路径：{base}/storage/<yyyyMMdd>/<file>
    if (routePath.startsWith("/storage/")) {
      const storagePath = routePath.slice("/storage/".length);
      return await handleStorageRequest(request, url, storagePath, config, deps);
    }

    // 2. 凭证签发 API：{base}/api/*
    if (routePath.startsWith("/api/")) {
      if (request.method !== "POST") {
        return jsonResponse(405, { error: "METHOD_NOT_ALLOWED", message: "Use POST" });
      }
      if (!verifyHeaderToken(request, config.appToken)) {
        return jsonResponse(401, { error: "UNAUTHORIZED", message: "Missing or invalid token" });
      }

      if (routePath === "/api/artc/token") {
        if (!config.isArtcEnabled) {
          return jsonResponse(503, { error: "FEATURE_DISABLED", message: "Voice service is not configured" });
        }
        const body = await readJsonBody(request);
        const channelId = typeof body?.channelId === "string" ? body.channelId.trim() : "";
        const userId = typeof body?.userId === "string" ? body.userId.trim() : "";
        if (!CHANNEL_ID_REGEX.test(channelId) || !userId || userId.length > 64) {
          return jsonResponse(400, { error: "BAD_REQUEST", message: "Invalid channelId or userId" });
        }
        const result = await createArtcBase64Token({
          appId: config.artcAppId,
          appKey: config.artcAppKey,
          channelId,
          userId,
          expireAtSeconds: deps.nowSec() + 24 * 3600,
        });
        return jsonResponse(200, result);
      }

      if (routePath === "/api/live/push") {
        if (!config.isLiveEnabled) {
          return jsonResponse(503, { error: "FEATURE_DISABLED", message: "Live service is not configured" });
        }
        const body = await readJsonBody(request);
        const streamName = typeof body?.streamName === "string" ? body.streamName.trim() : "";
        if (!STREAM_NAME_REGEX.test(streamName)) {
          return jsonResponse(400, { error: "BAD_REQUEST", message: "Invalid streamName" });
        }
        const result = buildLivePushCredentials({
          pushDomain: config.livePushDomain,
          appName: config.liveAppName,
          streamName,
          authKey: config.liveAuthKey,
          expireAtSeconds: deps.nowSec() + 3600,
        });
        return jsonResponse(200, result);
      }

      if (routePath === "/api/live/play") {
        if (!config.isLiveEnabled) {
          return jsonResponse(503, { error: "FEATURE_DISABLED", message: "Live service is not configured" });
        }
        const body = await readJsonBody(request);
        const streamName = typeof body?.streamName === "string" ? body.streamName.trim() : "";
        if (!STREAM_NAME_REGEX.test(streamName)) {
          return jsonResponse(400, { error: "BAD_REQUEST", message: "Invalid streamName" });
        }
        const result = buildRtsPlayUrl({
          playDomain: config.livePlayDomain,
          appName: config.liveAppName,
          streamName,
          authKey: config.liveAuthKey,
          expireAtSeconds: deps.nowSec() + 3600,
        });
        return jsonResponse(200, result);
      }

      return jsonResponse(404, { error: "NOT_FOUND", message: "Unknown API endpoint" });
    }

    return jsonResponse(404, { error: "NOT_FOUND", message: "Not found" });
  } catch (err) {
    console.error("[gua-edge] Unhandled request error:", request.method, err?.message ?? String(err));
    return jsonResponse(500, { error: "INTERNAL_ERROR", message: "Internal error" });
  }
}

export default {
  async fetch(request, context, env) {
    return handleRequest(request, context, env);
  },
};
