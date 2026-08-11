#!/bin/sh

set -eu

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
PROJECT_ROOT=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)
UPSTREAM_ROOT="$PROJECT_ROOT/upstream"
UPSTREAM_DIR="$UPSTREAM_ROOT/cc-switch"
PATCH_FILE="$PROJECT_ROOT/patches/cc-switch-3.19.2-remote-bridge.patch"
UPSTREAM_URL="https://github.com/farion1231/cc-switch.git"
UPSTREAM_COMMIT="967daa1a06e6177742a28e45731a19d4c476fa07"

if [ -e "$UPSTREAM_DIR" ]; then
  echo "Refusing to overwrite existing path: $UPSTREAM_DIR" >&2
  echo "Move or remove it, then run this script again." >&2
  exit 1
fi

mkdir -p "$UPSTREAM_ROOT"
git clone "$UPSTREAM_URL" "$UPSTREAM_DIR"
git -C "$UPSTREAM_DIR" checkout --detach "$UPSTREAM_COMMIT"
git -C "$UPSTREAM_DIR" apply --check "$PATCH_FILE"
git -C "$UPSTREAM_DIR" apply "$PATCH_FILE"

echo "CC Switch 3.19.2 is ready with the Remote Bridge patch."
