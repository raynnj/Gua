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

# 1. 拉取官方阿里云 ARTC macOS Framework（AliRTCSdk.framework）
if [ ! -d "$MAC_FW_DIR/AliRTCSdk.framework" ]; then
  echo "Fetching macOS AliRTCSdk.framework from MediaBox-Demos/amdemos-artc..."
  TMP_CLONE="$(mktemp -d)"
  trap 'rm -rf "$TMP_CLONE"' EXIT
  git clone --depth=1 --filter=blob:none --sparse \
    https://github.com/MediaBox-Demos/amdemos-artc.git "$TMP_CLONE/artc"
  (
    cd "$TMP_CLONE/artc"
    git sparse-checkout set Mac/ARTCExample/AliRTCSdk.framework
  )
  cp -R "$TMP_CLONE/artc/Mac/ARTCExample/AliRTCSdk.framework" "$MAC_FW_DIR/AliRTCSdk.framework"
  echo "Fetched macOS AliRTCSdk.framework"
else
  echo "macOS AliRTCSdk.framework already present"
fi

normalize_macos_framework "$MAC_FW_DIR/AliRTCSdk.framework"

# 2. 准备 RTS 2.0 Web SDK（供 macOS 原生 WKWebView 离线拉取 artc:// 直播流）
RTS_JS_OUT="$MAC_RES_DIR/aliyun-rts-sdk.js"
if [ ! -s "$RTS_JS_OUT" ]; then
  LOCAL_NPM_JS="$REPO_ROOT/electron/renderer/node_modules/aliyun-rts-sdk/dist/aliyun-rts-sdk-without-polyfill.js"
  LOCAL_NPM_JS_ALT="$REPO_ROOT/electron/renderer/node_modules/aliyun-rts-sdk/dist/aliyun-rts-sdk.js"
  if [ -f "$LOCAL_NPM_JS" ]; then
    cp "$LOCAL_NPM_JS" "$RTS_JS_OUT"
  elif [ -f "$LOCAL_NPM_JS_ALT" ]; then
    cp "$LOCAL_NPM_JS_ALT" "$RTS_JS_OUT"
  else
    echo "Downloading aliyun-rts-sdk.js for macOS RTS player..."
    curl -fsSL "https://g.alicdn.com/apsara-media-box/imp-web-rts-sdk/2.2.10/aliyun-rts-sdk.js" -o "$RTS_JS_OUT" || true
  fi
  # 若离线环境未获取到脚本，仍写入空占位以便 XcodeGen 资源引用稳定，运行期自动回退在线脚本
  if [ ! -f "$RTS_JS_OUT" ]; then
    : > "$RTS_JS_OUT"
  fi
fi

echo "Prepared macOS SDKs in apple/Generated/"
