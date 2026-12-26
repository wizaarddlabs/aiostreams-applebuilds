#!/usr/bin/env bash
# Fetches AIOStreams' renderer, which shows the page (App/Web/RendererPage.swift): Renderer.xcframework from the renderer's
# release (renderer-apple.zip), checked against the hash pinned with it, into build/Renderer.xcframework,
# which project.yml embeds. The renderer's own build takes a Mac with Xcode and Rust nightly
# (github.com/AIOStreams/renderer, scripts/apple.sh), so the app takes the released one.
#
#   bash scripts/fetch-renderer.sh            # the release both apps share (pins.env, in the repository's root)
#   # another one, checked against its own SHA256SUMS:
#   RENDERER_REPO=mickey2266/renderer RENDERER_VERSION=tv-0.6.0-10 bash scripts/fetch-renderer.sh
set -euo pipefail

here="$(cd "$(dirname "$0")/.." && pwd)"
repo="${RENDERER_REPO:-AIOStreams/renderer}"
version="${RENDERER_VERSION:-$(sed -n 's/^RENDERER_RELEASE=//p' "$here/../pins.env")}"
base="https://github.com/$repo/releases/download/$version"
out="$here/build"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

curl -fsSL --retry 3 -o "$work/renderer-apple.zip" "$base/renderer-apple.zip"
if [ -z "${RENDERER_REPO:-}${RENDERER_VERSION:-}" ]; then
  expected="$(sed -n 's/^RENDERER_SHA256=//p' "$here/../pins.env")"
else
  curl -fsSL --retry 3 -o "$work/SHA256SUMS" "$base/SHA256SUMS"
  expected="$(grep -E '[ *]renderer-apple\.zip$' "$work/SHA256SUMS" | awk '{print $1}')"
fi
[ -n "$expected" ] || { echo "No hash for renderer-apple.zip of $version" >&2; exit 1; }
actual="$(shasum -a 256 "$work/renderer-apple.zip" | awk '{print $1}')"
[ "$expected" = "$actual" ] || { echo "renderer-apple.zip of $version is $actual, not $expected" >&2; exit 1; }

unzip -q "$work/renderer-apple.zip" -d "$work/zip"
found="$(find "$work/zip" -maxdepth 3 -type d -name Renderer.xcframework | head -1)"
[ -n "$found" ] || { echo "No Renderer.xcframework in renderer-apple.zip of $version" >&2; exit 1; }
mkdir -p "$out"
rm -rf "$out/Renderer.xcframework"
cp -R "$found" "$out/Renderer.xcframework"
# Its licences, in the apps' list shape, which the app adds to its own (AppAnswers.licenses).
licences="$(find "$work/zip" -maxdepth 3 -name licenses.json | head -1)"
[ -z "$licences" ] || cp "$licences" "$out/renderer-licenses.json"
echo "Renderer $version: $out/Renderer.xcframework"
