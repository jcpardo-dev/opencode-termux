#!/usr/bin/env bash
# Build libopentui.so for Android aarch64 (OpenTUI v0.9.18, Zig 0.17.1)
#
# Usage: ./scripts/build-opentui.sh

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/env.sh"

OPENTUI_ZIG_VERSION="${OPENTUI_ZIG_VERSION:-0.17.1}"
if [ -n "${OPENTUI_ZIG_BIN:-}" ] && [ -x "$OPENTUI_ZIG_BIN" ]; then
    ZIG_BIN="$OPENTUI_ZIG_BIN"
elif [ -x "${WORK_DIR:-}/zig-${OPENTUI_ZIG_VERSION}/zig" ]; then
    ZIG_BIN="${WORK_DIR}/zig-${OPENTUI_ZIG_VERSION}/zig"
else
    ZIG_DIR="${WORK_DIR:-/tmp}/zig-${OPENTUI_ZIG_VERSION}"
    if [ ! -x "$ZIG_DIR/zig" ]; then
        echo ">>> Installing Zig ${OPENTUI_ZIG_VERSION} for OpenTUI..."
        mkdir -p "$ZIG_DIR"
        curl -sSL "https://ziglang.org/download/${OPENTUI_ZIG_VERSION}/zig-x86_64-linux-${OPENTUI_ZIG_VERSION}.tar.xz" | tar -xJ -C "$ZIG_DIR" --strip-components=1
    fi
    ZIG_BIN="$ZIG_DIR/zig"
fi
echo ">>> Using Zig: $("$ZIG_BIN" version) ($ZIG_BIN)"

OPENTUI_COMMIT="${OPENTUI_COMMIT:-514532afbe14fa133a3ad3ec381d7d5053b72e52}"

echo "=== Building libopentui.so (${OPENTUI_COMMIT:0:8}) for Android aarch64 ==="

if [ -f "$DIST_DIR/libopentui.so" ] && [ "${OPENTUI_FORCE_REBUILD:-0}" != "1" ]; then
    echo ">>> $DIST_DIR/libopentui.so already exists, skipping build."
    exit 0
fi

# Clone opentui if needed
if [ ! -d "$OPENTUI_SRC/.git" ]; then
    echo ">>> Cloning opentui (commit $OPENTUI_COMMIT)..."
    git clone https://github.com/anomalyco/opentui.git "$OPENTUI_SRC"
    cd "$OPENTUI_SRC"
    git checkout "$OPENTUI_COMMIT"
else
    echo ">>> opentui source exists at $OPENTUI_SRC"
    cd "$OPENTUI_SRC"
    CURRENT=$(git rev-parse HEAD 2>/dev/null || echo "unknown")
    if [ "$CURRENT" != "$OPENTUI_COMMIT" ]; then
        echo "    Resetting to pinned commit $OPENTUI_COMMIT (was $CURRENT)..."
        git fetch origin 2>/dev/null || true
        git checkout --force "$OPENTUI_COMMIT"
    fi
    git reset --hard "$OPENTUI_COMMIT" >/dev/null
fi

if [ -f "$OPENTUI_SRC/packages/native/build.zig" ]; then
    OPENTUI_ZIG_DIR="$OPENTUI_SRC/packages/native"
else
    OPENTUI_ZIG_DIR="$OPENTUI_SRC/packages/core/src/zig"
fi

if [ ! -f "$OPENTUI_ZIG_DIR/build.zig" ]; then
    echo "ERROR: build.zig not found at $OPENTUI_ZIG_DIR"
    exit 1
fi

# Prepare Zig dependencies archive (uucode, ghostty, yoga)
if [ -f "$OPENTUI_ZIG_DIR/scripts/prepare-zig-deps.sh" ]; then
    echo ">>> Preparing Zig dependencies (prepare-zig-deps.sh)..."
    sh "$OPENTUI_ZIG_DIR/scripts/prepare-zig-deps.sh"
