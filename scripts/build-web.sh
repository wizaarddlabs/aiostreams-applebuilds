#!/usr/bin/env bash
# Builds the AIOStreams web app's standalone bundle with the iOS host patch and copies it into
# AIOStreams/Resources/web, where the app's renderer draws it from.
#
#   scripts/build-web.sh              # the pinned commit (pins.env)
#   AIOSTREAMS_REF=main scripts/build-web.sh
#
# Needs git, Node 24 and pnpm 11 (corepack enable).
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
ref="${AIOSTREAMS_REF:-$(sed -n 's/^WEB_COMMIT=//p' "$here/pins.env")}"
src="$here/build/aiostreams"
out="$here/AIOStreams/Resources/web"

if [ ! -d "$src/.git" ]; then
  git clone --filter=blob:none https://github.com/Viren070/AIOStreams "$src"
fi
git -C "$src" fetch --depth 1 origin "$ref"
git -C "$src" checkout --force FETCH_HEAD
git -C "$src" clean -fdq packages/web/src
git -C "$src" apply --3way "$here/web/ios-host.patch"

(
  cd "$src"
  pnpm install --frozen-lockfile --filter "@aiostreams/web..."
  # Without the WebGPU player and WebAssembly, which the renderer doesn't have, as upstream's Apple app builds it.
  LEAVE_OUT=webgpu-player,wasm pnpm -F @aiostreams/web build:standalone
)

# The build doesn't type-check, so a patch that merges into code declaring a name twice still
# builds, into a bundle that fails to parse and leaves the app on its logo. Every script must parse.
for js in $(find "$src/packages/web/dist-standalone" -name '*.js'); do
  node --check "$js" 2>/dev/null || node --input-type=module --check < "$js" 2>/dev/null || {
    echo "error: $js doesn't parse:" >&2
    node --input-type=module --check < "$js" 2>&1 | head -5 >&2
    exit 1
  }
done

rm -rf "$out"
mkdir -p "$out"
cp -R "$src/packages/web/dist-standalone/." "$out/"
echo "web app $(git -C "$src" rev-parse --short HEAD) -> $out"
