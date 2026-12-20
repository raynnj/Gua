#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"

cd "$IOS_DIR"

echo "[1/5] Syncing shared avatars and animated WebP emojis..."
bash scripts/sync_shared_assets.sh

echo "[2/5] Fetching macOS AliRTCSdk.framework and RTS SDK bundle..."
bash scripts/fetch_macos_sdks.sh

echo "[3/5] Generating build-time CloudConfig..."
bash scripts/generate_cloud_config.sh

echo "[4/5] Generating Gua.xcodeproj (iOS + macOS targets) via XcodeGen..."
if ! command -v xcodegen >/dev/null 2>&1; then
  echo "Error: xcodegen not found. Install with: brew install xcodegen" >&2
  exit 1
fi
xcodegen generate

echo "[5/5] Installing CocoaPods dependencies for iOS target..."
if ! command -v pod >/dev/null 2>&1; then
  echo "Error: CocoaPods (pod) not found. Install with: brew install cocoapods" >&2
  exit 1
fi
pod install

echo "Done! Open apple/Gua.xcworkspace in Xcode 26+ (schemes: 'Gua' for iOS, 'GuaMac' for macOS)."
