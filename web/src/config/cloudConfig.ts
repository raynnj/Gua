export type StorageProvider = 'aliyun' | 'r2' | 's3';

export interface CloudConfig {
  artcAppId: string;
  artcAppKey: string;
  livePushDomain: string;
  livePlayDomain: string;
  liveAppName: string;
  liveAuthKey: string;
  ossProvider: StorageProvider;
  ossEndpoint: string;
  ossSigningHost: string;
  ossRegion: string;
  ossBucket: string;
  ossAccessKeyId: string;
  ossAccessKeySecret: string;
  ossPublicBaseUrl: string;
}

function normalizeProvider(raw: string | undefined): StorageProvider {
  const v = (raw ?? '').trim().toLowerCase();
  if (v === 'r2') return 'r2';
  if (v === 's3') return 's3';
  return 'aliyun';
}

export function loadCloudConfig(): CloudConfig {
  const env = import.meta.env ?? {};
  return {
    artcAppId: (env.VITE_GUA_ARTC_APP_ID ?? '').trim(),
    artcAppKey: (env.VITE_GUA_ARTC_APP_KEY ?? '').trim(),
    livePushDomain: (env.VITE_GUA_LIVE_PUSH_DOMAIN ?? '').trim(),
    livePlayDomain: (env.VITE_GUA_LIVE_PLAY_DOMAIN ?? '').trim(),
    liveAppName: (env.VITE_GUA_LIVE_APP_NAME ?? '').trim() || 'gua',
    liveAuthKey: (env.VITE_GUA_LIVE_AUTH_KEY ?? '').trim(),
    ossProvider: normalizeProvider(env.VITE_GUA_OSS_PROVIDER),
    ossEndpoint: (env.VITE_GUA_OSS_ENDPOINT ?? '').trim(),
    ossSigningHost: (env.VITE_GUA_OSS_SIGNING_HOST ?? '').trim(),
    ossRegion: (env.VITE_GUA_OSS_REGION ?? '').trim() || 'auto',
    ossBucket: (env.VITE_GUA_OSS_BUCKET ?? '').trim(),
    ossAccessKeyId: (env.VITE_GUA_OSS_ACCESS_KEY_ID ?? '').trim(),
    ossAccessKeySecret: (env.VITE_GUA_OSS_ACCESS_KEY_SECRET ?? '').trim(),
    ossPublicBaseUrl: (env.VITE_GUA_OSS_PUBLIC_BASE_URL ?? '').trim(),
  };
}

export function isArtcConfigured(cfg: CloudConfig): boolean {
  return cfg.artcAppId.length > 0 && cfg.artcAppKey.length > 0;
}

export function isLiveConfigured(cfg: CloudConfig): boolean {
  return (
    cfg.livePushDomain.length > 0 &&
    cfg.livePlayDomain.length > 0 &&
    cfg.liveAuthKey.length > 0
  );
}

export function isOssConfigured(cfg: CloudConfig): boolean {
  return (
    cfg.ossEndpoint.length > 0 &&
    cfg.ossBucket.length > 0 &&
    cfg.ossAccessKeyId.length > 0 &&
    cfg.ossAccessKeySecret.length > 0
  );
}
