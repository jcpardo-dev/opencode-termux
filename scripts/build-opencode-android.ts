#!/usr/bin/env bun
/**
 * Build OpenCode v2.6.x for Android (aarch64) using Bun 1.4.4's official
 * Android aarch64 runtime binary.
 */

import { $ } from "bun"
import fs from "fs"
import path from "path"
import { createSolidTransformPlugin } from "@opentui/solid/bun-plugin"

const OPENCODE_DIR = process.env.OPENCODE_DIR || (() => { throw new Error("OPENCODE_DIR env var not set") })()
const ANDROID_BUN = process.env.ANDROID_BUN || (() => { throw new Error("ANDROID_BUN env var not set") })()
const OUTPUT_DIR = process.env.OUTPUT_DIR || (() => { throw new Error("OUTPUT_DIR env var not set") })()

if (!fs.existsSync(ANDROID_BUN)) {
  console.error("Android bun binary not found at:", ANDROID_BUN)
  process.exit(1)
}

process.chdir(OPENCODE_DIR)

const VERSION = process.env.OPENCODE_VERSION || "2.6.7"
const CHANNEL = process.env.OPENCODE_CHANNEL || "latest"

console.log(`Building OpenCode v${VERSION} (channel: ${CHANNEL}) for Android aarch64`)
console.log(`Host Bun: ${Bun.version}`)
console.log(`Android Bun: ${ANDROID_BUN}`)

await $`mkdir -p ${OUTPUT_DIR}`

// Dynamically import upstream modelsSnapshotPlugin if available
let modelsSnapshotPlugin: import("bun").BunPlugin | undefined
try {
  const modelsMod = await import(path.resolve(OPENCODE_DIR, "../core/script/models-snapshot.ts"))
  if (typeof modelsMod.bundledModelsSnapshot === "function" && typeof modelsMod.modelsSnapshotPlugin === "function") {
    const compiled = await modelsMod.bundledModelsSnapshot()
    modelsSnapshotPlugin = modelsMod.modelsSnapshotPlugin(compiled)
    console.log("Loaded modelsSnapshotPlugin from packages/core/script/models-snapshot.ts")
  }
} catch (err: any) {
  console.log(`Notice: modelsSnapshotPlugin skipped (${err?.message || err})`)
}

// 1. Solid JSX transform plugin
const solidPlugin = createSolidTransformPlugin()

