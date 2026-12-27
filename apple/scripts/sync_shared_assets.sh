#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
IOS_DIR="$(cd "$SCRIPT_DIR/.." && pwd)"
REPO_ROOT="$(cd "$IOS_DIR/.." && pwd)"
SHARED_DIR="$REPO_ROOT/shared"

AVATAR_SRC="$SHARED_DIR/avatars"
EMOJI_SRC="$SHARED_DIR/emojis"

GEN_DIR="$IOS_DIR/Generated"
XCASSETS_DIR="$GEN_DIR/SharedAssets.xcassets"
EMOJIS_OUT="$GEN_DIR/Emojis"

rm -rf "$XCASSETS_DIR" "$EMOJIS_OUT"
mkdir -p "$XCASSETS_DIR" "$EMOJIS_OUT"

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

echo "Synced ${avatar_count} vector avatars and ${emoji_count} animated WebP emojis into apple/Generated/"
