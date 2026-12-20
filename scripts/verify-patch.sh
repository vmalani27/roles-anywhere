#!/usr/bin/env bash
set -euo pipefail

# Verifies that any patches/*.patch apply cleanly against the pinned upstream commit.
SRC_DIR=".local/src/rolesanywhere-credential-helper"

shopt -s nullglob
PATCHES=(patches/*.patch)
shopt -u nullglob

if [ ${#PATCHES[@]} -eq 0 ]; then
    echo "No patches present in patches/ (building unmodified upstream helper). OK."
    exit 0
fi

if [ ! -d "$SRC_DIR/.git" ]; then
    echo "ERROR: Upstream source not cloned yet at $SRC_DIR. Run 'make helper' first." >&2
    exit 1
fi

for p in "${PATCHES[@]}"; do
    echo "Checking patch: $p"
    git -C "$SRC_DIR" apply --check "$(pwd)/$p"
done
echo "All patches apply cleanly."