elif [ -f "$OPENTUI_ZIG_DIR/src/vendor/zig-deps.tar.gz" ] && [ ! -d "$OPENTUI_ZIG_DIR/zig-deps" ]; then
    echo ">>> Extracting zig-deps.tar.gz..."
    mkdir -p "$OPENTUI_ZIG_DIR/zig-deps"
    tar -xzf "$OPENTUI_ZIG_DIR/src/vendor/zig-deps.tar.gz" -C "$OPENTUI_ZIG_DIR/zig-deps"
fi

if [ "${OPENTUI_SKIP_ANDROID_RUNTIME_PATCH:-}" != "1" ]; then
    echo ">>> Patching opentui v0.9.18 for Android Bionic..."
    python3 - "$OPENTUI_ZIG_DIR" <<'PY'
import sys
from pathlib import Path

zig_dir = Path(sys.argv[1])

# 1. Disable ALSA/PulseAudio backends in miniaudio_shim.c on Android
ma_shim = zig_dir / "src" / "miniaudio_shim.c"
if ma_shim.exists():
    text = ma_shim.read_text()
    old = "#if defined(__linux__)\n#define MA_ENABLE_ONLY_SPECIFIC_BACKENDS\n#define MA_ENABLE_ALSA\n#define MA_ENABLE_PULSEAUDIO\n#endif"
    new = "#if defined(__linux__) && !defined(__ANDROID__)\n#define MA_ENABLE_ONLY_SPECIFIC_BACKENDS\n#define MA_ENABLE_ALSA\n#define MA_ENABLE_PULSEAUDIO\n#elif defined(__ANDROID__)\n#define MA_ENABLE_ONLY_SPECIFIC_BACKENDS\n#define MA_NO_RUNTIME_LINKING\n#endif"
    if old in text:
        ma_shim.write_text(text.replace(old, new, 1))
        print(">>> miniaudio_shim.c: disabled ALSA/PulseAudio on Android")

# 2. Stub audio exports in audio-abi.zig so Android never touches audio threads
audio_abi = zig_dir / "src" / "audio-abi.zig"
if audio_abi.exists():
    lines = audio_abi.read_text().splitlines()
    out = []
    i = 0
    stubbed = 0
    while i < len(lines):
        line = lines[i]
        if line.startswith("export fn audio") or line.startswith("export fn createAudioEngine"):
            sig_lines = [line]
            while "{" not in sig_lines[-1]:
                i += 1
                sig_lines.append(lines[i])
            sig = " ".join(s.strip() for s in sig_lines)
            # Determine return type
            if ") void {" in sig:
                ret = "return;"
            elif ") bool {" in sig:
                ret = "return false;"
            elif ") u32 {" in sig:
                ret = "return 0;"
            else:
                ret = "return native_audio.Status.err_invalid;"
            # Skip original body
            brace_depth = sum(s.count("{") - s.count("}") for s in sig_lines)
            while brace_depth > 0:
                i += 1
                brace_depth += lines[i].count("{") - lines[i].count("}")
            # Emit stubbed signature ignoring params
            head = sig[:sig.index("{") + 1]
            # Silence unused param warnings via discard
            params_part = head[head.index("(") + 1:head.rindex(")")]
            discards = []
            for p in params_part.split(","):
                p = p.strip()
                if ":" in p:
                    pname = p.split(":")[0].strip()
                    if pname:
                        discards.append(f"    _ = {pname};")
            out.append(head)
            out.extend(discards)
            out.append(f"    {ret}")
            out.append("}")
            stubbed += 1
        else:
            out.append(line)
        i += 1
    audio_abi.write_text("\n".join(out) + "\n")
    print(f">>> audio-abi.zig: stubbed {stubbed} audio export(s)")

# 3. Patch build.zig for Android NDK compatibility
build_zig = zig_dir / "build.zig"
bz = build_zig.read_text()

