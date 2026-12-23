#!/usr/bin/env bash
# Build OpenCode standalone binary for Android aarch64 (Bun 1.4.4 official Android runtime)
#
# Usage: ./scripts/build-opencode.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/env.sh"

HOST_BUN="${HOST_BUN:-bun}"

echo "=== Building OpenCode v${OPENCODE_VERSION} for Android aarch64 ==="

# Clone OpenCode if needed
if [ ! -d "$OPENCODE_SRC/.git" ]; then
    echo ">>> Cloning OpenCode v${OPENCODE_VERSION}..."
    git clone --depth 1 --branch "v${OPENCODE_VERSION}" https://github.com/anomalyco/opencode.git "$OPENCODE_SRC"
else
    echo ">>> OpenCode source exists at $OPENCODE_SRC"
    cd "$OPENCODE_SRC"
    CURRENT=$(git describe --tags --exact-match 2>/dev/null || git rev-parse --short HEAD 2>/dev/null || echo "unknown")
    if [ "$CURRENT" != "v${OPENCODE_VERSION}" ]; then
        echo "    Checking out v${OPENCODE_VERSION} (was $CURRENT)..."
        git fetch --tags origin "v${OPENCODE_VERSION}" 2>/dev/null || true
        git checkout --force "v${OPENCODE_VERSION}"
    fi
fi

if [ -d "$OPENCODE_SRC/packages/cli" ]; then
    OPENCODE_PKG="$OPENCODE_SRC/packages/cli"
else
    OPENCODE_PKG="$OPENCODE_SRC/packages/opencode"
fi

# Install OpenCode dependencies
echo ">>> Installing OpenCode dependencies with host Bun $("$HOST_BUN" --version)..."
cd "$OPENCODE_SRC"
# Install native optional packages for every platform/libc: the bundle targets
# Android arm64 (linux-arm64/gnu resolution) while the host is linux-x64, so
# Bun's default platform filtering would omit packages the bundler needs.
"$HOST_BUN" install --ignore-scripts --os="*" --cpu="*" --libc="*"

# Find the Android bun binary
ANDROID_BUN="${ANDROID_BUN:-$BUN_BUILD/bun}"
if [ ! -f "$ANDROID_BUN" ]; then
    echo "ERROR: Android bun binary not found at $ANDROID_BUN"
    exit 1
fi

# Locate ARM64 libopentui.so
ARM64_LIBOPENTUI=""
for candidate in \
    "$DIST_DIR/libopentui.so" \
    "$WORK_DIR/dist/libopentui.so" \
    "$OPENTUI_SRC/packages/native/lib/aarch64-linux-android/libopentui.so"
do
    if [ -f "$candidate" ]; then
        ARM64_LIBOPENTUI="$candidate"
        break
    fi
done
if [ -z "$ARM64_LIBOPENTUI" ] || [ ! -f "$ARM64_LIBOPENTUI" ]; then
    echo "ERROR: ARM64 libopentui.so not found. Run scripts/build-opentui.sh first."
    exit 1
fi
LIBOPENTUI_PERSISTENT="${WORK_DIR}/libopentui.so.persistent"
cp "$ARM64_LIBOPENTUI" "$LIBOPENTUI_PERSISTENT"
echo "    Using ARM64 libopentui.so ($(du -h "$LIBOPENTUI_PERSISTENT" | cut -f1))"

# Patch OpenCode source for Android/Termux runtime constraints
echo ">>> Patching OpenCode source for Android/Termux..."

# 1. Keep cache/tmp paths inside Termux even if env vars are incomplete
GLOBAL_ROOTS="$OPENCODE_SRC/packages/util/src/global-roots.ts"
if [ -f "$GLOBAL_ROOTS" ] && ! grep -q "com.termux" "$GLOBAL_ROOTS"; then
    python3 - "$GLOBAL_ROOTS" <<'PY'
import sys
from pathlib import Path

p = Path(sys.argv[1])
text = p.read_text()
text = text.replace(
    'const home = os.homedir()',
    'const home = process.env.HOME || (process.env.TERMUX_VERSION || process.env.ANDROID_ROOT ? "/data/data/com.termux/files/home" : os.homedir())',
)
text = text.replace(
    'tmp: path.join(os.tmpdir(), app)',
    'tmp: path.join(process.env.TMPDIR || process.env.TEMP || process.env.TMP || (process.env.TERMUX_VERSION || process.env.ANDROID_ROOT ? "/data/data/com.termux/files/usr/tmp" : os.tmpdir()), app)',
)
p.write_text(text)
PY
    echo "    Patched $GLOBAL_ROOTS"
fi

# 2. Disable TUI audio on Android/Termux
for candidate in "$OPENCODE_SRC/packages/tui/src/audio.ts"; do
    if [ -f "$candidate" ] && ! grep -q 'const disableAudio = true' "$candidate"; then
        perl -i -0777 -pe '
            s/(const sounds = new Map<string, Promise<AudioSound \| null>>\(\)\n)/$1const disableAudio = true\n/;
            s/function getAudio\(\) \{\n/function getAudio() {\n  if (disableAudio) {\n    audio = null\n    return null\n  }\n/;
        ' "$candidate"
        echo "    Patched $candidate (disable TUI audio)"
    fi
done

# Run the TypeScript build script inside packages/cli so bare imports resolve
echo ">>> Building OpenCode standalone binary..."
BUILD_SCRIPT="$REPO_ROOT/scripts/build-opencode-android.ts"
BUILD_SCRIPT_LOCAL="$OPENCODE_PKG/build-opencode-android.ts"
cp "$BUILD_SCRIPT" "$BUILD_SCRIPT_LOCAL"
cd "$OPENCODE_PKG"

OPENCODE_VERSION="$OPENCODE_VERSION" \
    ANDROID_BUN="$ANDROID_BUN" \
    OUTPUT_DIR="$DIST_DIR" \
    OPENCODE_DIR="$OPENCODE_PKG" \
    "$HOST_BUN" run "$BUILD_SCRIPT_LOCAL"

rm -f "$BUILD_SCRIPT_LOCAL"

# Ensure libopentui.so is staged in DIST_DIR for packaging
mkdir -p "$DIST_DIR"
cp "$LIBOPENTUI_PERSISTENT" "$DIST_DIR/libopentui.so"

OPENCODE_BINARY="$DIST_DIR/opencode"
if [ ! -f "$OPENCODE_BINARY" ]; then
    echo "ERROR: OpenCode binary not found at $OPENCODE_BINARY"
    exit 1
fi

echo ""
echo "=== OpenCode build complete ==="
echo "Binary: $OPENCODE_BINARY ($(du -h "$OPENCODE_BINARY" | cut -f1))"
file "$OPENCODE_BINARY"
readelf -h "$OPENCODE_BINARY" | grep -E "Machine|Class" || true
