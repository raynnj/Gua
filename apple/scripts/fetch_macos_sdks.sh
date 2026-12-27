#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$IOS_DIR/.." && pwd)"
GEN_DIR="$IOS_DIR/Generated"
MAC_FW_DIR="$GEN_DIR/MacFrameworks"
MAC_RES_DIR="$GEN_DIR/MacResources"

mkdir -p "$MAC_FW_DIR" "$MAC_RES_DIR"

# 修复上游 Git 仓库中将 macOS Framework 符号链接拍扁为重复目录/文件的问题，
# 恢复 Apple 标准 versioned framework 结构（Versions/Current -> A 及顶层符号链接），
# 确保 Xcode 嵌入与 codesign 校验完全通过且消除重复二进制体积。
normalize_macos_framework() {
  local fw="$1"
  if [ ! -d "$fw/Versions/A" ]; then
    return
  fi

  # 先递归规范化内嵌子 Framework（如 AliRTCSdk.framework/Versions/A/Frameworks/openhevc.framework）
  if [ -d "$fw/Versions/A/Frameworks" ]; then
    for nested in "$fw/Versions/A/Frameworks"/*.framework; do
      [ -d "$nested" ] || continue
      normalize_macos_framework "$nested"
    done
  fi

  # 重建 Versions/Current -> A
  rm -rf "$fw/Versions/Current"
  ln -s "A" "$fw/Versions/Current"

  # 清理顶层拍扁产物，并为 Versions/A 下的每一项重建相对符号链接
  local item name
  for item in "$fw"/*; do
    name="$(basename "$item")"
    if [ "$name" = "Versions" ]; then
      continue
    fi
    rm -rf "$item"
  done
  for item in "$fw/Versions/A"/*; do
    [ -e "$item" ] || continue
    name="$(basename "$item")"
    ln -s "Versions/Current/$name" "$fw/$name"
  done
}

TMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TMP_DIR"' EXIT

# 1. 拉取官方阿里云 ARTC macOS Framework（AliRTCSdk.framework，固定 commit SHA 确保构建可复现）
ARTC_DEMO_COMMIT="1816981667a959bc01135e6ab6e037b8c3469dbb"
if [ ! -f "$MAC_FW_DIR/AliRTCSdk.framework/Versions/A/AliRTCSdk" ]; then
  echo "Fetching macOS AliRTCSdk.framework from MediaBox-Demos/amdemos-artc@${ARTC_DEMO_COMMIT}..."
  rm -rf "$MAC_FW_DIR/AliRTCSdk.framework"
  git init "$TMP_DIR/artc"
  (
    cd "$TMP_DIR/artc"
    git remote add origin https://github.com/MediaBox-Demos/amdemos-artc.git
    git sparse-checkout set Mac/ARTCExample/AliRTCSdk.framework
    git fetch --depth=1 --filter=blob:none origin "$ARTC_DEMO_COMMIT"
    git checkout --detach FETCH_HEAD
  )
  STAGE_FW="$TMP_DIR/AliRTCSdk.framework"
  cp -R "$TMP_DIR/artc/Mac/ARTCExample/AliRTCSdk.framework" "$STAGE_FW"
  normalize_macos_framework "$STAGE_FW"
  if [ ! -f "$STAGE_FW/Versions/A/AliRTCSdk" ]; then
    echo "ERROR: AliRTCSdk.framework binary missing after extraction" >&2
    exit 1
  fi
  mv "$STAGE_FW" "$MAC_FW_DIR/AliRTCSdk.framework"
  echo "Fetched macOS AliRTCSdk.framework"
else
  echo "macOS AliRTCSdk.framework already present"
  normalize_macos_framework "$MAC_FW_DIR/AliRTCSdk.framework"
fi

# 2. 准备 RTS 2.0 Web SDK（供 macOS 原生 WKWebView 离线拉取 artc:// 直播流）
RTS_JS_OUT="$MAC_RES_DIR/aliyun-rts-sdk.js"
RTS_SDK_VERSION="2.15.0"
MIN_RTS_JS_BYTES=50000

rts_js_size() {
  if [ -f "$1" ]; then
    wc -c < "$1" | tr -d '[:space:]'
  else
    echo 0
  fi
}

if [ "$(rts_js_size "$RTS_JS_OUT")" -lt "$MIN_RTS_JS_BYTES" ]; then
  rm -f "$RTS_JS_OUT"
  RTS_JS_STAGE="$TMP_DIR/aliyun-rts-sdk.js"
  echo "Downloading aliyun-rts-sdk.js v${RTS_SDK_VERSION} for macOS RTS player..."
  if ! curl -fsSL --retry 3 --retry-delay 2 \
    "https://g.alicdn.com/apsara-media-box/imp-web-rts-sdk/${RTS_SDK_VERSION}/aliyun-rts-sdk.js" \
    -o "$RTS_JS_STAGE"; then
    echo "Primary CDN failed, trying unpkg mirror for aliyun-rts-sdk@${RTS_SDK_VERSION}..."
    rm -f "$RTS_JS_STAGE"
    curl -fsSL --retry 3 --retry-delay 2 \
      "https://unpkg.com/aliyun-rts-sdk@${RTS_SDK_VERSION}/dist/aliyun-rts-sdk.js" \
      -o "$RTS_JS_STAGE"
  fi
  STAGE_RTS_SIZE="$(rts_js_size "$RTS_JS_STAGE")"
  if [ "$STAGE_RTS_SIZE" -lt "$MIN_RTS_JS_BYTES" ]; then
    echo "ERROR: downloaded aliyun-rts-sdk.js is too small (${STAGE_RTS_SIZE} bytes)" >&2
    exit 1
  fi
  mv "$RTS_JS_STAGE" "$RTS_JS_OUT"
fi

FINAL_RTS_SIZE="$(rts_js_size "$RTS_JS_OUT")"
if [ "$FINAL_RTS_SIZE" -lt "$MIN_RTS_JS_BYTES" ]; then
  echo "ERROR: aliyun-rts-sdk.js is missing or too small (${FINAL_RTS_SIZE} bytes)" >&2
  exit 1
fi
echo "Prepared aliyun-rts-sdk.js (${FINAL_RTS_SIZE} bytes)"
echo "Prepared macOS SDKs in apple/Generated/"