helper = '''
fn isAndroidTarget(target: std.Build.ResolvedTarget) bool {
    return target.result.os.tag == .linux and (target.result.abi == .android or target.result.abi == .androideabi);
}

fn withAndroidCIncludes(b: *std.Build, target: std.Build.ResolvedTarget, base: []const []const u8) []const []const u8 {
    if (!isAndroidTarget(target)) return base;
    const ndk_home = b.graph.environ_map.get("ANDROID_NDK_HOME") orelse "/opt/android-ndk";
    const sysroot = std.fmt.allocPrint(b.allocator, "{s}/toolchains/llvm/prebuilt/linux-x86_64/sysroot", .{ndk_home}) catch @panic("OOM");
    const inc1 = std.fmt.allocPrint(b.allocator, "-isystem{s}/usr/include", .{sysroot}) catch @panic("OOM");
    const inc2 = std.fmt.allocPrint(b.allocator, "-isystem{s}/usr/include/aarch64-linux-android", .{sysroot}) catch @panic("OOM");
    return appendCFlags(b, base, &.{ inc1, inc2, "-D__ANDROID_API__=24" });
}
'''

if "fn isAndroidTarget(" not in bz:
    anchor = "fn appendCFlags("
    idx = bz.find(anchor)
    if idx != -1:
        bz = bz[:idx] + helper + "\n" + bz[idx:]
        print(">>> build.zig: injected Android helpers")

# Add Android includes to miniaudio_shim.c
old_ma = '''    module.addCSourceFile(.{
        .file = b.path("src/miniaudio_shim.c"),
        .flags = c_flags,
    });'''
new_ma = '''    module.addCSourceFile(.{
        .file = b.path("src/miniaudio_shim.c"),
        .flags = withAndroidCIncludes(b, target, c_flags),
    });'''
if old_ma in bz:
    bz = bz.replace(old_ma, new_ma, 1)
    print(">>> build.zig: added Android C includes to miniaudio_shim.c")

# Add Android includes to image shim C sources
for old, new, label in [
    (
        '''    const flags: []const []const u8 = switch (target.result.os.tag) {
        .macos => &.{ "-std=c99", "-ffp-contract=off", "-fvisibility=hidden", "-isysroot", macos_sdk_path.? },
        else => &.{ "-std=c99", "-ffp-contract=off", "-fvisibility=hidden" },
    };''',
        '''    const flags: []const []const u8 = withAndroidCIncludes(b, target, switch (target.result.os.tag) {
        .macos => &.{ "-std=c99", "-ffp-contract=off", "-fvisibility=hidden", "-isysroot", macos_sdk_path.? },
        else => &.{ "-std=c99", "-ffp-contract=off", "-fvisibility=hidden" },
    });''',
        "image-shim/lcms2 flags",
    ),
    (
        '''    const resize_flags: []const []const u8 = switch (target.result.os.tag) {
        .macos => &.{ "-std=c99", "-ffp-contract=off", "-fvisibility=hidden", "-fno-sanitize=bounds", "-isysroot", macos_sdk_path.? },
        else => &.{ "-std=c99", "-ffp-contract=off", "-fvisibility=hidden", "-fno-sanitize=bounds" },
    };''',
        '''    const resize_flags: []const []const u8 = withAndroidCIncludes(b, target, switch (target.result.os.tag) {
        .macos => &.{ "-std=c99", "-ffp-contract=off", "-fvisibility=hidden", "-fno-sanitize=bounds", "-isysroot", macos_sdk_path.? },
        else => &.{ "-std=c99", "-ffp-contract=off", "-fvisibility=hidden", "-fno-sanitize=bounds" },
    });''',
        "image-resize-shim flags",
    ),
    (
        '''    const webp_flags: []const []const u8 = switch (target.result.os.tag) {
        .macos => &.{ "-std=c99", "-fvisibility=hidden", "-DWEBP_EXTERN=extern", "-isysroot", macos_sdk_path.? },
        else => &.{ "-std=c99", "-fvisibility=hidden", "-DWEBP_EXTERN=extern" },
    };''',
        '''    const webp_flags: []const []const u8 = withAndroidCIncludes(b, target, switch (target.result.os.tag) {
        .macos => &.{ "-std=c99", "-fvisibility=hidden", "-DWEBP_EXTERN=extern", "-isysroot", macos_sdk_path.? },
        else => &.{ "-std=c99", "-fvisibility=hidden", "-DWEBP_EXTERN=extern" },
    });''',
        "webp flags",
    ),
    (
        '''    const base_flags: []const []const u8 = switch (target.result.os.tag) {
        .macos => &.{ "-std=c11", "-fvisibility=hidden", "-isysroot", macos_sdk_path.? },
        else => &.{ "-std=c11", "-fvisibility=hidden" },
    };''',
        '''    const base_flags: []const []const u8 = withAndroidCIncludes(b, target, switch (target.result.os.tag) {
        .macos => &.{ "-std=c11", "-fvisibility=hidden", "-isysroot", macos_sdk_path.? },
        else => &.{ "-std=c11", "-fvisibility=hidden" },
    });''',
        "video-shim flags",
    ),
]:
    if old in bz:
        bz = bz.replace(old, new, 1)
        print(f">>> build.zig: wrapped {label}")

