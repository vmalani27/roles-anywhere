#!/usr/bin/env bash
set -euo pipefail

# Builds aws_signing_helper from upstream source inside a golang Docker container (no Go on host).
# Usage: scripts/build-helper.sh [amd64|arm64]
TARGET_ARCH="${1:-amd64}"
HELPER_REPO="${HELPER_REPO:-https://github.com/aws/rolesanywhere-credential-helper.git}"
SRC_DIR=".local/src/rolesanywhere-credential-helper"
GO_IMAGE="${GO_IMAGE:-golang:bookworm}"
OUT_BIN="bin/aws_signing_helper-${TARGET_ARCH}"

mkdir -p ".local/src" "bin"

if [ ! -d "$SRC_DIR/.git" ]; then
    echo "Cloning ${HELPER_REPO}..."
    git clone "$HELPER_REPO" "$SRC_DIR"
fi

if [ -z "${HELPER_TAG:-}" ]; then
    echo "Finding latest stable tag from ${HELPER_REPO}..."
    HELPER_TAG=$(git ls-remote --tags --refs "$HELPER_REPO" \
        | awk -F/ '{print $3}' \
        | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' \
        | sort -V \
        | tail -n 1)
fi

echo "Pinning aws_signing_helper to tag: ${HELPER_TAG}"
git -C "$SRC_DIR" fetch --tags --quiet
git -C "$SRC_DIR" checkout --force "$HELPER_TAG"
COMMIT=$(git -C "$SRC_DIR" rev-parse HEAD)
echo "Pinned commit: ${COMMIT}"

# Apply optional patches/*.patch if present
shopt -s nullglob
PATCHES=(patches/*.patch)
shopt -u nullglob
if [ ${#PATCHES[@]} -gt 0 ]; then
    for p in "${PATCHES[@]}"; do
        echo "Applying patch: $p"
        git -C "$SRC_DIR" apply "$(pwd)/$p"
    done
else
    echo "No patches in patches/ — building unmodified upstream helper for real AWS."
fi

echo "Building ${OUT_BIN} inside ${GO_IMAGE} (GOOS=linux GOARCH=${TARGET_ARCH})..."
docker run --rm \
    -v "$(pwd)/$SRC_DIR:/src" \
    -v "$(pwd)/bin:/out" \
    -w /src \
    -e GOOS=linux \
    -e GOARCH="$TARGET_ARCH" \
    -e CGO_ENABLED=1 \
    "$GO_IMAGE" \
    bash -c "
        set -euo pipefail
        export PATH=/usr/local/go/bin:\$PATH
        if [ '${TARGET_ARCH}' = 'arm64' ] && [ \"\$(dpkg --print-architecture)\" != 'arm64' ]; then
            apt-get update -qq && apt-get install -y -qq gcc-aarch64-linux-gnu >/dev/null
            export CC=aarch64-linux-gnu-gcc
        fi
        go build -buildvcs=false -trimpath -o /out/aws_signing_helper-${TARGET_ARCH} .
    "

if [ "$TARGET_ARCH" = "amd64" ]; then
    cp "$OUT_BIN" "bin/aws_signing_helper"
    echo "Verifying binary:"
    ./bin/aws_signing_helper version
fi

echo "Built ${OUT_BIN} (tag=${HELPER_TAG}, commit=${COMMIT})"
