/**
 * 运行时配置解析：
 * - 敏感密钥统一从 ESA 加密函数变量（fetch 第 3 参数 env）读取；
 * - 可选支持 EdgeKV 覆盖非敏感动态配置（未配置 GUA_EDGE_KV_NAMESPACE 时零 KV 依赖直接运行）。
 */

const KV_TIMEOUT_MS = 800;

function trimStr(value, fallback = "") {
  if (typeof value !== "string") return fallback;
  const trimmed = value.trim();
  return trimmed.length > 0 ? trimmed : fallback;
}

export function normalizeBasePath(raw) {
  const trimmed = trimStr(raw, "");
  if (!trimmed || trimmed === "/") return "";
  const withLeading = trimmed.startsWith("/") ? trimmed : `/${trimmed}`;
  return withLeading.replace(/\/+$/, "");
}

export function normalizeKeyPrefix(raw, basePath) {
  const explicit = trimStr(raw, "");
  const chosen = explicit || (basePath ? `${basePath.replace(/^\/+/, "")}/storage/` : "storage/");
  const cleaned = chosen.replace(/^\/+/, "").replace(/\/+$/, "");
  return cleaned ? `${cleaned}/` : "";
}

async function readOptionalEdgeKvConfig(namespace, key, EdgeKVClass) {
  if (!namespace || typeof EdgeKVClass !== "function") {
    return null;
  }
  let timer = null;
  try {
    const kv = new EdgeKVClass({ namespace });
    const timeoutPromise = new Promise((resolve) => {
      timer = setTimeout(() => resolve(null), KV_TIMEOUT_MS);
    });
    const value = await Promise.race([
      kv.get(key, { type: "json" }),
      timeoutPromise,
    ]);
    return value && typeof value === "object" ? value : null;
  } catch (err) {
    console.warn("[gua-edge] EdgeKV read failed:", err?.message ?? String(err));
    return null;
  } finally {
    if (timer !== null) {
      clearTimeout(timer);
    }
  }
}

/**
 * 解析当前请求的运行配置。
 * 注意：ESA 函数变量采用惰性读取，仅显式访问已声明的 env 属性。
 */
export async function resolveRuntimeConfig(env, options = {}) {
  const e = env && typeof env === "object" ? env : {};
  const EdgeKVClass = options.EdgeKV ?? globalThis.EdgeKV;

  const basePath = normalizeBasePath(
    e.GUA_BASE_PATH !== undefined ? e.GUA_BASE_PATH : "/gua"
  );
  const kvNamespace = trimStr(e.GUA_EDGE_KV_NAMESPACE, "");
  const kvConfigKey = trimStr(e.GUA_EDGE_KV_CONFIG_KEY, "runtime_config");
  const kvOverride = await readOptionalEdgeKvConfig(kvNamespace, kvConfigKey, EdgeKVClass);

  const features = kvOverride?.features && typeof kvOverride.features === "object"
    ? kvOverride.features
    : {};

  const readModeRaw = trimStr(
    kvOverride?.storageReadMode ?? e.GUA_STORAGE_READ_MODE,
    "bypass"
  ).toLowerCase();
  const storageReadMode = readModeRaw === "proxy" ? "proxy" : "bypass";

  const config = {
    appToken: trimStr(e.GUA_APP_TOKEN),
    basePath,
    artcAppId: trimStr(e.GUA_ARTC_APP_ID),
    artcAppKey: trimStr(e.GUA_ARTC_APP_KEY),
    livePushDomain: trimStr(kvOverride?.livePushDomain ?? e.GUA_LIVE_PUSH_DOMAIN),
    livePlayDomain: trimStr(kvOverride?.livePlayDomain ?? e.GUA_LIVE_PLAY_DOMAIN),
    liveAppName: trimStr(kvOverride?.liveAppName ?? e.GUA_LIVE_APP_NAME, "gua"),
    liveAuthKey: trimStr(e.GUA_LIVE_AUTH_KEY),
    ossEndpoint: trimStr(kvOverride?.ossEndpoint ?? e.GUA_OSS_ENDPOINT),
    ossBucket: trimStr(kvOverride?.ossBucket ?? e.GUA_OSS_BUCKET),
    ossAccessKeyId: trimStr(e.GUA_OSS_ACCESS_KEY_ID),
    ossAccessKeySecret: trimStr(e.GUA_OSS_ACCESS_KEY_SECRET),
    ossKeyPrefix: normalizeKeyPrefix(
      kvOverride?.ossKeyPrefix ?? e.GUA_OSS_KEY_PREFIX,
      basePath
    ),
    storageReadMode,
    features: {
      artc: features.artc !== false,
      live: features.live !== false,
      oss: features.oss !== false,
    },
  };

  return {
    ...config,
    isArtcEnabled: Boolean(config.features.artc && config.artcAppId && config.artcAppKey),
    isLiveEnabled: Boolean(
      config.features.live &&
      config.livePushDomain &&
      config.livePlayDomain &&
      config.liveAuthKey
    ),
    isOssEnabled: Boolean(
      config.features.oss &&
      config.ossEndpoint &&
      config.ossBucket &&
      config.ossAccessKeyId &&
      config.ossAccessKeySecret
    ),
  };
}
