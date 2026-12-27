import test from "node:test";
import assert from "node:assert/strict";
import { handleRequest } from "../src/index.js";
import { computeMediaSignature } from "../src/auth.js";

const BASE_ENV = {
  GUA_APP_TOKEN: "test-app-token",
  GUA_BASE_PATH: "/gua",
  GUA_ARTC_APP_ID: "artc-app-1",
  GUA_ARTC_APP_KEY: "artc-secret-1",
  GUA_LIVE_PUSH_DOMAIN: "push.example.com",
  GUA_LIVE_PLAY_DOMAIN: "play.example.com",
  GUA_LIVE_APP_NAME: "gua",
  GUA_LIVE_AUTH_KEY: "testLiveKey123",
  GUA_OSS_ENDPOINT: "https://oss-cn-hangzhou.aliyuncs.com",
  GUA_OSS_BUCKET: "demo-bucket",
  GUA_OSS_ACCESS_KEY_ID: "ak_demo",
  GUA_OSS_ACCESS_KEY_SECRET: "sk_demo",
  GUA_STORAGE_READ_MODE: "bypass",
};

const FIXED_NOW_SEC = 1766707200; // 2025-12-26T00:00:00Z
const FIXED_DEPS = {
  nowSec: () => FIXED_NOW_SEC,
  nowDate: () => new Date(FIXED_NOW_SEC * 1000),
};

test("API routes reject missing or wrong X-Gua-Token with 401", async () => {
  const req = new Request("https://app.example.com/gua/api/artc/token", {
    method: "POST",
    headers: { "Content-Type": "application/json", "X-Gua-Token": "wrong" },
    body: JSON.stringify({ channelId: "room1", userId: "u_1" }),
  });
  const resp = await handleRequest(req, {}, BASE_ENV, FIXED_DEPS);
  assert.equal(resp.status, 401);
});

test("POST /gua/api/artc/token, /live/push, /live/play return valid credentials", async () => {
  const headers = {
    "Content-Type": "application/json",
    "X-Gua-Token": BASE_ENV.GUA_APP_TOKEN,
  };

  const artcResp = await handleRequest(
    new Request("https://app.example.com/gua/api/artc/token", {
      method: "POST",
      headers,
      body: JSON.stringify({ channelId: "room_01", userId: "u_abc" }),
    }),
    {},
    BASE_ENV,
    FIXED_DEPS
  );
  assert.equal(artcResp.status, 200);
  const artcBody = await artcResp.json();
  assert.equal(artcBody.expireAt, FIXED_NOW_SEC + 86400);
  const decoded = JSON.parse(Buffer.from(artcBody.token, "base64").toString("utf8"));
  assert.equal(decoded.appid, "artc-app-1");
  assert.equal(decoded.channelid, "room_01");
  assert.equal(decoded.userid, "u_abc");

  const pushResp = await handleRequest(
    new Request("https://app.example.com/gua/api/live/push", {
      method: "POST",
      headers,
      body: JSON.stringify({ streamName: "u_abc" }),
    }),
    {},
    BASE_ENV,
    FIXED_DEPS
  );
  assert.equal(pushResp.status, 200);
  const pushBody = await pushResp.json();
  assert.equal(pushBody.ertmp.server, "rtmp://push.example.com/gua");
  assert.ok(pushBody.ertmp.streamKey.startsWith("u_abc?auth_key="));
  assert.ok(pushBody.whipUrl.startsWith("https://push.example.com/gua/u_abc?auth_key="));

  const playResp = await handleRequest(
    new Request("https://app.example.com/gua/api/live/play", {
      method: "POST",
      headers,
      body: JSON.stringify({ streamName: "u_abc" }),
    }),
    {},
    BASE_ENV,
    FIXED_DEPS
  );
  assert.equal(playResp.status, 200);
  const playBody = await playResp.json();
  assert.ok(playBody.playUrl.startsWith("artc://play.example.com/gua/u_abc?auth_key="));
});

