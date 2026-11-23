// Compiles the bundled runtime into one executable with Bun. Run after `npm run build`.
// Env: YEET_BUN_TARGET (e.g. bun-linux-x64; default: host) and YEET_RUNTIME_OUT (output path).
import { spawnSync } from "node:child_process";
import { mkdirSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const windows = process.platform === "win32";
const bun = join(root, "node_modules", ".bin", windows ? "bun.cmd" : "bun");
const out = process.env.YEET_RUNTIME_OUT ?? join(root, windows ? "yeet-runtime.exe" : "yeet-runtime");
const args = ["build", "--compile", join(root, "native", "yeet-runtime.mjs"), "--outfile", out];
if (process.env.YEET_BUN_TARGET) args.splice(1, 0, `--target=${process.env.YEET_BUN_TARGET}`);

mkdirSync(dirname(out), { recursive: true });
const result = spawnSync(bun, args, { stdio: "inherit", shell: windows });
if (result.status !== 0) process.exit(result.status ?? 1);
console.log(`built ${out}`);
