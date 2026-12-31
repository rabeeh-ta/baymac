#!/usr/bin/env bash
# Builds cloudflared for Android from Cloudflare's source. Their Linux build can't look up names on
# a phone; built with the NDK, it uses Android's own resolver. Needs git, Go and the Android NDK.
set -euo pipefail
version=2026.12.2
commit=73fc76dfd2d2af8e9714d0b31fbb81b95e4f40df
here="$(cd "$(dirname "$0")" && pwd)"
out="$here/app/src/main/jniLibs/arm64-v8a/libcloudflared.so"
if [[ -f "$out" && -f "$out.version" && "$(cat "$out.version")" == "$commit" ]]; then echo "cloudflared $version is already built."; exit 0; fi
sdk="${ANDROID_HOME:-$HOME/Library/Android/sdk}"
ndk="${ANDROID_NDK_HOME:-$(ls -d "$sdk"/ndk/* | sort -V | tail -1)}"
clang="$(ls "$ndk"/toolchains/llvm/prebuilt/*/bin/aarch64-linux-android30-clang)"
source="${CLOUDFLARED_SOURCE:-$here/build/cloudflared}"
[[ -d "$source" ]] || git clone -q --depth 1 --branch "$version" https://github.com/cloudflare/cloudflared.git "$source"
[[ "$(git -C "$source" rev-parse HEAD)" == "$commit" ]] || { echo "cloudflared $version isn't the expected commit."; exit 1; }
mkdir -p "$(dirname "$out")"
cd "$source"
GOOS=android GOARCH=arm64 CGO_ENABLED=1 CC="$clang" "${GO:-go}" build -mod=readonly -trimpath \
  -ldflags "-s -w -X main.Version=$version" -o "$out" ./cmd/cloudflared
echo "$commit" > "$out.version"
ls -lh "$out"