test("Storage read in bypass mode verifies HMAC-SHA256 and returns 200/403", async () => {
  const storagePath = "20261226/a1b2c3d4e5f6.webp";
  const exp = FIXED_NOW_SEC + 1800;
  const sig = await computeMediaSignature(BASE_ENV.GUA_APP_TOKEN, storagePath, exp);

  const okResp = await handleRequest(
    new Request(`https://app.example.com/gua/storage/${storagePath}?exp=${exp}&sig=${sig}`, {
      method: "GET",
    }),
    {},
    BASE_ENV,
    FIXED_DEPS
  );
  assert.equal(okResp.status, 200);
  assert.equal(okResp.headers.get("X-Gua-Auth"), "ok");

  const expiredResp = await handleRequest(
    new Request(`https://app.example.com/gua/storage/${storagePath}?exp=${FIXED_NOW_SEC - 1}&sig=${sig}`, {
      method: "GET",
    }),
    {},
    BASE_ENV,
    FIXED_DEPS
  );
  assert.equal(expiredResp.status, 403);

  const tamperedResp = await handleRequest(
    new Request(`https://app.example.com/gua/storage/20261226/other.webp?exp=${exp}&sig=${sig}`, {
      method: "GET",
    }),
    {},
    BASE_ENV,
    FIXED_DEPS
  );
  assert.equal(tamperedResp.status, 403);
});

test("Storage rejects traversal or non-storage paths with 403", async () => {
  for (const badPath of [
    "https://app.example.com/gua/storage/downloads/gua.apk",
    "https://app.example.com/gua/storage/20261226/..secret.bin",
    "https://app.example.com/gua/storage/20261226/sub/file.png",
  ]) {
    const resp = await handleRequest(
      new Request(badPath, {
        method: "PUT",
        headers: { "X-Gua-Token": BASE_ENV.GUA_APP_TOKEN },
        body: "data",
      }),
      {},
      BASE_ENV,
      FIXED_DEPS
    );
    assert.equal(resp.status, 403, `Expected 403 for ${badPath}`);
  }
});

test("Storage write proxies single PUT and multipart requests to OSS with V1 Authorization", async () => {
  const seen = [];
  const mockFetch = async (url, init) => {
    const bodyText = init.body ? await new Response(init.body).text() : "";
    seen.push({
      url,
      method: init.method,
      headers: Object.fromEntries(init.headers.entries()),
      decompress: init.decompress,
      bodyText,
    });
    if (url.includes("?uploads")) {
      return new Response("<InitiateMultipartUploadResult><UploadId>up_42</UploadId></InitiateMultipartUploadResult>", {
        status: 200,
        headers: { "Content-Type": "application/xml" },
      });
    }
    return new Response("", { status: 200, headers: { ETag: "\"etag-part-1\"" } });
  };

  // 1. Single PUT
  const putResp = await handleRequest(
    new Request("https://app.example.com/gua/storage/20261226/abc123def456.webp", {
      method: "PUT",
      headers: {
        "X-Gua-Token": BASE_ENV.GUA_APP_TOKEN,
        "Content-Type": "image/webp",
        "Content-Length": "5",
      },
      body: "hello",
    }),
    {},
    BASE_ENV,
    { ...FIXED_DEPS, fetch: mockFetch }
  );
  assert.equal(putResp.status, 200);
  assert.equal(seen[0].url, "https://demo-bucket.oss-cn-hangzhou.aliyuncs.com/gua/storage/20261226/abc123def456.webp");
  assert.equal(seen[0].decompress, "manual");
  assert.ok(seen[0].headers.authorization.startsWith("OSS ak_demo:"));
  assert.equal(seen[0].headers["content-type"], "image/webp");
  assert.equal(seen[0].bodyText, "hello");

  // 2. Multipart init
  const initResp = await handleRequest(
    new Request("https://app.example.com/gua/storage/20261226/big123456789.mp4?uploads", {
      method: "POST",
      headers: {
        "X-Gua-Token": BASE_ENV.GUA_APP_TOKEN,
        "Content-Type": "video/mp4",
      },
    }),
    {},
    BASE_ENV,
    { ...FIXED_DEPS, fetch: mockFetch }
  );
  assert.equal(initResp.status, 200);
  assert.match(await initResp.text(), /<UploadId>up_42<\/UploadId>/);
  assert.equal(seen[1].url, "https://demo-bucket.oss-cn-hangzhou.aliyuncs.com/gua/storage/20261226/big123456789.mp4?uploads");

  // 3. Multipart part upload (normalizes query order uploadId/partNumber -> partNumber&uploadId)
  const partResp = await handleRequest(
    new Request("https://app.example.com/gua/storage/20261226/big123456789.mp4?uploadId=up_42&partNumber=1", {
      method: "PUT",
      headers: {
        "X-Gua-Token": BASE_ENV.GUA_APP_TOKEN,
        "Content-Type": "application/octet-stream",
      },
      body: "chunk",
    }),
    {},
    BASE_ENV,
    { ...FIXED_DEPS, fetch: mockFetch }
  );
  assert.equal(partResp.status, 200);
  assert.equal(partResp.headers.get("ETag"), "\"etag-part-1\"");
  assert.equal(seen[2].url, "https://demo-bucket.oss-cn-hangzhou.aliyuncs.com/gua/storage/20261226/big123456789.mp4?partNumber=1&uploadId=up_42");
});