# Skip pthread/dl on Android in addNativeAudioDependencies (merged into Bionic libc.so)
old_audio = '''        .linux => {
            module.linkSystemLibrary("dl", .{});
            module.linkSystemLibrary("pthread", .{});
            module.linkSystemLibrary("m", .{});
        },'''
new_audio = '''        .linux => {
            if (!isAndroidTarget(target)) {
                module.linkSystemLibrary("dl", .{});
                module.linkSystemLibrary("pthread", .{});
            }
            module.linkSystemLibrary("m", .{});
        },'''
if old_audio in bz:
    bz = bz.replace(old_audio, new_audio, 1)
    print(">>> build.zig: skipped pthread/dl on Android")

# Disable -lc on translate-c for Android so Zig does not inject host /usr/include
# (our explicit NDK sysroot include paths supply Bionic headers instead).
old_ma_t = '''    const miniaudio_translate = b.addTranslateC(.{
        .root_source_file = b.path("src/vendor/miniaudio/miniaudio.h"),
        .target = target,
        .optimize = optimize,
    });'''
new_ma_t = '''    const miniaudio_translate = b.addTranslateC(.{
        .root_source_file = b.path("src/vendor/miniaudio/miniaudio.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = !isAndroidTarget(target),
    });'''
if old_ma_t in bz:
    bz = bz.replace(old_ma_t, new_ma_t, 1)
    print(">>> build.zig: set link_libc = false on miniaudio translate-c for Android")

old_yoga_t = '''    const yoga_translate = b.addTranslateC(.{
        .root_source_file = b.path("src/yoga-bridge.h"),
        .target = target,
        .optimize = optimize,
    });'''
new_yoga_t = '''    const yoga_translate = b.addTranslateC(.{
        .root_source_file = b.path("src/yoga-bridge.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = !isAndroidTarget(target),
    });'''
if old_yoga_t in bz:
    bz = bz.replace(old_yoga_t, new_yoga_t, 1)
    print(">>> build.zig: set link_libc = false on yoga translate-c for Android")

old_ctx_t = '''    const header = b.addTranslateC(.{
        .root_source_file = b.path("include/opentui.h"),
        .target = target,
        .optimize = optimize,
    });'''
new_ctx_t = '''    const header = b.addTranslateC(.{
        .root_source_file = b.path("include/opentui.h"),
        .target = target,
        .optimize = optimize,
        .link_libc = !isAndroidTarget(target),
    });'''
if old_ctx_t in bz:
    bz = bz.replace(old_ctx_t, new_ctx_t, 1)
    print(">>> build.zig: set link_libc = false on context_abi_c translate-c for Android")

# Add NDK system include paths to translate-c steps
old_tc = '    module.addImport("miniaudio", miniaudio_translate.createModule());'
new_tc = '''    if (isAndroidTarget(target)) {
        const ndk_home = b.graph.environ_map.get("ANDROID_NDK_HOME") orelse "/opt/android-ndk";
        const sysroot = std.fmt.allocPrint(b.allocator, "{s}/toolchains/llvm/prebuilt/linux-x86_64/sysroot", .{ndk_home}) catch @panic("OOM");
        const inc1 = std.fmt.allocPrint(b.allocator, "{s}/usr/include", .{sysroot}) catch @panic("OOM");
        const inc2 = std.fmt.allocPrint(b.allocator, "{s}/usr/include/aarch64-linux-android", .{sysroot}) catch @panic("OOM");
        miniaudio_translate.defineCMacro("_Nullable", "");
        miniaudio_translate.defineCMacro("_Nonnull", "");
        miniaudio_translate.defineCMacro("_Null_unspecified", "");
        miniaudio_translate.defineCMacro("__ANDROID_API__", "24");
        miniaudio_translate.addSystemIncludePath(.{ .cwd_relative = inc1 });
        miniaudio_translate.addSystemIncludePath(.{ .cwd_relative = inc2 });
    }
    module.addImport("miniaudio", miniaudio_translate.createModule());'''
