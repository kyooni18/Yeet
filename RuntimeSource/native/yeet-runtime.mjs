// Single entry for the bundled JavaScript runtime, compiled with Bun by
// scripts/build-native.mjs. Modes:
//   bridge              provider/auth/Skill/MCP bridge (stdio protocol)
//   edit-daemon [args]  structured-edit daemon (stdio JSON-RPC)
//   <script> [args]     run an on-disk JS file, so the bridge and Open Computer
//                       Use can launch helper scripts without a Node binary
// Imports are dynamic with literal paths so Bun bundles each module and nothing
// runs until its mode is selected.
import { existsSync } from "node:fs";
import { pathToFileURL } from "node:url";

const [, , mode, ...rest] = process.argv;

if (mode === "bridge") {
  await import("../dist/bridge.js");
} else if (mode === "edit-daemon") {
  await import("../dist/edit-backend/daemon.js");
} else if (mode && existsSync(mode)) {
  process.argv = [process.argv[0], mode, ...rest];
  await import(pathToFileURL(mode).href);
} else {
  console.error("usage: yeet-runtime <bridge | edit-daemon [args] | script.js [args]>");
  process.exit(2);
}