test("Storage read in proxy mode uses http:// Cache API key and passes Range 206 through", async () => {
  const proxyEnv = { ...BASE_ENV, GUA_STORAGE_READ_MODE: "proxy" };
  const store = new Map();
  let ossCalls = 0;

  const mockCache = {
    async get(key) {
      assert.ok(key.startsWith("http://"), "ESA Cache API requires http:// key");
      const saved = store.get(key);
      return saved ? saved.clone() : undefined;
    },
    async put(key, resp) {
      assert.ok(key.startsWith("http://"), "ESA Cache API requires http:// key");
      store.set(key, resp.clone());
    },
  };

  const mockFetch = async (url, init) => {
    ossCalls++;
    if (init.headers.get("Range")) {
      return new Response("0123", {
        status: 206,
        headers: {
          "Content-Type": "video/mp4",
          "Content-Range": "bytes 0-3/10",
          "Content-Length": "4",
          "Accept-Ranges": "bytes",
        },
      });
    }
    return new Response("image-bytes", {
      status: 200,
      headers: {
        "Content-Type": "image/webp",
        "Content-Length": "11",
      },
    });
  };

  const storagePath = "20261226/a1b2c3d4e5f6.webp";
  const exp = FIXED_NOW_SEC + 1800;
  const sig = await computeMediaSignature(BASE_ENV.GUA_APP_TOKEN, storagePath, exp);
  const mediaUrl = `https://app.example.com/gua/storage/${storagePath}?exp=${exp}&sig=${sig}`;

  // First GET -> MISS -> cached
  const first = await handleRequest(
    new Request(mediaUrl),
    {},
    proxyEnv,
    { ...FIXED_DEPS, fetch: mockFetch, cache: mockCache }
  );
  assert.equal(first.status, 200);
  assert.equal(first.headers.get("X-Gua-Cache"), "MISS");
  assert.equal(await first.text(), "image-bytes");
  assert.equal(ossCalls, 1);

  // Second GET with a different valid signature window -> HIT (0 OSS fetches!)
  const exp2 = FIXED_NOW_SEC + 3600;
  const sig2 = await computeMediaSignature(BASE_ENV.GUA_APP_TOKEN, storagePath, exp2);
  const second = await handleRequest(
    new Request(`https://app.example.com/gua/storage/${storagePath}?exp=${exp2}&sig=${sig2}`),
    {},
    proxyEnv,
    { ...FIXED_DEPS, fetch: mockFetch, cache: mockCache }
  );
  assert.equal(second.status, 200);
  assert.equal(second.headers.get("X-Gua-Cache"), "HIT");
  assert.equal(await second.text(), "image-bytes");
  assert.equal(ossCalls, 1);

  // Range GET -> bypasses cache and passes 206 through
  const ranged = await handleRequest(
    new Request(mediaUrl, { headers: { Range: "bytes=0-3" } }),
    {},
    proxyEnv,
    { ...FIXED_DEPS, fetch: mockFetch, cache: mockCache }
  );
  assert.equal(ranged.status, 206);
  assert.equal(ranged.headers.get("Content-Range"), "bytes 0-3/10");
  assert.equal(await ranged.text(), "0123");
  assert.equal(ossCalls, 2);
});