if old_tc in bz:
    bz = bz.replace(old_tc, new_tc, 1)
    print(">>> build.zig: added Android includes to miniaudio translate-c")

old_yoga_tc = '    module.addImport("yoga", yoga_translate.createModule());'
new_yoga_tc = '''    if (isAndroidTarget(target)) {
        const ndk_home = b.graph.environ_map.get("ANDROID_NDK_HOME") orelse "/opt/android-ndk";
        const sysroot = std.fmt.allocPrint(b.allocator, "{s}/toolchains/llvm/prebuilt/linux-x86_64/sysroot", .{ndk_home}) catch @panic("OOM");
        const inc1 = std.fmt.allocPrint(b.allocator, "{s}/usr/include", .{sysroot}) catch @panic("OOM");
        const inc2 = std.fmt.allocPrint(b.allocator, "{s}/usr/include/aarch64-linux-android", .{sysroot}) catch @panic("OOM");
        yoga_translate.defineCMacro("_Nullable", "");
        yoga_translate.defineCMacro("_Nonnull", "");
        yoga_translate.defineCMacro("_Null_unspecified", "");
        yoga_translate.defineCMacro("__ANDROID_API__", "24");
        yoga_translate.addSystemIncludePath(.{ .cwd_relative = inc1 });
        yoga_translate.addSystemIncludePath(.{ .cwd_relative = inc2 });
    }
    module.addImport("yoga", yoga_translate.createModule());'''
if old_yoga_tc in bz:
    bz = bz.replace(old_yoga_tc, new_yoga_tc, 1)
    print(">>> build.zig: added Android includes to yoga translate-c")

old_ctx_tc = '    module.addImport("context_abi_c", header.createModule());'
new_ctx_tc = '''    if (isAndroidTarget(target)) {
        const ndk_home = b.graph.environ_map.get("ANDROID_NDK_HOME") orelse "/opt/android-ndk";
        const sysroot = std.fmt.allocPrint(b.allocator, "{s}/toolchains/llvm/prebuilt/linux-x86_64/sysroot", .{ndk_home}) catch @panic("OOM");
        const inc1 = std.fmt.allocPrint(b.allocator, "{s}/usr/include", .{sysroot}) catch @panic("OOM");
        const inc2 = std.fmt.allocPrint(b.allocator, "{s}/usr/include/aarch64-linux-android", .{sysroot}) catch @panic("OOM");
        header.defineCMacro("_Nullable", "");
        header.defineCMacro("_Nonnull", "");
        header.defineCMacro("_Null_unspecified", "");
        header.defineCMacro("__ANDROID_API__", "24");
        header.addSystemIncludePath(.{ .cwd_relative = inc1 });
        header.addSystemIncludePath(.{ .cwd_relative = inc2 });
    }
    module.addImport("context_abi_c", header.createModule());'''
if old_ctx_tc in bz:
    bz = bz.replace(old_ctx_tc, new_ctx_tc, 1)
    print(">>> build.zig: added Android includes to context_abi_c translate-c")

# Link NDK libc.so on Android in createLibraries
old_cl = '    addYogaDependencies(b, module, false);'
new_cl = '''    addYogaDependencies(b, module, false);
    if (isAndroidTarget(target)) {
        const ndk_home = b.graph.environ_map.get("ANDROID_NDK_HOME") orelse "/opt/android-ndk";
        const api_dir = b.graph.environ_map.get("ANDROID_API") orelse "24";
        const ndk_lib_dir = std.fmt.allocPrint(
            b.allocator,
            "{s}/toolchains/llvm/prebuilt/linux-x86_64/sysroot/usr/lib/aarch64-linux-android/{s}",
            .{ ndk_home, api_dir },
        ) catch @panic("OOM");
        module.link_libc = true;
        module.addLibraryPath(.{ .cwd_relative = ndk_lib_dir });
        module.linkSystemLibrary("c", .{});
    }'''
