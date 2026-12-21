#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
LOCAL_CONFIG="$IOS_DIR/Config/LocalSecrets.xcconfig"
OUT_DIR="$IOS_DIR/Generated"
OUT_FILE="$OUT_DIR/CloudConfig.generated.swift"

mkdir -p "$OUT_DIR"

# 从本地未追踪配置加载（若存在），同名环境变量优先覆盖（供 CI Secrets 使用）
read_from_file() {
  local key="$1"
  if [ ! -f "$LOCAL_CONFIG" ]; then
    return
  fi
  local line
  line="$(grep -E "^[[:space:]]*${key}[[:space:]]*=" "$LOCAL_CONFIG" | tail -n 1 || true)"
  if [ -z "$line" ]; then
    return
  fi
  local val="${line#*=}"
  # 去除首尾空白
  val="$(printf '%s' "$val" | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')"
  # 兼容 xcconfig 中用 $() 转义 // 的写法
  val="${val//\$()/}"
  printf '%s' "$val"
}

resolve_val() {
  local key="$1"
  local fallback="${2:-}"
  local env_val="${!key:-}"
  if [ -n "$env_val" ]; then
    printf '%s' "$env_val"
    return
  fi
  local file_val
  file_val="$(read_from_file "$key")"
  if [ -n "$file_val" ]; then
    printf '%s' "$file_val"
    return
  fi
  printf '%s' "$fallback"
}

swift_escape() {
  local s="$1"
  s="${s//$'\r'/}"
  s="${s//$'\n'/}"
  s="${s//\\/\\\\}"
  s="${s//\"/\\\"}"
  printf '%s' "$s"
}

ARTC_APP_ID="$(swift_escape "$(resolve_val GUA_ARTC_APP_ID)")"
ARTC_APP_KEY="$(swift_escape "$(resolve_val GUA_ARTC_APP_KEY)")"
LIVE_PUSH_DOMAIN="$(swift_escape "$(resolve_val GUA_LIVE_PUSH_DOMAIN)")"
LIVE_PLAY_DOMAIN="$(swift_escape "$(resolve_val GUA_LIVE_PLAY_DOMAIN)")"
LIVE_APP_NAME="$(swift_escape "$(resolve_val GUA_LIVE_APP_NAME gua)")"
LIVE_AUTH_KEY="$(swift_escape "$(resolve_val GUA_LIVE_AUTH_KEY)")"
OSS_ENDPOINT="$(swift_escape "$(resolve_val GUA_OSS_ENDPOINT)")"
OSS_BUCKET="$(swift_escape "$(resolve_val GUA_OSS_BUCKET)")"
OSS_ACCESS_KEY_ID="$(swift_escape "$(resolve_val GUA_OSS_ACCESS_KEY_ID)")"
OSS_ACCESS_KEY_SECRET="$(swift_escape "$(resolve_val GUA_OSS_ACCESS_KEY_SECRET)")"
OSS_PUBLIC_BASE_URL="$(swift_escape "$(resolve_val GUA_OSS_PUBLIC_BASE_URL)")"

cat > "$OUT_FILE" <<EOF
// Auto-generated at build time by apple/scripts/generate_cloud_config.sh. DO NOT COMMIT.
import GuaCore

enum GeneratedCloudConfig {
    static let current = CloudConfig(
        artcAppId: "${ARTC_APP_ID}",
        artcAppKey: "${ARTC_APP_KEY}",
        livePushDomain: "${LIVE_PUSH_DOMAIN}",
        livePlayDomain: "${LIVE_PLAY_DOMAIN}",
        liveAppName: "${LIVE_APP_NAME}",
        liveAuthKey: "${LIVE_AUTH_KEY}",
        ossEndpoint: "${OSS_ENDPOINT}",
        ossBucket: "${OSS_BUCKET}",
        ossAccessKeyId: "${OSS_ACCESS_KEY_ID}",
        ossAccessKeySecret: "${OSS_ACCESS_KEY_SECRET}",
        ossPublicBaseUrl: "${OSS_PUBLIC_BASE_URL}"
    )
}
EOF

echo "Generated apple/Generated/CloudConfig.generated.swift"