test("Optional EdgeKV overrides non-sensitive config and falls back safely on error", async () => {
  class MockEdgeKV {
    constructor({ namespace }) {
      this.namespace = namespace;
    }
    async get(key) {
      if (this.namespace === "gua-cfg" && key === "runtime_config") {
        return {
          livePlayDomain: "play-kv.example.com",
          features: { artc: false },
        };
      }
      throw new Error("kv boom");
    }
  }

  const kvEnv = { ...BASE_ENV, GUA_EDGE_KV_NAMESPACE: "gua-cfg" };
  const headers = {
    "Content-Type": "application/json",
    "X-Gua-Token": BASE_ENV.GUA_APP_TOKEN,
  };

  // EdgeKV disabled ARTC dynamically
  const artcResp = await handleRequest(
    new Request("https://app.example.com/gua/api/artc/token", {
      method: "POST",
      headers,
      body: JSON.stringify({ channelId: "room1", userId: "u1" }),
    }),
    {},
    kvEnv,
    { ...FIXED_DEPS, EdgeKV: MockEdgeKV }
  );
  assert.equal(artcResp.status, 503);

  // EdgeKV overrode playDomain dynamically
  const playResp = await handleRequest(
    new Request("https://app.example.com/gua/api/live/play", {
      method: "POST",
      headers,
      body: JSON.stringify({ streamName: "u1" }),
    }),
    {},
    kvEnv,
    { ...FIXED_DEPS, EdgeKV: MockEdgeKV }
  );
  assert.equal(playResp.status, 200);
  const playBody = await playResp.json();
  assert.ok(playBody.playUrl.startsWith("artc://play-kv.example.com/gua/u1?auth_key="));

  // Broken EdgeKV falls back gracefully to env
  const fallbackResp = await handleRequest(
    new Request("https://app.example.com/gua/api/live/play", {
      method: "POST",
      headers,
      body: JSON.stringify({ streamName: "u1" }),
    }),
    {},
    { ...BASE_ENV, GUA_EDGE_KV_NAMESPACE: "broken-ns" },
    { ...FIXED_DEPS, EdgeKV: MockEdgeKV }
  );
  assert.equal(fallbackResp.status, 200);
  const fallbackBody = await fallbackResp.json();
  assert.ok(fallbackBody.playUrl.startsWith("artc://play.example.com/gua/u1?auth_key="));
});

test("Root-domain mount (GUA_BASE_PATH='/') maps default OSS key prefix to storage/ for 1:1 bypass alignment", async () => {
  const rootEnv = { ...BASE_ENV, GUA_BASE_PATH: "/" };
  delete rootEnv.GUA_OSS_KEY_PREFIX;

  let capturedUrl = "";
  const mockFetch = async (url) => {
    capturedUrl = url;
    return new Response(null, { status: 200, headers: { ETag: '"root"' } });
  };

  const resp = await handleRequest(
    new Request("https://gua-api.example.com/storage/20261226/a1b2c3d4e5f6.png", {
      method: "PUT",
      headers: {
        "X-Gua-Token": BASE_ENV.GUA_APP_TOKEN,
        "Content-Type": "image/png",
      },
      body: "png",
    }),
    {},
    rootEnv,
    { ...FIXED_DEPS, fetch: mockFetch }
  );
  assert.equal(resp.status, 200);
  assert.equal(
    capturedUrl,
    "https://demo-bucket.oss-cn-hangzhou.aliyuncs.com/storage/20261226/a1b2c3d4e5f6.png"
  );
});