# Only patch the one inside createLibraries
idx_cl = bz.find("fn createLibraries(")
if idx_cl != -1:
    pos = bz.find(old_cl, idx_cl)
    if pos != -1:
        bz = bz[:pos] + new_cl + bz[pos + len(old_cl):]
        print(">>> build.zig: added NDK libc.so linking in createLibraries")

# Skip static library bundling on Android (we only ship libopentui.so)
old_static = 'if (lib.isStaticLibrary() and (windows or target.result.os.tag == .linux)) {'
new_static = 'if (lib.isStaticLibrary() and isAndroidTarget(target)) continue;\n        if (lib.isStaticLibrary() and (windows or target.result.os.tag == .linux)) {'
if old_static in bz:
    bz = bz.replace(old_static, new_static, 1)
    print(">>> build.zig: skipped static lib bundleTool on Android")

build_zig.write_text(bz)
PY
fi

echo ">>> Building with Zig (target: aarch64-linux-android)..."
cd "$OPENTUI_ZIG_DIR"

NDK_HOME="${ANDROID_NDK_HOME:-/opt/android-ndk}"
NDK_SYSROOT="$NDK_HOME/toolchains/llvm/prebuilt/linux-x86_64/sysroot"

# Fix NDK r28 Clang nullability on array dimensions bug (e.g. sys/time.h utimes [_Nullable 2])
if [ -d "$NDK_SYSROOT/usr/include" ]; then
    echo ">>> Sanitizing NDK array nullability specifiers..."
    grep -rl '_Nullable [0-9]' "$NDK_SYSROOT/usr/include" 2>/dev/null | while read -r f; do
        sed -i 's/_Nullable \([0-9]\)/\1/g' "$f" 2>/dev/null || true
    done
fi

API_LEVEL="${ANDROID_API:-24}"
if [ ! -d "$NDK_SYSROOT/usr/lib/aarch64-linux-android/$API_LEVEL" ]; then
    AVAIL=$(ls "$NDK_SYSROOT/usr/lib/aarch64-linux-android/" 2>/dev/null | grep -E '^[0-9]+$' | sort -n | tail -1)
    [ -n "$AVAIL" ] && API_LEVEL="$AVAIL"
fi
export ANDROID_API="$API_LEVEL"

LIBC_TXT="$OPENTUI_ZIG_DIR/libc-android.txt"
CRT_DIR="$NDK_SYSROOT/usr/lib/aarch64-linux-android/$API_LEVEL"
{
    echo "include_dir=$NDK_SYSROOT/usr/include"
    echo "sys_include_dir=$NDK_SYSROOT/usr/include/aarch64-linux-android"
    echo "crt_dir=$CRT_DIR"
    echo "msvc_lib_dir="
    echo "kernel32_lib_dir="
    echo "gcc_dir=$CRT_DIR"
    echo "darwin_sdk_dir="
} > "$LIBC_TXT"
echo ">>> Generated libc.txt for API $API_LEVEL:"
cat "$LIBC_TXT"

BUILD_ARGS=(-Doptimize=ReleaseFast -Dvideo=false --libc "$LIBC_TXT" --prefix .)
if grep -q "library-target" "$OPENTUI_ZIG_DIR/build.zig"; then
    BUILD_ARGS+=("-Dlibrary-target=aarch64-linux-android")
else
    BUILD_ARGS+=("-Dtarget=aarch64-linux-android")
fi

# Test translate-c directly first (fails in <1s instead of after ~100s of configurer)
echo ">>> Probing Zig 0.17.1 translate-c flags for Android..."
TC_COMMON=(-target aarch64-linux-android -Ofast -I zig-deps/yoga
    -isystem "$NDK_SYSROOT/usr/include"
    -isystem "$NDK_SYSROOT/usr/include/aarch64-linux-android"
    -D _Nullable= -D _Nonnull= -D _Null_unspecified= -D __ANDROID_API__="$API_LEVEL"
    src/yoga-bridge.h)

