#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$IOS_DIR/.." && pwd)"
SHARED_DIR="$REPO_ROOT/shared"

AVATAR_SRC="$SHARED_DIR/avatars"
EMOJI_SRC="$SHARED_DIR/emojis"
GAMES_SRC="$SHARED_DIR/games"

GEN_DIR="$IOS_DIR/Generated"
XCASSETS_DIR="$GEN_DIR/SharedAssets.xcassets"
EMOJIS_OUT="$GEN_DIR/Emojis"
SHARED_WEB_OUT="$GEN_DIR/SharedWeb"

rm -rf "$XCASSETS_DIR" "$EMOJIS_OUT" "$SHARED_WEB_OUT"
mkdir -p "$XCASSETS_DIR" "$EMOJIS_OUT" "$SHARED_WEB_OUT/avatars" "$SHARED_WEB_OUT/games"

cat > "$XCASSETS_DIR/Contents.json" <<'EOF'
{
  "info" : {
    "author" : "xcode",
    "version" : 1
  }
}
EOF

avatar_count=0
for svg in "$AVATAR_SRC"/avatar_*.svg; do
  [ -f "$svg" ] || continue
  base="$(basename "$svg" .svg)"
  imageset="$XCASSETS_DIR/${base}.imageset"
  mkdir -p "$imageset"
  cp "$svg" "$imageset/${base}.svg"
  cp "$svg" "$SHARED_WEB_OUT/avatars/${base}.svg"
  cat > "$imageset/Contents.json" <<EOF
{
  "images" : [
    {
      "filename" : "${base}.svg",
      "idiom" : "universal"
    }
  ],
  "info" : {
    "author" : "xcode",
    "version" : 1
  },
  "properties" : {
    "preserves-vector-representation" : true,
    "template-rendering-intent" : "original"
  }
}
EOF
  avatar_count=$((avatar_count + 1))
done

emoji_count=0
for webp in "$EMOJI_SRC"/*.webp; do
  [ -f "$webp" ] || continue
  cp "$webp" "$EMOJIS_OUT/"
  emoji_count=$((emoji_count + 1))
done

if [ ! -f "$GAMES_SRC/manifest.json" ] || [ ! -f "$GAMES_SRC/sdk/gua-game-sdk.js" ]; then
  echo "ERROR: Missing mini-game manifest or SDK in ${GAMES_SRC}" >&2
  exit 1
fi
cp -R "$GAMES_SRC/." "$SHARED_WEB_OUT/games/"
rm -rf "$SHARED_WEB_OUT/games/test" "$SHARED_WEB_OUT/games/dev-sandbox.html"

EXPECTED_AVATARS=36
EXPECTED_EMOJIS=68
if [ "$avatar_count" -ne "$EXPECTED_AVATARS" ]; then
  echo "ERROR: Expected ${EXPECTED_AVATARS} vector avatars in ${AVATAR_SRC}, found ${avatar_count}" >&2
  exit 1
fi
if [ "$emoji_count" -ne "$EXPECTED_EMOJIS" ]; then
  echo "ERROR: Expected ${EXPECTED_EMOJIS} animated WebP emojis in ${EMOJI_SRC}, found ${emoji_count}" >&2
  exit 1
fi

echo "Synced ${avatar_count} vector avatars, ${emoji_count} animated WebP emojis, and mini-games into apple/Generated/"
