#!/usr/bin/env node
// Every place that carries the Yeet version must agree, and match the release tag when one is given.
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";

const root = join(dirname(fileURLToPath(import.meta.url)), "..");
const read = (path) => readFileSync(join(root, path), "utf8");
const swiftVersion = /static let version = "([^"]+)"/.exec(read("Sources/YeetService/CLICommands.swift"))?.[1];
if (!swiftVersion) throw new Error("Unable to read CLICommands.version from Sources/YeetService/CLICommands.swift");

const versions = new Map([
  ["Sources/YeetService/CLICommands.swift", swiftVersion],
  ["web/package.json", JSON.parse(read("web/package.json")).version],
  ["native/package.json", JSON.parse(read("native/package.json")).version],
  ["native/src-tauri/tauri.conf.json", JSON.parse(read("native/src-tauri/tauri.conf.json")).version],
  ["native/src-tauri/Cargo.toml", /^version\s*=\s*"([^"]+)"/m.exec(read("native/src-tauri/Cargo.toml"))?.[1]],
]);

const semver = /^(0|[1-9]\d*)\.(0|[1-9]\d*)\.(0|[1-9]\d*)(?:-[0-9A-Za-z.-]+)?(?:\+[0-9A-Za-z.-]+)?$/;
for (const [source, version] of versions) {
  if (typeof version !== "string" || !semver.test(version)) throw new Error(`${source} has an invalid version: ${String(version)}`);
  if (version !== swiftVersion) throw new Error(`${source} version ${version} does not match ${swiftVersion}`);
}

const requested = process.argv[2] ?? process.env.YEET_VERSION;
if (requested) {
  const expected = requested.trim().replace(/^v/, "");
  if (expected !== swiftVersion) throw new Error(`Release ${requested} does not match source version ${swiftVersion}`);
}
console.log(`Yeet version ${swiftVersion}`);