PREGEN_DIR="$OPENTUI_ZIG_DIR/.android-c-gen"
mkdir -p "$PREGEN_DIR"

translate_one() {
    local inc_flag="$1"
    local header="$2"
    local out="$3"
    if "$ZIG_BIN" translate-c --sysroot "$NDK_SYSROOT" -lc --libc "$LIBC_TXT" \
        -target aarch64-linux-android -Ofast -I "$inc_flag" \
        -isystem "$NDK_SYSROOT/usr/include" \
        -isystem "$NDK_SYSROOT/usr/include/aarch64-linux-android" \
        -D _Nullable= -D _Nonnull= -D _Null_unspecified= -D __ANDROID_API__="$API_LEVEL" \
        "$header" > "$out" 2>"$out.err"; then
        echo "    OK (sysroot): $header -> $out ($(du -h "$out" | cut -f1))"
        return 0
    fi
    echo "    sysroot failed for $header ($(head -n 3 "$out.err" | tr '\n' ' ')), trying NDK clang -E + translate-c..."
    local pp="$out.pp.h"
    "$ANDROID_CC" -E -x c \
        -I "$inc_flag" \
        -D_Nullable= -D_Nonnull= -D_Null_unspecified= -D__ANDROID_API__="$API_LEVEL" \
        "$header" > "$pp"
    # Note: the preprocessed header has zero #include lines left, so translate-c
    # cannot leak host /usr/include headers.
    "$ZIG_BIN" translate-c -target aarch64-linux-android -Ofast "$pp" > "$out"
    rm -f "$pp" "$out.err"
    echo "    OK (clang -E): $header -> $out ($(du -h "$out" | cut -f1))"
}

echo ">>> Pre-translating C headers for Android..."
translate_one src src/vendor/miniaudio/miniaudio.h "$PREGEN_DIR/miniaudio.zig"
translate_one zig-deps/yoga src/yoga-bridge.h "$PREGEN_DIR/yoga.zig"
translate_one include include/opentui.h "$PREGEN_DIR/context_abi_c.zig"

# clang -E strips #define constants; restore the few macro constants referenced
# directly by audio.zig and yoga.zig using exact NDK aarch64 expanded values.
restore_macro() {
    local zig_file="$1"
    local inc_flag="$2"
    local header="$3"
    local macro="$4"
    local ztype="$5"
    if grep -q "^pub const ${macro} " "$zig_file"; then
        return 0
    fi
    local val
    val=$(printf '#include "%s"\n___VAL___=%s\n' "$header" "$macro" | \
        "$ANDROID_CC" -E -x c -I . -I "$inc_flag" -D_Nullable= -D_Nonnull= -D_Null_unspecified= - 2>/dev/null | \
        grep '^___VAL___=' | tail -n 1 | cut -d= -f2- | tr -d ' \t\r')
    if [ -n "$val" ]; then
        echo "pub const ${macro}: ${ztype} = ${val};" >> "$zig_file"
        echo "    Restored macro ${macro} = ${val} in $(basename "$zig_file")"
    else
        echo "    WARNING: could not evaluate macro ${macro} from ${header}"
    fi
}
restore_macro "$PREGEN_DIR/miniaudio.zig" src src/vendor/miniaudio/miniaudio.h MA_TRUE comptime_int
restore_macro "$PREGEN_DIR/miniaudio.zig" src src/vendor/miniaudio/miniaudio.h MA_FALSE comptime_int
restore_macro "$PREGEN_DIR/miniaudio.zig" src src/vendor/miniaudio/miniaudio.h MA_SIMD_ALIGNMENT comptime_int
restore_macro "$PREGEN_DIR/miniaudio.zig" src src/vendor/miniaudio/miniaudio.h MA_MAX_CHANNELS comptime_int
restore_macro "$PREGEN_DIR/yoga.zig" zig-deps/yoga src/yoga-bridge.h OT_YOGA_DEPTH_MAX comptime_int
restore_macro "$PREGEN_DIR/yoga.zig" zig-deps/yoga src/yoga-bridge.h OT_YOGA_LOG_BUFFER_SIZE comptime_int

