#!/bin/bash
# Run Script build phase: puts `uv` and the worker sources into
# Contents/Resources/Assistant so the app can set up the live assistant's
# Python on first use. Not tests, not .venv: only what the worker needs.
set -euo pipefail

SRC="${SRCROOT}/Assistant"
DEST="${TARGET_BUILD_DIR}/${UNLOCALIZED_RESOURCES_FOLDER_PATH}/Assistant"

# Xcode runs build phases with a minimal PATH, so look in the usual homes too.
UV=""
for candidate in "$(command -v uv || true)" /opt/homebrew/bin/uv "$HOME/.local/bin/uv" /usr/local/bin/uv; do
    if [ -n "$candidate" ] && [ -x "$candidate" ]; then UV="$candidate"; break; fi
done
if [ -z "$UV" ]; then
    echo "error: uv not found. Install it (brew install uv) so it can be bundled with the live assistant." >&2
    exit 1
fi

mkdir -p "$DEST"
for f in pyproject.toml uv.lock voxtral_worker.py memory_fixes.py; do
    if [ ! -f "$SRC/$f" ]; then echo "error: $SRC/$f is missing" >&2; exit 1; fi
    cp -f "$SRC/$f" "$DEST/$f"
done
# Copied and signed only when missing or older than the installed uv. Doing it
# on every build rewrote the bytes after the app was sealed: an incremental
# build that skips the app's own CodeSign then left a broken signature
# ("a sealed resource is missing or invalid").
if [ ! -f "$DEST/uv" ] || [ "$UV" -nt "$DEST/uv" ]; then
    cp -f "$UV" "$DEST/uv"
    chmod 755 "$DEST/uv"

    # Xcode signs the app bundle itself but does not re-sign nested executables in
    # Resources, and an unsigned/foreign-signed one breaks notarization.
    if [ "${CODE_SIGNING_ALLOWED:-NO}" = "YES" ] && [ -n "${EXPANDED_CODE_SIGN_IDENTITY:-}" ]; then
        codesign --force --options runtime --sign "$EXPANDED_CODE_SIGN_IDENTITY" "$DEST/uv"
    fi
fi