// 2. Patch @opentui/core for Android platform detection (process.platform === "android")
//    and OPENTUI_LIB_PATH precedence over getNativeAssetDescriptor().
const androidOpenTuiPlugin: import("bun").BunPlugin = {
  name: "android-opentui-compat",
  setup(build) {
    build.onLoad({ filter: /@opentui[/\\]core[/\\].*runtime-assets\.bun\.(ts|js)$/ }, async (args) => {
      let text = await Bun.file(args.path).text()
      const marker = "if (process.env.OPENTUI_LIB_PATH)"
      if (text.includes(marker)) {
        text = text.replace(
          /export async function resolveNativeLibraryPath\(\)[^{]*\{\s*const asset = getNativeAssetDescriptor\(getCurrentNodeAssetTarget\(\)\)\s*if \(process\.env\.OPENTUI_LIB_PATH\)\s*\{\s*return resolve\(process\.env\.OPENTUI_LIB_PATH\)\s*\}/,
          `export async function resolveNativeLibraryPath(): Promise<string> {
  if (process.env.OPENTUI_LIB_PATH) {
    return resolve(process.env.OPENTUI_LIB_PATH)
  }
  const asset = getNativeAssetDescriptor(getCurrentNodeAssetTarget())`,
        )
        console.log(`[android-opentui-compat] patched ${args.path}`)
      }
      return { contents: text, loader: args.path.endsWith(".ts") ? "ts" : "js" }
    })

    build.onLoad({ filter: /@opentui[/\\]core[/\\].*node-asset-target\.(ts|js)$/ }, async (args) => {
      let text = await Bun.file(args.path).text()
      text = text.replace(
        /platform:\s*process\.platform\s*as\s*NodeAssetTarget\["platform"\]/,
        `platform: (process.platform === "android" ? "linux" : process.platform) as NodeAssetTarget["platform"]`,
      )
      console.log(`[android-opentui-compat] patched ${args.path}`)
      return { contents: text, loader: args.path.endsWith(".ts") ? "ts" : "js" }
    })

    build.onLoad({ filter: /@opentui[/\\]core[/\\].*\.(ts|js)$/ }, async (args) => {
      let text = await Bun.file(args.path).text()
      let changed = false
      if (text.includes("normalizeLoadedFilePath") && !/loadedPath\s*==\s*null/.test(text)) {
        const before = text
        text = text.replace(
          /function\s+normalizeLoadedFilePath\s*\(\s*(\w+)\s*,\s*([^)]+)\)\s*\{/,
          (m, p1) => `${m} if (${p1} == null) return ${p1};`,
        )
        if (text !== before) changed = true
      }
      if (changed) {
        console.log(`[android-opentui-compat] guarded normalizeLoadedFilePath in ${args.path}`)
      }
      return { contents: text, loader: args.path.endsWith(".ts") ? "ts" : "js" }
    })
  },
}

// 3. OpenCode 2 app assets plugin (empty AppArchive; Termux uses CLI/TUI)
const appAssetsPlugin: import("bun").BunPlugin = {
  name: "opencode-app-assets",
  setup(build) {
    build.onResolve({ filter: /^virtual:opencode-app-assets$/ }, () => ({
      path: "opencode-app-assets",
      namespace: "opencode",
    }))
    build.onLoad({ filter: /^opencode-app-assets$/, namespace: "opencode" }, () => ({
      loader: "js",
      contents: "export default () => new Uint8Array([2, 0, 0, 0, 0x7b, 0x7d])",
    }))
  },
}

// 4. Plugin runtime plugin (matches upstream build.ts)
const pluginRuntimePlugin: import("bun").BunPlugin = {
  name: "opencode-plugin-runtime",
  setup(build) {
    build.onLoad({ filter: /plugin[/\\]src[/\\]runtime-modules\.ts$/ }, () => ({
      contents: "export const resolveHostPackageRoots = () => []; export const loadRuntimeModules = () => ({})",
      loader: "ts",
    }))
    build.onLoad({ filter: /[/\\]internal[/\\]httpApi(?:Scalar|Swagger)\.js$/ }, () => ({
      contents:
        'export const css = ""; export const javascript = \'document.body.textContent = "Scalar/Swagger UI assets are not bundled in OpenCode"\'',
      loader: "js",
    }))
  },
}

// 5. Fix `export * from "ws"` tree-shaking in @effect/platform-node-shared
const wsReexportPlugin: import("bun").BunPlugin = {
  name: "ws-named-reexports",
  setup(build) {
    build.onLoad({ filter: /platform-node-shared[/\\]dist[/\\]NodeWS\.js$/ }, () => ({
      contents:
        'export { createWebSocketStream, extension, Receiver, Sender, subprotocol, WebSocket, WebSocketServer } from "ws"',
      loader: "js",
    }))
  },
}

// 6. Stub native desktop/Linux-only bindings on Android/Termux
const parcelWatcherPlugin: import("bun").BunPlugin = {
  name: "parcel-watcher-binding",
  setup(build) {
    build.onLoad({ filter: /filesystem[/\\]watcher-binding\.(ts|js)$/ }, () => ({
      contents: "export default () => undefined",
      loader: "js",
    }))
  },
}

const opencodePtyPlugin: import("bun").BunPlugin = {
  name: "opencode-pty-binary",
  setup(build) {
    build.onLoad({ filter: /persistent-pty[/\\]pty-binding\.(ts|js)$/ }, () => ({
      loader: "js",
      contents: "export default undefined",
    }))
  },
}

const ripgrepPlugin: import("bun").BunPlugin = {
  name: "ripgrep-binary",
  setup(build) {
    build.onLoad({ filter: /ripgrep[/\\]bundled\.(ts|js)$/ }, () => ({
      loader: "js",
      contents: "export default undefined",
    }))
  },
}

const irohBindingPlugin: import("bun").BunPlugin = {
  name: "iroh-binding",
  setup(build) {
    build.onLoad({ filter: /machine[/\\]iroh-binding\.(ts|js)$/ }, () => ({
      loader: "js",
      contents: "export default async () => undefined",
    }))
  },
}

const entrypoints = ["./src/index.ts"]
for (const extra of ["./src/photon-worker.ts", "./src/claude-folder-worker.ts"]) {
  if (fs.existsSync(extra)) entrypoints.push(extra)
}
console.log("Entrypoints:", entrypoints)

const plugins: import("bun").BunPlugin[] = [
  appAssetsPlugin,
  solidPlugin,
  androidOpenTuiPlugin,
  parcelWatcherPlugin,
  irohBindingPlugin,
  opencodePtyPlugin,
  ripgrepPlugin,
  pluginRuntimePlugin,
  wsReexportPlugin,
]
if (modelsSnapshotPlugin) plugins.push(modelsSnapshotPlugin)

const androidOutputPath = path.join(OUTPUT_DIR, "opencode")

const result = await Bun.build({
  entrypoints,
  tsconfig: "./tsconfig.json",
  plugins,
  external: ["node-gyp"],
  format: "esm",
  minify: true,
  bytecode: true,
  sourcemap: "none",
  splitting: true,
  compile: {
    autoloadBunfig: false,
    autoloadDotenv: false,
    autoloadTsconfig: true,
    autoloadPackageJson: true,
    target: "bun-linux-arm64",
    executablePath: ANDROID_BUN,
    outfile: androidOutputPath,
    execArgv: [
      "--smol",
      `--user-agent=opencode/${CHANNEL}/${VERSION}/cli`,
      "--use-system-ca",
      "--no-warnings",
      "--",
    ],
  },
  define: {
    OPENCODE_VERSION: `'${VERSION}'`,
    OPENCODE_CLI_NAME: "'opencode'",
    OPENCODE_CHANNEL: `'${CHANNEL}'`,
    OPENCODE_ARTIFACT: "'cli'",
    OPENCODE_LIBC: "'glibc'",
    FFF_LIBC: "'gnu'",
    "process.env.OPENTUI_LIBC": '"glibc"',
  },
})

if (!result.success) {
  console.error("Build failed:")
  for (const msg of result.logs) console.error(msg)
  process.exit(1)
}

fs.chmodSync(androidOutputPath, 0o755)
const stat = fs.statSync(androidOutputPath)
console.log(`\n=== Build complete! ===`)
console.log(`Output: ${androidOutputPath} (${(stat.size / 1024 / 1024).toFixed(1)} MB)`)

// Verify ELF header is AArch64
const fd = fs.openSync(androidOutputPath, "r")
const header = Buffer.alloc(20)
fs.readSync(fd, header, 0, 20, 0)
fs.closeSync(fd)
const magic = header.subarray(0, 4).toString("latin1")
const eMachine = header.readUInt16LE(18)
console.log(`ELF magic: ${magic === "\x7fELF" ? "OK" : "INVALID"}, e_machine: 0x${eMachine.toString(16)}`)
if (magic !== "\x7fELF" || eMachine !== 0xb7) {
  console.error("ERROR: Output is not an AArch64 ELF binary!")
  process.exit(1)
}