test("Storage write sets Content-Length: 0 on empty POST ?uploads, omits it on DELETE, and handles 204 with non-null stream", async () => {
  const calls = [];
  const mockFetch = async (url, init) => {
    const headers = new Headers(init.headers);
    calls.push({ method: init.method, url, headers });
    if (init.method === "DELETE") {
      // Simulate an edge runtime returning a non-null empty ReadableStream on 204
      return {
        status: 204,
        headers: new Headers({ "x-oss-request-id": "req-204" }),
        body: new ReadableStream({ start(c) { c.close(); } }),
      };
    }
    return new Response("<InitiateMultipartUploadResult><UploadId>UP9</UploadId></InitiateMultipartUploadResult>", {
      status: 200,
      headers: { "Content-Type": "application/xml" },
    });
  };

  const initResp = await handleRequest(
    new Request("https://app.example.com/gua/storage/20261226/a1b2c3d4e5f6.bin?uploads", {
      method: "POST",
      headers: {
        "X-Gua-Token": BASE_ENV.GUA_APP_TOKEN,
        "Content-Type": "application/octet-stream",
      },
    }),
    {},
    BASE_ENV,
    { ...FIXED_DEPS, fetch: mockFetch }
  );
  assert.equal(initResp.status, 200);
  assert.equal(calls[0].headers.get("Content-Length"), "0");

  const abortResp = await handleRequest(
    new Request("https://app.example.com/gua/storage/20261226/a1b2c3d4e5f6.bin?uploadId=UP9", {
      method: "DELETE",
      headers: {
        "X-Gua-Token": BASE_ENV.GUA_APP_TOKEN,
        "Content-Length": "123",
      },
    }),
    {},
    BASE_ENV,
    { ...FIXED_DEPS, fetch: mockFetch }
  );
  assert.equal(abortResp.status, 204);
  assert.equal(abortResp.body, null);
  assert.equal(calls[1].headers.get("Content-Length"), null);
});

test("Storage read in proxy mode uses context.waitUntil, handles 304 null-body, and returns no-store for 4xx/5xx", async () => {
  const proxyEnv = { ...BASE_ENV, GUA_STORAGE_READ_MODE: "proxy" };
  const storagePath = "20261226/a1b2c3d4e5f6.webp";
  const exp = FIXED_NOW_SEC + 1800;
  const sig = await computeMediaSignature(BASE_ENV.GUA_APP_TOKEN, storagePath, exp);
  const mediaUrl = `https://app.example.com/gua/storage/${storagePath}?exp=${exp}&sig=${sig}`;

  // 1. waitUntil schedules edgeCache.put without blocking response return
  let cachePutFinished = false;
  const waitUntilTasks = [];
  const deferredCache = {
    async get() { return null; },
    async put(_key, resp) {
      await resp.arrayBuffer();
      await new Promise((r) => setTimeout(r, 20));
      cachePutFinished = true;
    },
  };
  const okResp = await handleRequest(
    new Request(mediaUrl),
    { waitUntil(p) { waitUntilTasks.push(p); } },
    proxyEnv,
    {
      ...FIXED_DEPS,
      cache: deferredCache,
      fetch: async () => new Response("hello-edge", {
        status: 200,
        headers: { "Content-Type": "image/webp", "Content-Length": "10" },
      }),
    }
  );
  assert.equal(okResp.status, 200);
  assert.equal(waitUntilTasks.length, 1);
  assert.equal(cachePutFinished, false);
  assert.equal(await okResp.text(), "hello-edge");
  await Promise.all(waitUntilTasks);
  assert.equal(cachePutFinished, true);

  // 2. Upstream 304 with non-null empty stream does not throw TypeError
  const notModified = await handleRequest(
    new Request(mediaUrl, { headers: { "If-None-Match": '"etag1"' } }),
    {},
    proxyEnv,
    {
      ...FIXED_DEPS,
      cache: { async get() { return null; }, async put() {} },
      fetch: async () => ({
        status: 304,
        headers: new Headers({ ETag: '"etag1"' }),
        body: new ReadableStream({ start(c) { c.close(); } }),
      }),
    }
  );
  assert.equal(notModified.status, 304);
  assert.equal(notModified.body, null);

  // 3. Upstream 404 returns Cache-Control: no-store
  const notFound = await handleRequest(
    new Request(mediaUrl),
    {},
    proxyEnv,
    {
      ...FIXED_DEPS,
      cache: { async get() { return null; }, async put() {} },
      fetch: async () => new Response("<Error><Code>NoSuchKey</Code></Error>", {
        status: 404,
        headers: { "Content-Type": "application/xml" },
      }),
    }
  );
  assert.equal(notFound.status, 404);
  assert.equal(notFound.headers.get("Cache-Control"), "no-store");
});

