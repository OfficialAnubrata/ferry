#!/usr/bin/env bash
# Builds the Linux release bundle inside an Ubuntu 22.04 container (glibc 2.35)
# so it runs on older distros too, not just on the machine that built it.
#
# Output: build/linux-compat/bundle
#
# Usage: linux/packaging/build.sh
#   FLUTTER_ROOT  Flutter SDK on the host (default: the one `flutter` resolves to,
#                 else ~/development/flutter)
#   PUB_CACHE     host pub cache (default: ~/.pub-cache)
set -euo pipefail

APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
PACKAGING_DIR="$APP_DIR/linux/packaging"
OUT_DIR="$APP_DIR/build/linux-compat/bundle"
IMAGE="ferry-linux-build:ubuntu22.04"

if [[ -z "${FLUTTER_ROOT:-}" ]]; then
  if command -v flutter >/dev/null; then
    FLUTTER_ROOT="$(cd "$(dirname "$(readlink -f "$(command -v flutter)")")/.." && pwd)"
  else
    FLUTTER_ROOT="$HOME/development/flutter"
  fi
fi
PUB_CACHE="${PUB_CACHE:-$HOME/.pub-cache}"

[[ -x "$FLUTTER_ROOT/bin/flutter" ]] || { echo "Flutter SDK not found at $FLUTTER_ROOT (set FLUTTER_ROOT)" >&2; exit 1; }
mkdir -p "$PUB_CACHE"

echo "==> Building image $IMAGE"
docker build -t "$IMAGE" "$PACKAGING_DIR"

rm -rf "$OUT_DIR"
mkdir -p "$OUT_DIR"

# The SDK and pub cache are mounted at their host paths and the container runs
# as the host user, so files it writes there keep the right owner. The project
# is mounted read-only and copied, so the host's own build/ and .dart_tool/ are
# never touched.
echo "==> Building the Linux release in the container"
docker run --rm \
  --user "$(id -u):$(id -g)" \
  -e HOME=/tmp/home \
  -e PUB_CACHE="$PUB_CACHE" \
  -e PATH="$FLUTTER_ROOT/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin" \
  -v "$FLUTTER_ROOT:$FLUTTER_ROOT" \
  -v "$PUB_CACHE:$PUB_CACHE" \
  -v "$APP_DIR:/src:ro" \
  -v "$OUT_DIR:/out" \
  "$IMAGE" \
  bash -euo pipefail -c '
    mkdir -p /tmp/home /tmp/work
    tar -C /src \
      --exclude=./build --exclude=./dist --exclude=./.dart_tool --exclude=./.git \
      --exclude=./android --exclude=./ios --exclude=./macos --exclude=./windows \
      -cf - . | tar -C /tmp/work -xf -
    cd /tmp/work
    flutter --disable-analytics >/dev/null 2>&1 || true
    flutter pub get
    flutter build linux --release
    cp -a build/linux/x64/release/bundle/. /out/
  '

echo "==> Bundle ready: $OUT_DIR"
