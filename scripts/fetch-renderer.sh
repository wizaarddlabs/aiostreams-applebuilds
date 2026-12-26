#!/usr/bin/env bash
# Puts AIOStreams' renderer, the release pins.env names, in build/Renderer.xcframework, which the iOS app
# draws its page with. RENDERER_LIBS names a folder with a Renderer.xcframework to take instead, such as the
# renderer's own target/apple.
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
out="$here/build/Renderer.xcframework"
mkdir -p "$here/build"

if [ -n "${RENDERER_LIBS:-}" ]; then
  rm -rf "$out"
  cp -R "$RENDERER_LIBS/Renderer.xcframework" "$out"
  echo "renderer from $RENDERER_LIBS -> $out"
  exit 0
fi

pin="$here/pins.env"
url="https://github.com/AIOStreams/renderer/releases/download/$(sed -n 's/^RENDERER_RELEASE=//p' "$pin")/renderer-apple.zip"
sha=$(sed -n 's/^RENDERER_SHA256=//p' "$pin")
stamp="$here/build/renderer.sha256"
if [ -d "$out" ] && [ "$(cat "$stamp" 2>/dev/null)" = "$sha" ]; then
  echo "renderer $url already in $out"
  exit 0
fi

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
curl -fsSL --retry 4 -o "$work/renderer.zip" "$url"
got=$(shasum -a 256 "$work/renderer.zip" | cut -d' ' -f1)
if [ "$got" != "$sha" ]; then
  echo "error: $url hashes to $got, not the pinned $sha" >&2
  exit 1
fi
(cd "$work" && unzip -q renderer.zip)
rm -rf "$out"
mv "$work/Renderer.xcframework" "$out"
echo "$sha" > "$stamp"
echo "renderer $url -> $out"