ls -lh "$PREGEN_DIR/"

python3 - "$OPENTUI_ZIG_DIR/build.zig" <<'PY'
import sys
from pathlib import Path

p = Path(sys.argv[1])
bz = p.read_text()

replacements = [
    (
        'module.addImport("miniaudio", miniaudio_translate.createModule());',
        '''if (isAndroidTarget(target)) {
        module.addImport("miniaudio", b.createModule(.{ .root_source_file = b.path(".android-c-gen/miniaudio.zig"), .target = target, .optimize = optimize }));
    } else {
        module.addImport("miniaudio", miniaudio_translate.createModule());
    }''',
    ),
    (
        'module.addImport("yoga", yoga_translate.createModule());',
        '''if (isAndroidTarget(target)) {
        module.addImport("yoga", b.createModule(.{ .root_source_file = b.path(".android-c-gen/yoga.zig"), .target = target, .optimize = optimize }));
    } else {
        module.addImport("yoga", yoga_translate.createModule());
    }''',
    ),
    (
        'module.addImport("context_abi_c", header.createModule());',
        '''if (isAndroidTarget(target)) {
        module.addImport("context_abi_c", b.createModule(.{ .root_source_file = b.path(".android-c-gen/context_abi_c.zig"), .target = target, .optimize = optimize }));
    } else {
        module.addImport("context_abi_c", header.createModule());
    }''',
    ),
]
for old, new in replacements:
    if old in bz:
        bz = bz.replace(old, new, 1)
        print(f">>> build.zig: wired pre-translated Android module for {old.split('\"')[1]}")
p.write_text(bz)
PY

"$ZIG_BIN" build "${BUILD_ARGS[@]}" 2>&1

LIBOPENTUI=""
for candidate in \
    "$OPENTUI_ZIG_DIR/../lib/aarch64-linux-android/libopentui.so" \
    "$OPENTUI_ZIG_DIR/lib/aarch64-linux-android/libopentui.so" \
    "$OPENTUI_SRC/packages/native/lib/aarch64-linux-android/libopentui.so" \
    "$OPENTUI_SRC/packages/lib/aarch64-linux-android/libopentui.so"
do
    if [ -f "$candidate" ]; then
        LIBOPENTUI="$candidate"
        break
    fi
done
if [ -z "$LIBOPENTUI" ]; then
    LIBOPENTUI=$(find "$OPENTUI_SRC" -name "libopentui.so" -type f 2>/dev/null | head -1)
fi

if [ -z "$LIBOPENTUI" ] || [ ! -f "$LIBOPENTUI" ]; then
    echo "ERROR: libopentui.so not found under $OPENTUI_SRC"
    find "$OPENTUI_SRC" -name "libopentui.so" -type f 2>/dev/null || true
    exit 1
fi

echo ""
echo "=== libopentui.so build complete ==="
echo "Output: $LIBOPENTUI"
echo "Size: $(du -h "$LIBOPENTUI" | cut -f1)"
file "$LIBOPENTUI"

echo ">>> Dynamic section of libopentui.so:"
readelf -d "$LIBOPENTUI" 2>/dev/null | grep -E "NEEDED|FLAGS|SONAME" || echo "    (no dynamic dependencies)"
for needed_lib in libc.so libm.so; do
    if ! readelf -d "$LIBOPENTUI" 2>/dev/null | grep -q "Shared library: \\[$needed_lib\\]"; then
        echo ">>> Adding missing NEEDED: $needed_lib with patchelf..."
        patchelf --add-needed "$needed_lib" "$LIBOPENTUI"
    fi
done
readelf -d "$LIBOPENTUI" 2>/dev/null | grep -E "NEEDED|FLAGS|SONAME" || true

mkdir -p "$DIST_DIR" 2>/dev/null || true
cp "$LIBOPENTUI" "$DIST_DIR/libopentui.so"
echo ">>> Staged libopentui.so to $DIST_DIR/libopentui.so"
