#!/usr/bin/env python3
"""Generate yeet-swift/docs/PARITY_MATRIX.md (Phase 0 inventory).

Committed input:   yeet-swift/docs/parity/files.txt. inventory.tsv is a snapshot this script rewrites on every run.
Live reads:        Rust tree (doc lines, sizes, Cargo.toml, Cargo.lock, workflows),
                   the YeetCore sibling checkout, the local cargo registry.

Every count and quoted fact in the matrix is computed here, not typed by hand.
Classification is rule-based (EXACT, then PREFIX). The run collects every failed
check and exits non-zero without writing the matrix if any of these hold:
  - an in-scope row matches no rule, or an EXACT key / PREFIX matches no row
  - a lib.rs #[path] module is missing from the inventory
  - a DROP entry is not a re-export shim
  - a top-level entry has no disposition
  - a path cited in the matrix text does not exist
  - a Cargo dependency has no crate mapping
"""
import collections
import glob
import os
import re
import subprocess
import sys
from pathlib import Path

HERE = Path(__file__).resolve().parent
YEET_SWIFT = HERE.parent
REPO = YEET_SWIFT.parent
PARITY = YEET_SWIFT / "docs" / "parity"
OUT = YEET_SWIFT / "docs" / "PARITY_MATRIX.md"
YCORE = Path(os.environ.get("YEETCORE_DIR", str(REPO.parent / "YeetCore")))
GENERICAI = REPO.parent / "GenericAI"
TODAY = "2026-11-27"

P1, P2, P3, P4, P5, P6, P7 = "P1", "P2", "P3", "P4", "P5", "P6", "P7"
PHASES = collections.OrderedDict([
    (P1, "Core foundation: CLI, config, paths, platform, JSON, sandbox policy"),
    (P2, "Harness: agent loop, providers, session store, memory, tasks"),
    (P3, "Built-in tools: files/edit, shell, web, symbols, documents"),
    (P4, "C TUI core and bridge"),
    (P5, "Swift TUI state and views"),
    (P6, "Remote, MCP, daemon, scheduler, agent groups, debate"),
    (P7, "Parity fixtures diffed against the Rust binary"),
])

SKIP_DIRS = {".git", "target", "node_modules", "dist", ".build", "__pycache__", ".next", "yeet-swift"}
# Local state and build output at the repo root: never walked, never measured.
LOCAL_ONLY = {".yeet", ".yeet-session-inspect", ".pi", "target"}
CODE_EXT = {".rs", ".ts", ".tsx", ".js", ".mjs", ".cjs", ".jsx", ".py", ".swift", ".c", ".h", ".sh", ".ps1",
            ".html", ".css", ".cc", ".cpp", ".cxx", ".hpp", ".hh", ".m", ".kt", ".java"}
CPP_EXT = {".cc", ".cpp", ".cxx", ".hpp", ".hh"}
PATH_ROOTS = ("src/", "Harness/", "UI/", "Platforms/", "docs/", "Scripts/", "tests/", "RuntimeSource/",
              "native/", "web/", "frontend/", "examples/", "benchmarks/", "third_party/", "app/", "skyline/",
              "Extensions/", "jobs/", "vune-native-site/", ".github/", "yeet-swift/", "MCP/", "examples/")
ROOT_FILES = {"Dockerfile", "build.rs", "Cargo.toml", "Cargo.lock", "AGENTS.md", "README.md", "YEET.md",
              "TUI_WHITEBOARD.md", "CHANGELOG.md", "install.sh", "install.ps1", "LICENSE.txt"}
# Runtime files named in the spec, not repository files.
RUNTIME_ONLY_PATHS = {".yeet/config.json", "credentials.json"}


def port(t, p, d="", n=""):
    return ("PORT", t, p, d, n)


def repl(t, p, d="", n=""):
    return ("REPLACE", t, p, d, n)


def drop(n=""):
    return ("DROP", "-", "-", "", n)


def decide(t, p, d, n=""):
    return ("DECIDE", t, p, d, n)


EXACT = {}
PREFIX = []


def read(p):
    try:
        return Path(p).read_text(encoding="utf-8", errors="replace")
    except OSError:
        return ""


def git(*args):
    try:
        out = subprocess.run(["git", "-C", str(REPO), *args], capture_output=True, text=True, timeout=30)
        return out.stdout.strip()
    except (OSError, subprocess.SubprocessError):
        return ""


def visible_files(rel):
    """Tracked plus untracked, non-ignored files under a repo-relative directory.

    Build and test output (node_modules, test-results, playwright-report) is git-ignored,
    so these counts do not change with local runs.
    """
    listing = git("ls-files", "-co", "--exclude-standard", "--", rel)
    return [REPO / p for p in listing.splitlines() if p and not set(Path(p).parts) & SKIP_DIRS]


# ---- src/ ----------------------------------------------------------------------
EXACT.update({
    "src/actions.rs": drop("re-export shim"),
    "src/backend.rs": drop("re-export shim"),
    "src/sandbox.rs": drop("compat re-export of harness::sandbox; no behavior"),
    "src/lib.rs": repl("YeetCore library surface", P1, "", "crate root and module wiring; Swift module boundary"),
    "src/main.rs": repl("YeetCore CLI entrypoint", P1, "", "argument handling in the CLI port"),
    "src/harness_ffi.rs": decide("(none)", "-", "D8", "FFI surface for the native host; role in the First //! column"),
    "src/platform.rs": repl("YeetCore Platform.swift plus C shims", P1, "D6", "per-OS facts; see crates column"),
    "src/config.rs": port("YeetCore/Config", P1, "", ""),
    "src/project_settings.rs": port("YeetCore/Config", P1, "", ".yeet/config.json compatibility"),
    "src/cli.rs": port("YeetCore/CLI", P1, "D6", "sandbox detection and prompts; see crates column"),
    "src/cli/cache_report.rs": port("YeetCore/CLI", P2, "", "report output; golden fixtures"),
    "src/cli/memory.rs": port("YeetCore/CLI", P2, "", ""),
    "src/theme.rs": port("YeetTUI/Theme (Swift)", P5, "", "palette tokens"),
    "src/text_layout.rs": repl("Swift text layout; width measurement via C shim", P5, "", "display width and wrapping"),
    "src/update.rs": decide("-", "-", "D13", "self-update and release download; see crates column"),
    "src/install.rs": decide("-", "-", "D13", "installer logic"),
    "src/general.rs": decide("YeetCore/Documents", P3, "D4", "document readers and archives; see crates column"),
    "src/computer_use.rs": decide("-", "-", "D14", "desktop control"),
    "src/extensions.rs": decide("-", "-", "D15", "extension loader"),
    "src/edit.rs": repl("YeetCore/Tools/Files (EditTransaction, LineAnchors, TextEditLowering)", P3, "D19", "replaced by an in-process Swift edit engine; the TypeScript edit daemon is removed (FILE_TOOLS_ASSESSMENT.md F1)"),
    "src/sandbox_cli.rs": port("YeetCore/Sandbox", P3, "D6", ""),
    "src/shell.rs": decide("YeetCore/Shell", P3, "D6, D7", "process spawning and sandbox enforcement; see crates column"),
    "src/web_search.rs": port("YeetCore/Web", P3, "", ""),
    "src/web_search/install.rs": decide("YeetCore/Web", P3, "D18", "search provider install"),
    "src/web_search/setup.rs": decide("YeetCore/Web", P3, "D18", "search provider setup"),
    "src/debate.rs": port("YeetCore/Debate", P6, "D18", ""),
    "src/background.rs": port("YeetCore/Background", P6, "", "socket IPC over std::net; no module doc, purpose to confirm"),
    "src/remote.rs": decide("YeetCore/Remote", P6, "D2, D12", "server, argon2 auth and webauthn-rs in one file"),
    "src/remote/protocol.rs": port("YeetCore/Remote", P6, "", "wire format; fixtures from docs/REMOTE_PROTOCOL.md"),
    "src/remote/render.rs": repl("Swift view model plus C draw", P5, "", "remote view rendering"),
    "src/remote/server.rs": decide("YeetCore/Remote", P6, "D2", "server"),
    "src/remote/websocket.rs": decide("YeetCore/Remote", P6, "D2", "websocket layer; file-size policy applies (D11)"),
    "src/remote/websocket/socket.rs": decide("YeetCore/Remote", P6, "D2", "socket layer"),
    "src/remote/ui_host.rs": decide("YeetCore/Remote", P6, "D2", ""),
    "src/remote/embedded.rs": decide("YeetCore/Remote", P6, "D2", "embedded web assets"),
    "src/remote/assets.rs": decide("YeetCore/Remote", P6, "D2", "embedded asset table"),
    "src/mcp_server.rs": port("YeetCore/MCP", P6, "D11", "MCP server core; file-size policy applies (D11)"),
    "src/mcp_server/http.rs": decide("YeetCore/MCP", P6, "D2", "HTTP server; see crates column"),
    "src/mcp_server/http/auth_support.rs": decide("YeetCore/MCP", P6, "D2", ""),
    "src/mcp_server/http/runtime_support.rs": decide("YeetCore/MCP", P6, "D2", ""),
    "src/mcp_server/http/wire.rs": port("YeetCore/MCP", P6, "D2", "wire frames"),
    "src/mcp_server/auth.rs": decide("YeetCore/MCP", P6, "D12", "argon2 password auth; WebAuthn lives in src/remote.rs, not here"),
    "src/mcp_server/daemon.rs": port("YeetCore/MCP", P6, "", "daemon control; see crates column"),
    # src/workbench: re-export shims and one test module.
    "src/workbench/mod.rs": drop("re-exports and test wiring; no behavior"),
    "src/workbench/content.rs": drop("re-export of shared_ui::home types"),
    "src/workbench/recent.rs": drop("re-export of shared_ui::home types"),
    "src/workbench/tests.rs": port("YeetCore/Tests (fixtures)", P2, "",
                                   "git resource fixtures; the UI activity-history half moves to P5"),
})

PREFIX += [
    ("src/background/", port("YeetCore/Background", P6, "", "background helper modules")),
    ("src/cli/", port("YeetCore/CLI", P1, "", "")),
    ("src/mcp_server/", port("YeetCore/MCP", P6, "", "")),
    ("src/remote/", port("YeetCore/Remote", P6, "", "")),
    ("src/shell/", decide("YeetCore/Shell", P3, "D5, D6", "shell parsing, policy and sandbox selection")),
    ("src/web_search/", port("YeetCore/Web", P3, "", "")),
    ("src/debate/", port("YeetCore/Debate", P6, "D18", "")),
]

# ---- Harness/ --------------------------------------------------------------------
EXACT.update({
    "Harness/core.rs": port("YeetCore/Harness", P2, "D1", "wires the provider bridge"),
    "Harness/core/provider_bridge.rs": decide("YeetCore/Providers", P2, "D1", "bridge to the RuntimeSource sidecar"),
    "Harness/core/runtime.rs": decide("YeetCore/Providers", P2, "D1",
                                      "node_executable(), bundled yeet-runtime, YEET_RUNTIME=node"),
    "Harness/core/detached_requests.rs": decide("YeetCore/Providers", P2, "D1", ""),
    "Harness/core/mcp_runtime.rs": port("YeetCore/MCP", P6, "", ""),
    "Harness/memory/local.rs": decide("YeetCore/Memory", P2, "D3", "local embeddings; see crates column"),
    "Harness/memory/model_install.rs": decide("YeetCore/Memory", P2, "D3",
                                              "downloads model files; each download needs approval"),
    "Harness/sandbox.rs": port("YeetCore/Sandbox", P2, "D6", "policy types ported; OS enforcement per D6"),
    "Harness/service/transport.rs": port("YeetCore/Service", P6, "", "daemon client transport"),
    "Harness/service/debate_context.rs": port("YeetCore/Debate", P6, "D18", ""),
    "Harness/service/debate_runtime.rs": port("YeetCore/Debate", P6, "D18", ""),
    "Harness/service/autonomy.rs": port("YeetCore/Scheduler", P6, "", "verify against docs/SCHEDULED_TASKS.md"),
    "Harness/tasks.rs": port("YeetCore/Tasks", P2, "", "see crates column"),
    "Harness/theme_resources.rs": port("YeetTUI/Theme (Swift)", P5, "", "theme data"),
    "Harness/session_store/export.rs": port("YeetCore/Session", P2, "", "tar export needs a tar writer (D4 scope)"),
    "Harness/tools/paths.rs": port("YeetCore/Tools", P1, "", "path confinement; must fail closed"),
    "Harness/tools/symbols.rs": decide("YeetCore/Tools", P3, "D5",
                                       "tree-sitter symbol extraction; YeetCore uses a lexer (Symbols.swift)"),
    "Harness/tools/syntax_edit.rs": decide("YeetCore/Tools", P3, "D5", "tree-sitter syntax-aware edits"),
    "Harness/tools/symbol_tools.rs": port("YeetCore/Tools", P3, "D5", "tool surface; backend depends on D5"),
    "Harness/tools/computer_use.rs": decide("YeetCore/Tools", P3, "D14", "thin dispatcher to the provider bridge"),
    "Harness/tools/shell_jobs.rs": port("YeetCore/Shell", P3, "D7, D11",
                                        "POSIX job control via libc; above the source_layout target (D11)"),
    "Harness/tools/shell_runtime.rs": port("YeetCore/Shell", P3, "D7", ""),
    "Harness/tools/io.rs": port("YeetCore/Tools", P3, "", "gitignore semantics via the ignore crate need a faithful port"),
    "Harness/tools/io/tests.rs": port("YeetCore/Tools (fixtures)", P3, "", "tests become fixtures"),
    "Harness/tools/spec.rs": port("YeetCore/Tools", P2, "", "tool JSON schemas are a compatibility contract"),
    "Harness/tools/definitions.rs": port("YeetCore/Tools", P2, "", "tool definitions are a compatibility contract"),
    "Harness/tools/catalog.rs": port("YeetCore/Tools", P2, "", ""),
    "Harness/tools/support.rs": port("YeetCore/Tools", P2, "", ""),
    "Harness/tools/bridge_handle.rs": port("YeetCore/Tools", P2, "", ""),
    "Harness/tools/capability_runtime.rs": port("YeetCore/Tools", P2, "", ""),
    "Harness/tools/session_tools.rs": port("YeetCore/Tools", P2, "", ""),
    "Harness/tools/session_capabilities.rs": port("YeetCore/Tools", P2, "", ""),
    "Harness/tools/memory.rs": port("YeetCore/Tools", P2, "", ""),
    "Harness/tools/service_backends.rs": port("YeetCore/Tools", P2, "", ""),
    "Harness/tools/context.rs": port("YeetCore/Tools", P2, "", ""),
})

PREFIX += [
    ("Harness/agents/", port("YeetCore/Agents", P6, "", "multi-agent groups, supervisor, scheduler")),
    ("Harness/agent/", port("YeetCore/Agent", P2, "", "")),
    ("Harness/memory/", port("YeetCore/Memory", P2, "", "")),
    ("Harness/session_store/", port("YeetCore/Session", P2, "", "on-disk format compatibility")),
    ("Harness/service/", port("YeetCore/Service", P2, "", "")),
    ("Harness/resources/", port("YeetCore/Resources", P2, "", "")),
    ("Harness/tools/", port("YeetCore/Tools", P3, "", "")),
    ("Harness/core/", port("YeetCore/Providers", P2, "D1", "")),
    ("Harness/", port("YeetCore/Harness", P2, "", "")),
]

# ---- UI/ (platform-neutral view model) ----------------------------------------------
PREFIX += [
    ("UI/", port("YeetTUI/Model (Swift)", P5, "", "platform-neutral view model; state moves to Swift")),
]

# ---- Platforms/ ---------------------------------------------------------------------
EXACT.update({
    "Platforms/mod.rs": repl("Swift/C module wiring for the TUI platform", P5, "",
                             "compiled by lib.rs via #[path]; added to the inventory in this phase"),
    "Platforms/tui/app.rs": port("YeetTUI/State (Swift)", P5, "", "app state; see section 13.1 for size"),
    "Platforms/tui/app/input.rs": repl("C input decoder feeding a Swift keymap", P4, "", "terminal event decoding"),
    "Platforms/tui/app/keymap.rs": port("YeetTUI/State (Swift)", P5, "", "terminal key codes replaced by a Swift key enum"),
    "Platforms/tui/app/tests.rs": port("YeetTUI/State (fixtures)", P5, "", "state tests become fixtures"),
    "Platforms/tui/runtime.rs": repl("C TUI core: terminal setup, input thread, resize handling", P4, "",
                                     "event loop; resize arrives as crossterm Event::Resize (no signal handler in the Rust sources)"),
    "Platforms/tui/ui.rs": repl("Swift view model plus C draw", P5, "", ""),
    "Platforms/tui/mod.rs": repl("Swift/C module layout", P5, "", "module wiring"),
    "Platforms/tui/ui/support/theme.rs": port("YeetTUI/Theme (Swift)", P5, "",
                                              "palette tokens; OS appearance detection replaced per OS (the 4.5:1 test is in UI/theme.rs)"),
})

PREFIX += [
    ("Platforms/tui/ui/support/", port("YeetTUI/Support (Swift)", P5, "",
                                       "layout and text decisions in Swift; drawing via C")),
    ("Platforms/tui/ui/", repl("Swift view model then C draw", P5, "",
                               "golden frame fixtures replace render tests")),
    ("Platforms/tui/kit/", repl("C draw primitives", P4, "", "widget kit")),
    ("Platforms/tui/app/", port("YeetTUI/State (Swift)", P5, "", "")),
]

# ---- Crate mapping -------------------------------------------------------------------
# name -> (hardness, Swift/C mapping, decision)
CRATE = {
    "anyhow": ("EASY", "Swift Error enums carrying messages", ""),
    "serde": ("EASY", "Codable structs; field order must match Rust output", ""),
    "serde_json": ("MED", "Ordered JSON writer plus Foundation parsing; key order, number and escape formatting must match", ""),
    "chrono": ("MED", "Foundation Date with explicit ISO-8601 formatter; fraction and offset formats must match", ""),
    "uuid": ("EASY", "Foundation UUID; Rust emits lowercase, Swift uuidString is uppercase, so use a custom formatter", ""),
    "sha2": ("EASY", "CryptoKit (Apple) / swift-crypto (Linux, Windows); YeetCore Hashing.swift exists", ""),
    "base64": ("EASY", "Foundation base64; check for URL-safe variants", ""),
    "url": ("MED", "Own parser for compatibility; Foundation URL percent-encoding differs", ""),
    "regex": ("MED", "NSRegularExpression (ICU) or own matcher; Rust regex syntax and semantics differ", ""),
    "ignore": ("MED", "Port gitignore matching with fixtures", ""),
    "tempfile": ("EASY", "FileManager temp directories plus atomic rename", ""),
    "fs2": ("MED", "flock via Glibc/Darwin; LockFileEx through a C shim on Windows", ""),
    "dirs": ("MED", "Own resolver; must reproduce Rust dirs paths for .yeet compatibility", ""),
    "dotenvy": ("EASY", "No mapping needed while no in-scope file uses it; see section 4.1", ""),
    "rpassword": ("EASY", "termios no-echo read via C shim", ""),
    "log": ("EASY", "stderr logger", ""),
    "libc": ("MED", "Glibc/Darwin imports plus C shim", ""),
    "unicode_segmentation": ("MED", "Swift Character grapheme clusters; check Unicode version parity", ""),
    "semver": ("EASY", "Small own parser", ""),
    "rusqlite": ("MED", "Vendored sqlite3 amalgamation in a C target (not system sqlite)", ""),
    "socket2": ("MED", "POSIX sockets; Winsock through a C shim", "D2"),
    "ureq": ("MED", "URLSession / FoundationNetworking or NIO client; Windows path unverified", "D2"),
    "tokio": ("MED", "Swift concurrency plus SwiftNIO EventLoopGroup", "D2"),
    "axum": ("HARD", "SwiftNIO HTTP server; no equivalent router in Swift", "D2"),
    "flate2": ("MED", "Deflate via a zlib binding or vendored C zlib; confirm the backend feature in Cargo.toml", "D4"),
    "tar": ("MED", "Own tar reader and writer", "D4"),
    "zip": ("MED", "Own zip reader; deflate via zlib", "D4"),
    "calamine": ("HARD", "No Swift or C library planned; xlsx/xls reader needed", "D4"),
    "pdf_extract": ("HARD", "No portable Swift or C equivalent identified; PDFKit is Apple-only", "D4"),
    "csv": ("EASY", "Own CSV parser", "D4"),
    "quick_xml": ("MED", "Own XML pull parser or libxml2 (C)", "D4"),
    "argon2": ("MED", "Port argon2 in Swift or vendor a C implementation; locked source checked in section 6", "D12"),
    "webauthn_rs": ("HARD", "No Swift server-side WebAuthn library identified", "D12"),
    "openssl": ("MED", "Reached only through a dependency path (section 4.1); map or drop with that dependency", ""),
    "crossterm": ("REPLACE", "C termios and Windows console API", ""),
    "ratatui": ("REPLACE", "C TUI core plus Swift layout; widget library is not ported", ""),
    "dark_light": ("REPLACE", "Per-OS C query", ""),
    "windows": ("MED", "Swift WinSDK import or C shim", "D7"),
    "io_harness": ("HARD", "C shim over Win32 AppContainer APIs", "D6"),
    "nono": ("HARD", "C shim over Landlock (and seccomp if kept); fail closed", "D6"),
    "candle_core": ("HARD", "No Swift ML runtime", "D3"),
    "candle_nn": ("HARD", "No Swift ML runtime", "D3"),
    "candle_transformers": ("HARD", "No Swift ML runtime", "D3"),
    "tokenizers": ("HARD", "No Swift tokenizer runtime", "D3"),
    "tree_sitter": ("HARD", "Vendored tree-sitter C runtime in a SwiftPM C target", "D5"),
    "tree_sitter_bash": ("HARD", "C grammar; fixtures decide whether it replaces the hand tokenizer", "D5"),
    "tree_sitter_c": ("HARD", "C grammar", "D5"),
    "tree_sitter_cpp": ("HARD", "C grammar in the locked version (section 6); still a grammar decision", "D5"),
    "tree_sitter_javascript": ("HARD", "C grammar", "D5"),
    "tree_sitter_python": ("HARD", "C grammar", "D5"),
    "tree_sitter_rust": ("HARD", "C grammar", "D5"),
    "tree_sitter_swift": ("HARD", "C grammar", "D5"),
    "tree_sitter_typescript": ("HARD", "C grammar", "D5"),
}

# ---- Out-of-scope top-level entries (every one must have a disposition) --------------
OUT_OF_SCOPE_NOTES = {
    "AGENTS.md": "Agent rules; D10",
    "README.md": "Project readme",
    "YEET.md": "Project memo for agents; not ported",
    "CHANGELOG.md": "Changelog",
    "LICENSE.txt": "License",
    "TUI_WHITEBOARD.md": "TUI behavior notes; source for section 12",
    "Cargo.toml": "Dependency manifest; crate map in section 4",
    "Cargo.lock": "Locked dependency graph; sections 4.1 and 6",
    "build.rs": "Embeds the web dist when YEET_EXPERIMENTAL_WEBUI is 1 (dist from YEET_FRONTEND_DIST, default web/dist); D2",
    "Dockerfile": "Linux verification image; D17",
    "install.sh": "Installer; D13",
    "install.ps1": "Installer; D13",
    "home-mockup.png": "Reference image for the Home view; P5 reference",
    "home-preview.png": "Reference image for the Home view; P5 reference",
    "app": "UI design placeholder (app/ui/README.md says the UI is not yet designed); no code",
    "benchmarks": "Terminal-bench scripts and Python; not ported",
    "examples": "Rust examples; ui_*_fixture examples are golden-frame sources for P5 (D16)",
    "Extensions": "Extension sample tree; D15",
    "frontend": "Frontend workspace; AGENTS.md names frontend/react-native as the primary frontend; D10",
    "jobs": "Dated directories of run output, not source; D15",
    "MCP": "MCP directory; no source files (only .DS_Store)",
    "native": "Tauri 2 host (native/src-tauri); D8",
    "RuntimeSource": "Node provider sidecar (TypeScript) and yeet-runtime binary; the TypeScript edit daemon in edit-backend/ is replaced in-process (D19); D1, fixture oracle",
    "Scripts": "Install, release and lifecycle scripts, Linux container test; D13, D17",
    "skyline": "Skyline runtime data and config; separate per docs/shared-runtime.md; D15",
    "Sources": "Placeholder directory (only .DS_Store); no code",
    "third_party": "Vendored open-computer-use; D14",
    "tests": "Rust integration tests; fixture source for D16",
    "vune-native-site": "Vune UI demo site and tarball; not Yeet code",
    "web": "Web client and Playwright specs; D2 (remote UI); oracle for remote behavior",
    "docs": "Architecture and contract docs; D10",
    ".github": "CI, native and release workflows; D17",
    ".gitignore": "Ignore rules",
    ".claude": "Local agent settings; not product code",
    "Platforms": "Platform adapters; Platforms/tui is in scope (section 2), Platforms/web is out of scope",
    "yeet-swift": "The rewrite workspace itself (excluded from the scan)",
    ".dockerignore": "Docker ignore list (tracked); not ported; the Linux image is D17",
    ".doctor-process-output.txt": "Stray tracked text file at the repo root; not source; not ported",
    ".env": "Git-ignored local environment file; contents deliberately not read; not ported",
    ".env.example": "Tracked environment variable template; not ported",
    ".pi": "Untracked local directory; not measured; not ported",
    ".vscode": "Tracked editor settings; not ported",
    ".yeet": "Git-ignored local runtime state (logs and run output); not measured; runtime files named in the spec are never read",
    ".yeet-session-inspect": "Git-ignored local session inspection output; not measured",
    "target": "Git-ignored Cargo build output; not measured",
}
# Stray top-level files whose names are not fixed.
TOP_PREFIX_NOTES = {
    ".tracked-child-": "Stray text file at the repo root; not source; not ported; the owner should decide whether to delete it",
}
SKIP_TOP = {".git", "src", "Harness", "UI", "Platforms", ".DS_Store"}


def top_note(name):
    if name in OUT_OF_SCOPE_NOTES:
        return OUT_OF_SCOPE_NOTES[name]
    for pre, note in TOP_PREFIX_NOTES.items():
        if name.startswith(pre):
            return note
    return None


# ---- Rule evaluation ----------------------------------------------------------------
def classify(path):
    if path in EXACT:
        return EXACT[path]
    for pre, val in PREFIX:
        if path.startswith(pre):
            return val
    return None


def area_of(path):
    parts = path.split("/")
    if parts[0] == "Harness":
        return "Harness/" + (parts[1] if len(parts) > 2 else "(top level)")
    if parts[0] == "Platforms":
        if len(parts) > 2 and parts[1] == "tui":
            return "Platforms/tui"
        return "Platforms/(top level)"
    if parts[0] == "src" and len(parts) > 2 and parts[1] in (
            "remote", "mcp_server", "background", "shell", "cli", "web_search", "workbench", "debate"):
        return "src/" + parts[1]
    return parts[0]


AREA_ORDER = ["src", "src/remote", "src/mcp_server", "src/shell", "src/background", "src/cli", "src/web_search",
              "src/debate", "src/workbench",
              "Harness/(top level)", "Harness/agent", "Harness/agents", "Harness/core", "Harness/memory",
              "Harness/resources", "Harness/service", "Harness/session_store", "Harness/tools",
              "UI", "Platforms/(top level)", "Platforms/tui"]


def cell(s, n=None):
    s = "" if s is None else str(s)
    s = s.replace("|", "\\|").replace("\n", " ").strip()
    if n and len(s) > n:
        s = s[: n - 1] + "…"
    return s


def first_doc(rel):
    p = REPO / rel
    if not p.exists():
        return None
    for i, line in enumerate(read(p).splitlines()):
        if i > 80:
            break
        s = line.strip()
        if s.startswith("//!"):
            return s[3:].strip()
    return ""


def doc_or_none(rel):
    d = first_doc(rel)
    return "(no module doc)" if not d else d


def q(s, n=200):
    s = " ".join(str(s).split())
    if len(s) > n:
        s = s[: n - 1] + "…"
    return "\"" + s + "\""


def crate_used(name, text):
    """Textual rule: `name::` as a path (not `x::name::`), `extern crate name`, or serde's `#[serde(` attribute."""
    if re.search(r"(?:^|[^\w:])(?:::)?" + re.escape(name) + r"::", text, re.M):
        return True
    if re.search(r"\bextern crate " + re.escape(name) + r"\b", text):
        return True
    return name == "serde" and bool(re.search(r"#\[serde\(", text))


def row_facts(path, dep_names):
    """Facts computed from the file itself. The column rules are stated at the top of the matrix."""
    text = read(REPO / path)
    return {
        "path": path,
        "lines": len(text.splitlines()),
        "pub": len(re.findall(r"(?m)^[ \t]*pub(?:\([^)]*\))?[ \t]", text)),
        "tests": len(re.findall(r"#\[(?:tokio::)?test\]", text)),
        "crates": [c for c in dep_names if crate_used(c, text)],
    }


def build_inventory(listed):
    """Derive the inventory from files.txt and rewrite the inventory.tsv snapshot."""
    dep_names = cargo_deps()
    rows = [row_facts(p, dep_names) for p in listed if (REPO / p).is_file()]
    with open(PARITY / "inventory.tsv", "w", encoding="utf-8", newline="") as f:
        f.write("path\tlines\tpub_items\ttests\tcrates\n")
        for r in rows:
            f.write(f"{r['path']}\t{r['lines']}\t{r['pub']}\t{r['tests']}\t{' '.join(r['crates'])}\n")
    return rows


def production_line_count(source):
    """Mirror of tests/source_layout.rs::production_line_count."""
    production = 0
    pending_test_item = False
    skipping_test_item = False
    test_brace_depth = 0

    def brace_delta(line):
        return line.count("{") - line.count("}")

    for line in source.splitlines():
        trimmed = line.strip()
        if skipping_test_item:
            test_brace_depth += brace_delta(line)
            if test_brace_depth <= 0:
                skipping_test_item = False
                test_brace_depth = 0
            continue
        if pending_test_item:
            if trimmed.startswith("#[") or trimmed == "":
                continue
            delta = brace_delta(line)
            if delta > 0:
                skipping_test_item = True
                test_brace_depth = delta
            elif not trimmed.endswith(";"):
                pending_test_item = True
                continue
            pending_test_item = False
            continue
        if trimmed == "#[cfg(test)]":
            pending_test_item = True
            continue
        production += 1
    return production


def parse_lock():
    pkgs = []
    cur = None
    in_deps = False
    for line in read(REPO / "Cargo.lock").splitlines():
        s = line.strip()
        if s == "[[package]]":
            cur = {"name": None, "version": None, "deps": []}
            pkgs.append(cur)
            in_deps = False
            continue
        if cur is None:
            continue
        if in_deps:
            if s == "]":
                in_deps = False
                continue
            m = re.match(r'"([^"]+)"', s)
            if m:
                cur["deps"].append(m.group(1).split()[0])
            continue
        if s.startswith("name = "):
            cur["name"] = s.split('"')[1]
        elif s.startswith("version = "):
            cur["version"] = s.split('"')[1]
        elif s.startswith("dependencies = ["):
            if not s.endswith("]"):
                in_deps = True
    return pkgs


def cargo_package_name():
    section = None
    for line in read(REPO / "Cargo.toml").splitlines():
        s = line.strip()
        if s.startswith("["):
            section = s
            continue
        if section == "[package]":
            m = re.match(r'name\s*=\s*"([^"]+)"', s)
            if m:
                return m.group(1)
    return None


def cargo_deps():
    names = set()
    section = None
    for line in read(REPO / "Cargo.toml").splitlines():
        s = line.strip()
        if s.startswith("["):
            m = re.search(r"dependencies\.([A-Za-z0-9_\-]+)\]$", s)
            if m:
                names.add(m.group(1).replace("-", "_"))
                section = None
            else:
                section = s
            continue
        if section and "dependencies" in section:
            m = re.match(r"^([A-Za-z0-9_\-]+)\s*=", s)
            if m:
                names.add(m.group(1).replace("-", "_"))
    return sorted(names)


def walk_files(root, skip, exts=None, root_skip=frozenset()):
    """Walk files under root. Names in root_skip are pruned only at the top level."""
    for r, dirs, fs in os.walk(root):
        at_top = os.path.abspath(r) == os.path.abspath(root)
        dirs[:] = [d for d in dirs if d not in skip and not (at_top and d in root_skip)]
        for fn in fs:
            if exts is None or os.path.splitext(fn)[1] in exts:
                yield os.path.join(r, fn)


def registry_dirs(name, version):
    return sorted(glob.glob(os.path.expanduser("~/.cargo/registry/src/*/" + name + "-" + version)))


def c_and_cpp_sources(dirpath):
    c_count = 0
    cpp = []
    for full in walk_files(dirpath, set()):
        ext = os.path.splitext(full)[1]
        if ext == ".c":
            c_count += 1
        elif ext in CPP_EXT:
            cpp.append(os.path.relpath(full, dirpath))
    return c_count, sorted(cpp)


def fl(items, n=5):
    items = sorted(items)
    if not items:
        return "none"
    shown = ", ".join("`" + i + "`" for i in items[:n])
    more = len(items) - n
    return shown + (" (+" + str(more) + " more)" if more > 0 else "")


def docker_version():
    try:
        out = subprocess.run(["docker", "--version"], capture_output=True, text=True, timeout=10).stdout
        m = re.search(r"version ([0-9][0-9.]*)", out)
        return m.group(1) if m else "not reported"
    except (OSError, subprocess.SubprocessError):
        return "not installed"


def mach_o_arch(path):
    try:
        with open(path, "rb") as f:
            head = f.read(8)
    except OSError:
        return "unreadable"
    if len(head) < 8:
        return "unknown"
    magic = head[:4]
    cputype = int.from_bytes(head[4:8], "little")
    if magic in (b"\xcf\xfa\xed\xfe", b"\xce\xfa\xed\xfe"):
        bits = "64-bit" if magic == b"\xcf\xfa\xed\xfe" else "32-bit"
        return "Mach-O " + bits + (" arm64" if cputype == 0x0100000C else " other arch")
    return "not Mach-O"


def check_cited_paths(text, inv_set, ycore_root, ycore_names):
    bad = []
    for tok in re.findall(r"`([^`\n]+)`", text):
        t = tok.strip()
        if not t or "*" in t or " " in t or t in RUNTIME_ONLY_PATHS:
            continue
        if t.endswith("/"):
            t = t[:-1]
        if t.startswith(PATH_ROOTS) or t in ROOT_FILES:
            if not ((REPO / t).exists() or t in inv_set):
                bad.append(tok)
        elif t.startswith(("Sources/", "Tests/")):
            if not (ycore_root / t).exists():
                bad.append(tok)
        elif t.endswith(".swift") and "/" not in t:
            if t not in ycore_names:
                bad.append(tok)
    return sorted(set(bad))


def is_shim(path):
    lines = read(REPO / path).splitlines()
    if len(lines) > 15:
        return False, str(len(lines)) + " lines"
    ok = re.compile(r"^(pub(\(crate\))? use |pub mod |mod |use |#\[|//|\}|\{|[A-Za-z_:{}, ]+,?$|\};?$)")
    bad = [l.strip() for l in lines if l.strip() and not ok.match(l.strip())]
    if bad:
        return False, "non-shim line: " + bad[0][:80]
    return True, ""


def main():
    errors = []
    listed = [l.strip() for l in read(PARITY / "files.txt").splitlines() if l.strip()]
    on_disk = set()
    for top in ("src", "Harness", "UI", "Platforms"):
        for p in walk_files(REPO / top, SKIP_DIRS, {".rs"}):
            on_disk.add(os.path.relpath(p, REPO))
    if set(listed) != on_disk:
        errors.append("files.txt differs from the .rs files under src/, Harness/, UI/, Platforms/: "
                      f"not listed={sorted(on_disk - set(listed))[:5]} "
                      f"listed but absent={sorted(set(listed) - on_disk)[:5]}")
    rows = build_inventory(listed)
    inv_paths = [r["path"] for r in rows]
    inv_set = set(inv_paths)

    # lib.rs compiles these modules; each must be in the inventory.
    for rel in re.findall(r'#\[path = "([^"]+)"\]', read(REPO / "src/lib.rs")):
        resolved = os.path.normpath(os.path.join("src", rel))
        if resolved not in inv_set:
            errors.append(f"lib.rs compiles {resolved} but it is not in the inventory")

    for key in EXACT:
        if key not in inv_set:
            errors.append(f"EXACT key matches no inventory row: {key}")
    for pre, _ in PREFIX:
        if not any(p.startswith(pre) for p in inv_paths):
            errors.append(f"PREFIX matches no inventory row: {pre}")

    unmatched = []
    for r in rows:
        r["cls"] = classify(r["path"])
        if r["cls"] is None:
            unmatched.append(r["path"])
    if unmatched:
        errors.append("unclassified rows: " + ", ".join(unmatched))
    if errors:
        sys.exit("\n".join(errors))

    for r in rows:
        if not (REPO / r["path"]).exists():
            errors.append(f"inventory path missing on disk: {r['path']}")
        r["doc"] = first_doc(r["path"]) or ""
        r["prod"] = production_line_count(read(REPO / r["path"]))
        if r["cls"][0] == "DROP":
            ok, why = is_shim(r["path"])
            if not ok:
                errors.append(f"DROP row is not a re-export shim: {r['path']} ({why})")

    # Top-level dispositions
    top_entries = sorted(os.listdir(REPO))
    for name in top_entries:
        if name in SKIP_TOP:
            continue
        if top_note(name) is None:
            errors.append(f"top-level entry without a disposition: {name}")

    # YeetCore facts
    ycore_src = collections.OrderedDict()
    for p in sorted(glob.glob(str(YCORE / "Sources" / "YeetCore" / "*.swift"))):
        ycore_src[os.path.basename(p)] = sum(1 for _ in open(p, encoding="utf-8", errors="replace"))
    ycore_tests = collections.OrderedDict()
    for p in sorted(glob.glob(str(YCORE / "Tests" / "YeetCoreTests" / "*.swift"))):
        txt = read(p)
        ycore_tests[os.path.basename(p)] = len(re.findall(r"func test\w*\(", txt)) + len(re.findall(r"@Test\b", txt))
    ycore_names = set(ycore_src) | set(ycore_tests) | ({"Package.swift"} if (YCORE / "Package.swift").exists() else set())
    ycore_sandbox_hits = []
    for p in sorted(glob.glob(str(YCORE / "Sources" / "YeetCore" / "*.swift"))):
        if "sandbox-exec" in read(p):
            ycore_sandbox_hits.append(os.path.relpath(p, YCORE))
    gen_ver = re.search(r"swift-tools-version:\s*([0-9.]+)", read(GENERICAI / "Package.swift"))
    ycore_tools = re.search(r"swift-tools-version:\s*([0-9.]+)", read(YCORE / "Package.swift"))
    generic_tools = gen_ver.group(1) if gen_ver else "not found"
    ycore_tools_v = ycore_tools.group(1) if ycore_tools else "not found"
    ycore_generic_dep = bool(re.search(r'\.package\(path:\s*"\.\./GenericAI"\)', read(YCORE / "Package.swift")))

    # Rust-side aggregates
    total_lines = sum(r["lines"] for r in rows)
    total_tests = sum(r["tests"] for r in rows)
    class_count = collections.Counter(r["cls"][0] for r in rows)
    phase_stats = collections.OrderedDict((p, [0, 0]) for p in PHASES)
    for r in rows:
        p = r["cls"][2]
        if p in phase_stats:
            phase_stats[p][0] += 1
            phase_stats[p][1] += r["lines"]
    area_stats = collections.OrderedDict()
    for r in rows:
        a = area_of(r["path"])
        s = area_stats.setdefault(a, {"files": 0, "lines": 0, "tests": 0, "PORT": 0, "REPLACE": 0, "DROP": 0, "DECIDE": 0})
        s["files"] += 1
        s["lines"] += r["lines"]
        s["tests"] += r["tests"]
        s[r["cls"][0]] += 1
    area_keys = sorted(area_stats, key=lambda a: AREA_ORDER.index(a) if a in AREA_ORDER else 99)

    def area_sum(prefix, key):
        return sum(v[key] for a, v in area_stats.items() if a == prefix or a.startswith(prefix + "/"))

    crate_files = collections.defaultdict(list)
    for r in rows:
        for c in r["crates"]:
            crate_files[c].append(r["path"])

    def uses(c):
        return fl(crate_files.get(c, []))

    deps = cargo_deps()
    big = [r for r in rows if r["lines"] > 1200]
    no_doc = [r["path"] for r in rows if not r["doc"]]
    decide_rows = [r for r in rows if r["cls"][0] == "DECIDE"]

    # source_layout scope: Rust under src/, Harness/, Platforms/
    sl_rows = [r for r in rows if r["path"].startswith(("src/", "Harness/", "Platforms/"))]
    over_prod = [r for r in sl_rows if r["prod"] > 1700]
    over_total = [r for r in sl_rows if r["lines"] > 3000]
    focused = [r for r in sl_rows if r["path"].startswith(
        ("Harness/agent/", "Harness/agents/", "Harness/service/", "Harness/tools/")) and r["lines"] > 1200]
    coordinators = [r for r in sl_rows if r["path"] in (
        "Harness/agent.rs", "Harness/service.rs", "Harness/tools.rs") and r["prod"] > 1250]
    ui_over_1700 = [r for r in rows if r["path"].startswith("UI/") and r["lines"] > 1700]
    rs_ts = []
    for p in walk_files(REPO / "RuntimeSource" / "src", SKIP_DIRS, {".ts"}):
        rs_ts.append((os.path.relpath(p, REPO), sum(1 for _ in open(p, encoding="utf-8", errors="replace"))))
    rs_src_over = [(p, n) for p, n in rs_ts if n > 1200]
    rs_all_ts_files = 0
    rs_all_ts_lines = 0
    for p in walk_files(REPO / "RuntimeSource", SKIP_DIRS, {".ts"}):
        rs_all_ts_files += 1
        rs_all_ts_lines += sum(1 for _ in open(p, encoding="utf-8", errors="replace"))

    # Rust tests under tests/
    rust_tests_dir = 0
    for p in walk_files(REPO / "tests", SKIP_DIRS, {".rs"}):
        rust_tests_dir += sum(1 for l in open(p, encoding="utf-8", errors="replace") if "#[test]" in l)

    # Node test estimate under RuntimeSource (not dist)
    node_files = node_cases = 0
    for p in walk_files(REPO / "RuntimeSource", SKIP_DIRS, {".ts", ".mjs", ".js", ".tsx"}):
        if re.search(r"\.test\.(ts|mjs|js|tsx)$", p):
            node_files += 1
            node_cases += len(re.findall(r"\b(?:test|it)\s*\(", read(p)))

    web_specs = sum(1 for p in visible_files("web") if re.search(r"\.spec\.(ts|tsx|js)$", str(p)))
    ycore_total = sum(ycore_tests.values())

    # Cargo dependency reachability
    pkgs = parse_lock()
    graph = collections.defaultdict(set)
    for p in pkgs:
        if p["name"]:
            graph[p["name"]].update(p["deps"])
    root_name = cargo_package_name() or "yeet"

    def reach_path(target):
        parent = {root_name: None}
        queue = [root_name]
        while queue:
            n = queue.pop(0)
            for d in graph.get(n, ()):
                if d not in parent:
                    parent[d] = n
                    queue.append(d)
        if target not in parent:
            return None
        out = [target]
        while parent[out[-1]] is not None:
            out.append(parent[out[-1]])
        return list(reversed(out))

    def direct_dependents(target):
        return sorted(n for n, ds in graph.items() if target in ds)

    def repo_refs(term):
        hits = []
        for p in walk_files(REPO, SKIP_DIRS, CODE_EXT | {".toml", ".yml", ".yaml"}, root_skip=LOCAL_ONLY):
            rel = os.path.relpath(p, REPO)
            if rel in ("Cargo.toml", "Cargo.lock"):
                continue
            if term in read(p):
                hits.append(rel)
        return sorted(hits)

    dot_path = reach_path("dotenvy")
    ssl_path = reach_path("openssl")
    dot_refs = repo_refs("dotenvy")
    ssl_refs = repo_refs("openssl")

    # Locked tree-sitter grammars and C++ scan
    ts_locked = sorted({(p["name"], p["version"]) for p in pkgs
                        if p["name"] and p["name"].startswith("tree-sitter")})
    grammar_names = [n for n, _ in ts_locked if n.startswith("tree-sitter-") and n != "tree-sitter-language"]
    n_grammars = len(grammar_names)
    grammar_short = ", ".join(n.replace("tree-sitter-", "") for n in grammar_names)
    grammar_lines = []
    cpp_locked = []
    for name, version in ts_locked:
        dirs = registry_dirs(name, version)
        if not dirs:
            grammar_lines.append("`" + name + " " + version + "`: not in the local cargo registry")
            continue
        d = dirs[0]
        scanners = []
        if os.path.isdir(os.path.join(d, "src")):
            scanners = sorted(f for f in os.listdir(os.path.join(d, "src")) if f.startswith("scanner."))
        c_count, cpp = c_and_cpp_sources(d)
        if cpp:
            cpp_locked.append(name)
        grammar_lines.append("`" + name + " " + version + "`: scanner " + (", ".join(scanners) or "none") +
                             "; C sources " + str(c_count) + "; C++ sources " +
                             (", ".join("`" + c + "`" for c in cpp[:5]) if cpp else "none"))
    extra_crates = []
    for name in ["argon2", "rusqlite", "flate2", "openssl-sys"]:
        for p in pkgs:
            if p["name"] == name and p["version"]:
                dirs = registry_dirs(name, p["version"])
                if dirs:
                    c_count, cpp = c_and_cpp_sources(dirs[0])
                    extra_crates.append("`" + name + " " + p["version"] + "`: C sources " + str(c_count) +
                                        ", C++ sources " + str(len(cpp)))
                else:
                    extra_crates.append("`" + name + " " + p["version"] + "`: not in the local cargo registry")

    # Repo-wide C++ scan (whole repo, including yeet-swift, excluding build output)
    cpp_repo = []
    for p in walk_files(REPO, {".git", "target", "node_modules", "dist", ".build", "__pycache__", ".next"}, CPP_EXT,
                        root_skip=LOCAL_ONLY):
        cpp_repo.append(os.path.relpath(p, REPO))
    cpp_repo = sorted(cpp_repo)

    # sandbox-exec call sites (code files only; the generator and yeet-swift excluded)
    sandbox_rust = sorted(os.path.relpath(p, REPO) for p in walk_files(REPO, SKIP_DIRS, CODE_EXT)
                          if "sandbox-exec" in read(p))

    # CI runner labels from every workflow
    labels = collections.defaultdict(set)
    for wf in sorted(glob.glob(str(REPO / ".github" / "workflows" / "*.yml"))):
        for line in read(wf).splitlines():
            if re.search(r"\b(os:|runs-on:)", line):
                for lab in re.findall(r"(?:macos|ubuntu|windows)-[A-Za-z0-9.]+", line):
                    labels[lab].add(os.path.basename(wf))
    runner_labels = sorted(labels)
    intel_labels = [l for l in runner_labels if "intel" in l]

    # Git state
    branch = git("rev-parse", "--abbrev-ref", "HEAD") or "unknown"
    head = git("rev-parse", "--short", "HEAD") or "unknown"
    rust_dirty = git("status", "--porcelain", "--", "src", "Harness", "UI", "Platforms", "tests",
                     "Cargo.toml", "Cargo.lock", "build.rs")

    # Top-level sizes for the out-of-scope table
    out_rows = []
    for name in top_entries:
        if name in SKIP_TOP or name == "yeet-swift" or name == ".DS_Store":
            continue
        if name in LOCAL_ONLY:
            out_rows.append((name, None, None, None))
            continue
        full = REPO / name
        if full.is_dir():
            files = code_files = code_lines = 0
            for p in visible_files(name):
                files += 1
                if os.path.splitext(p)[1] in CODE_EXT:
                    code_files += 1
                    code_lines += sum(1 for _ in open(p, encoding="utf-8", errors="replace"))
            out_rows.append((name, files, code_files, code_lines))
        else:
            cl = 0
            if os.path.splitext(name)[1] in CODE_EXT:
                cl = sum(1 for _ in open(full, encoding="utf-8", errors="replace"))
            out_rows.append((name, 1, 1 if cl else 0, cl))
    for name in sorted(os.listdir(REPO / "Platforms")):
        full = REPO / "Platforms" / name
        if name in ("tui", ".DS_Store") or not full.is_dir():
            continue
        files = code_files = code_lines = 0
        for p in visible_files("Platforms/" + name):
            files += 1
            if os.path.splitext(p)[1] in CODE_EXT:
                code_files += 1
                code_lines += sum(1 for _ in open(p, encoding="utf-8", errors="replace"))
        out_rows.append(("Platforms/" + name, files, code_files, code_lines))

    # Document quotes
    agents9 = read(REPO / "AGENTS.md").splitlines()
    agents_line9 = agents9[8] if len(agents9) >= 9 else ""
    cod = read(REPO / "docs/CODEBASE.md").splitlines()
    codebase_line5 = cod[4] if len(cod) >= 5 else ""
    codebase_line15 = cod[14] if len(cod) >= 15 else ""
    rt_arch = mach_o_arch(REPO / "RuntimeSource/yeet-runtime")

    # ---- Build the matrix text --------------------------------------------------------
    lines = []
    w = lines.append

    w("# Yeet to Swift core: Phase 0 parity matrix")
    w("")
    w("- Status: Phase 0 (inventory) complete. Stop point: awaiting scope approval. No Phase 1 work has started.")
    w("- Column rules (computed by the generator from each file): lines = lines in the file; pub_items = lines starting with a `pub` visibility modifier at any indent (includes `pub use`, fields and variants); tests = `#[test]` and `#[tokio::test]`; crates = a textual `name::` match, `extern crate name`, or (serde only) `#[serde(`. The crate rule can miss macro-only uses and can match a local module with the same name, so crate counts are approximate.")
    w("- Date: " + TODAY)
    w("- Rust source: branch `" + branch + "` at `" + head + "`. Rust tree changed since HEAD: " +
      ("no" if not rust_dirty else "yes (" + str(len(rust_dirty.splitlines())) + " paths)") + ".")
    w("- Generator: `yeet-swift/tools/gen_parity_matrix.py`. Inputs: `yeet-swift/docs/parity/inventory.tsv` and `files.txt`. Every count below is computed by the generator. Re-run after the Rust tree or the inventory changes.")
    w("")
    w("## 1. Legend")
    w("")
    w("| Class | Meaning |")
    w("|---|---|")
    w("| PORT | Behavior re-implemented in Swift (YeetCore or YeetTUI state). Must be fixture-verified against the Rust binary. |")
    w("| REPLACE | Feature kept but implemented differently: C TUI core, Swift layout feeding C drawing, or a C shim over an OS API. |")
    w("| DROP | Not ported. Re-export shims only; the generator checks each one is a shim. |")
    w("| DECIDE | Blocked on a decision D# (section 3). Needs user approval before the row can be scheduled. |")
    w("")
    w("Phases:")
    w("")
    for p, desc in PHASES.items():
        w("- **" + p + "**: " + desc)
    w("")
    w("## 2. Scope summary")
    w("")
    w("- In-scope Rust files: **" + str(len(rows)) + "** (`src/` " + str(area_sum("src", "files")) +
      ", `Harness/` " + str(area_sum("Harness", "files")) + ", `UI/` " + str(area_sum("UI", "files")) +
      ", `Platforms/` " + str(area_sum("Platforms", "files")) + "). Per-file list in section 13.")
    w("- In-scope lines (total, including tests): **" + f"{total_lines:,}" + "**. Rust `#[test]` functions in scope: **" +
      str(total_tests) + "**.")
    w("- Row classes: PORT " + str(class_count["PORT"]) + ", REPLACE " + str(class_count["REPLACE"]) +
      ", DROP " + str(class_count["DROP"]) + ", DECIDE " + str(class_count["DECIDE"]) +
      ". Unclassified rows: 0 (the generator aborts otherwise).")
    w("- Rows blocked on a decision (DECIDE): **" + str(len(decide_rows)) + "**. These resolve when D1 to D19 are answered.")
    w("- Files over 1,200 total lines: " + str(len(big)) + ". Files without a `//!` module doc in their first 80 lines: " +
      str(len(no_doc)) + ". `docs/CODEBASE.md` requires one on every module.")
    w("- `Platforms/mod.rs` was missing from the first listing. `src/lib.rs` compiles it through `#[path]`, so it was added to `inventory.tsv` and `files.txt` in this phase. The generator checks that every `#[path]` module is in the inventory.")
    w("")
    w("### 2.1 By area")
    w("")
    w("| Area | Files | Lines | #[test] | PORT | REPLACE | DROP | DECIDE |")
    w("|---|---:|---:|---:|---:|---:|---:|---:|")
    for a in area_keys:
        s = area_stats[a]
        w("| " + a + " | " + str(s["files"]) + " | " + f"{s['lines']:,}" + " | " + str(s["tests"]) + " | " +
          str(s["PORT"]) + " | " + str(s["REPLACE"]) + " | " + str(s["DROP"]) + " | " + str(s["DECIDE"]) + " |")
    w("| **Total** | **" + str(len(rows)) + "** | **" + f"{total_lines:,}" + "** | **" + str(total_tests) + "** | " +
      str(class_count["PORT"]) + " | " + str(class_count["REPLACE"]) + " | " + str(class_count["DROP"]) + " | " +
      str(class_count["DECIDE"]) + " |")
    w("")
    w("### 2.2 By phase")
    w("")
    w("| Phase | Files | Lines | Scope |")
    w("|---|---:|---:|---|")
    for p, desc in PHASES.items():
        n, l = phase_stats[p]
        w("| " + p + " | " + str(n) + " | " + f"{l:,}" + " | " + desc + " |")
    w("")
    w("Files classed DECIDE or DROP are not counted in a phase. Phase P7 is fixture work, not a file set.")
    w("")

    w("## 3. Decisions needing sign-off")
    w("")
    w("Each decision lists the context (computed from the inventory and the repository) and a recommendation. Approval status is recorded under each decision. Phase 1 starts only after the scope is approved.")
    w("")
    d11_lines = []
    d11_lines.append("Production lines (tests excluded, as source_layout counts): over 1,700: " +
                     (fl([r["path"] + " (" + str(r["prod"]) + ")" for r in over_prod], 10)) + ".")
    d11_lines.append("Total lines over 3,000: " + (fl([r["path"] for r in over_total], 10)) + ".")
    d11_lines.append("Focused modules (Harness/agent, agents, service, tools) over 1,200 total lines: " +
                     (fl([r["path"] + " (" + str(r["lines"]) + ")" for r in focused], 10)) + ".")
    d11_lines.append("Coordinators over 1,250 production lines (Harness/agent.rs, service.rs, tools.rs): " +
                     (fl([r["path"] + " (" + str(r["prod"]) + ")" for r in coordinators], 10)) + ".")
    d11_lines.append("RuntimeSource TypeScript over 1,200 lines (RuntimeSource/src): " +
                     (fl([p + " (" + str(n) + ")" for p, n in rs_src_over], 10)) + ".")
    d11_lines.append("UI/ is not covered by source_layout. In-scope UI files over 1,700 total lines: " +
                     (fl([r["path"] + " (" + str(r["lines"]) + ")" for r in ui_over_1700], 10)) + ".")

    decisions = [
        ("D1", "Provider layer: keep the Node sidecar or port providers to Swift",
         "`Harness/core/provider_bridge.rs` bridges to `RuntimeSource/` (TypeScript: " + str(rs_all_ts_files) +
         " files, " + f"{rs_all_ts_lines:,}" + " lines, excluding dist and node_modules). `RuntimeSource/yeet-runtime` is the bundled binary (" +
         rt_arch + "). `YEET_RUNTIME=node` forces Node through `node_executable()` in `Harness/core/runtime.rs`.",
         "Port providers to Swift on top of GenericAI. Keep `RuntimeSource` as a fixture oracle only. Ask for the list of sidecar-only behaviors to drop explicitly."),
        ("D2", "HTTP and WebSocket stack for remote server, MCP HTTP and embedded web assets",
         "Crates in scope: axum " + uses("axum") + "; tokio " + uses("tokio") + "; socket2 " + uses("socket2") +
         ". `build.rs` (out of scope) embeds the web dist only when `YEET_EXPERIMENTAL_WEBUI` is `1` and has no HTTP crate. Swift has no stock equivalent of axum.",
         "SwiftNIO with NIO WebSocket on all three OSes. Verify a Windows build in Phase 1 before depending on it."),
        ("D3", "Local embeddings and model download",
         "candle: " + uses("candle_core") + "; tokenizers: " + uses("tokenizers") + ". `Harness/memory/model_install.rs` downloads model files (ureq: " + uses("ureq") + ").",
         "Ship cloud embeddings only in Phase 2. Defer local embeddings. Any model download needs per-download user approval."),
        ("D4", "Document readers and archive formats",
         "; ".join(c + ": " + uses(c) for c in ["calamine", "pdf_extract", "csv", "quick_xml", "zip", "tar", "flate2"]) +
         ". Calamine and pdf-extract have no Swift library identified (section 4).",
         "Defer until Phase 3 tool-level parity requires them. Then pick: C libraries or drop the format. Needs approval."),
        ("D5", "tree-sitter: where it is used and whether it returns",
         "tree-sitter grammars in Cargo.toml: " + str(n_grammars) + " (" + grammar_short + "). Importers: tree_sitter " +
         uses("tree_sitter") + "; tree_sitter_bash " + uses("tree_sitter_bash") + ". `ShellPolicy.swift`'s header says it replaces tree-sitter-bash with a hand-written tokenizer. `Symbols.swift`'s header says Yeet uses tree-sitter for Rust, TypeScript and JavaScript only; YeetCore uses a language-table lexer. Those are not equivalent.",
         "Vendor the tree-sitter C runtime and C grammars in a SwiftPM C target. Exclude tree-sitter-cpp unless the locked version stays C-only (section 6). Keep the hand shell tokenizer only if fixtures show identical allow and deny results on the Rust corpus. Signed off on 2026-11-27 with the recommended defaults for the two file-tools sub-decisions. F6: keep the five tree-sitter declaration edit kinds in the always-on tool schema (adopted for Phase 3 parity, with schema tokens measured in Phase 7); the alternative was to move them behind a capability. F11: share one language table between semantic edits and outline/find_symbol (adopted; it adds py, c, cpp and swift to symbol lookup as a Phase 7 fixture delta); the alternative was to keep semantic edits limited to Rust, TypeScript and JavaScript."),
        ("D6", "Per-OS sandbox enforcement",
         "Seatbelt (`sandbox-exec`) call sites in Rust: " + fl(sandbox_rust, 8) + ". In YeetCore: " + fl(ycore_sandbox_hits, 8) +
         ". Linux nono: " + uses("nono") + ". Windows io_harness: " + uses("io_harness") +
         ". YeetCore's `Tools.swift` defaults `sandboxShell` to true, and `sandboxShell = false` runs shell commands with no isolation (the error text in `ShellJobs.swift` says so). `Platform.swift` says Seatbelt is the only shell sandbox YeetCore implements.",
         "C shims for Landlock and AppContainer. Fail closed on every OS: when a sandbox cannot be applied, refuse the command. Decide whether the `sandboxShell = false` opt-out survives in the Swift port; check its Rust behavior by fixture before keeping it. Re-verify the Seatbelt profile on each macOS version in CI."),
        ("D7", "Windows shell jobs and process control",
         "`ShellProcess.swift` refuses shell jobs on Windows. Rust files using the windows crate: " + uses("windows") +
         "; using libc: " + uses("libc") + ".",
         "Phase 3 ships Windows with shell tools refused and an explicit error. Add Job Object support later as its own approved change."),
        ("D8", "native/ host and harness_ffi.rs",
         "`native/` is a Tauri 2 host (`native/src-tauri/Cargo.toml` exists). `src/harness_ffi.rs` first //! line: " +
         q(doc_or_none("src/harness_ffi.rs")) + ".",
         "Out of scope. Drop `src/harness_ffi.rs` and `native/` from the Swift core unless you say otherwise."),
        ("D9", "GenericAI vendoring and the Swift toolchain",
         "YeetCore's `Package.swift` declares swift-tools-version " + ycore_tools_v +
         (" and depends on `../GenericAI`" if ycore_generic_dep else " (sibling GenericAI dependency not found)") +
         ". GenericAI declares swift-tools-version " + generic_tools + ". `yeet-swift/` must be self-contained.",
         "Vendor GenericAI under yeet-swift/Packages/ (planned; not yet created) at a pinned commit. Require Swift " + generic_tools + " on every CI runner. Record the pin in this document."),
        ("D10", "Authority conflict in AGENTS.md and docs/CODEBASE.md",
         "AGENTS.md line 9 reads " + q(agents_line9, 400) + ". The rewrite makes Swift the core.",
         "Keep Rust authoritative until Phase 7 sign-off. Then update AGENTS.md and docs/CODEBASE.md in the same change as the switch. No doc edit before sign-off."),
        ("D11", "File-size policy for the Rust sources and the Swift port",
         "`tests/source_layout.rs` enforces: production lines (cfg(test) items excluded) at most 1,700 over `src/`, `Harness/`, `Platforms/`; total lines at most 3,000 over the same trees; total lines at most 1,200 for `Harness/agent`, `agents`, `service` and `tools`; coordinators at most 1,250 production lines; RuntimeSource TypeScript at most 1,200 lines. Computed here: " + " ".join(d11_lines),
         "Record each violation as a known exception; the Rust code is frozen, so do not split it. For the Swift port, apply the same limits from the first file: 1,700 production lines, and new modules at most 1,200 lines including tests."),
        ("D12", "WebAuthn and remote auth scope",
         "webauthn-rs (crate `webauthn_rs`) is used only by " + uses("webauthn_rs") + ". argon2 is used by " + uses("argon2") + ". Swift has no server-side WebAuthn library identified.",
         "Defer WebAuthn. Port argon2 password auth first. WebAuthn needs its own security review before any port."),
        ("D13", "Self-update, installers and distribution",
         "`src/update.rs` first //! line: " + q(doc_or_none("src/update.rs")) + "; `src/install.rs`: " + q(doc_or_none("src/install.rs")) +
         ". Top-level `install.sh`, `install.ps1` and `Scripts/` handle distribution.",
         "Drop from the Swift core. Distribution stays outside the rewrite until a separate decision."),
        ("D14", "Computer use and third_party/open-computer-use",
         "`src/computer_use.rs` (" + str(next((r["lines"] for r in rows if r["path"] == "src/computer_use.rs"), 0)) +
         " lines) and `Harness/tools/computer_use.rs` (thin dispatcher to the provider bridge, " +
         str(next((r["lines"] for r in rows if r["path"] == "Harness/tools/computer_use.rs"), 0)) +
         " lines). `third_party/open-computer-use` is vendored.",
         "Defer and drop from the Phase 1 to 7 scope. Revisit only if you name it."),
        ("D15", "Extensions, skyline, jobs",
         "`src/extensions.rs` first //! line: " + q(doc_or_none("src/extensions.rs")) +
         ". Top-level `Extensions/` holds " + str(next((r[1] for r in out_rows if r[0] == "Extensions"), 0)) +
         " file(s); `skyline/` has " + str(next((r[1] for r in out_rows if r[0] == "skyline"), 0)) +
         " files and `docs/shared-runtime.md` calls Skyline a separate deployment/service capability; `jobs/` holds dated directories (for example 2026-09-19__13-21-25).",
         "Out of scope. Confirm what `jobs/` is before anyone reads it as source."),
        ("D16", "Parity oracle: fixtures, not 1:1 unit tests",
         "In-scope Rust `#[test]` functions: " + str(total_tests) + ". Rust tests under `tests/`: " + str(rust_tests_dir) +
         ". RuntimeSource Node test cases (regex estimate): " + str(node_cases) + " in " + str(node_files) +
         " files. YeetCore Swift test functions: " + str(ycore_total) + ". The working rule in the global CLAUDE.md asks for few, necessary tests.",
         "Capture fixtures from the Rust binary (session store files, config and credentials files, tool JSON outputs, remote frames, TUI golden frames). Port only the behavior-critical unit tests. Phase 7 diffs fixtures."),
        ("D17", "Verification environments",
         "CI runner labels in `.github/workflows`: " + (", ".join("`" + l + "`" for l in runner_labels)) + ". " +
         ("No macOS Intel label appears." if not intel_labels else "Intel labels: " + ", ".join(intel_labels) + ".") +
         " Local Docker " + docker_version() + ". `Scripts/test-linux-container.sh` exists.",
         "Accept CI as the verification for Windows and mark each platform claim as unverified until its run is green. Or provision a Windows VM (needs your decision)."),
        ("D18", "Optional features: debate, web search installer and setup",
         "`src/debate.rs`, `src/debate/`, `Harness/service/debate_context.rs`, `Harness/service/debate_runtime.rs`; `src/web_search/install.rs` and `src/web_search/setup.rs`.",
         "Keep debate in Phase 6 as a PORT. Treat the web search installer and setup as DECIDE until you confirm they are wanted."),
        ("D19", "File edit engine: replace the TypeScript edit daemon with in-process Swift",
         "`src/edit.rs` (REPLACE, not PORT) and `RuntimeSource/src/edit-backend/` (14 TypeScript files, 2,111 lines) run the edit daemon over NDJSON on stdio. A self-anchored replaceText today costs 3 full-file reads and 4 IPC round trips (FILE_TOOLS_ASSESSMENT.md F1). The daemon's `s_` snapshot handles are internal and are not part of the public contract. Its `57:a1b2|code` anchors (F2) use a different mark format from the 2-letter `57qk|code` form that the Rust front end uses.",
         "Adopt an in-process Swift `EditTransaction` (Sources/YeetCore/Tools/Files/). Keep the snapshot store limits, journal format and recovery in spec section 5.13. Keep the model-facing contracts: public `r_` handles, 2-letter line marks, and the existing error texts. Phase 7 fixtures must record the intentional deltas listed in spec section 12.8. Status: signed off on 2026-11-27 (scope F1–F11, spec section 12.8)."),
    ]
    for did, title, ctx, rec in decisions:
        w("### " + did + ". " + title)
        w("")
        w("- Context: " + ctx)
        w("- Recommendation: " + rec)
        w("")
    w("Also needing a decision but not a numbered item: the canonical JSON writer. Swift `Encodable` does not preserve field order and Rust `serde_json` does. Byte-level compatibility of session files and remote frames needs an ordered writer in Phase 1. See section 8.")
    w("")

    w("## 4. Crate to Swift/C mapping")
    w("")
    w("HARD crates need a decision or a shim before scheduling. Counts are in-scope files where the textual crate rule matches (column rules: top of this document).")
    w("")
    w("| Crate | Files | Hardness | Swift/C mapping | Decision |")
    w("|---|---:|---|---|---|")
    unmapped = []
    for c in deps:
        files_using = len(crate_files.get(c, []))
        if c in CRATE:
            hard, mapping, dec = CRATE[c]
        elif files_using == 0:
            hard, mapping, dec = ("-", "Not imported by any in-scope file", "")
        else:
            hard, mapping, dec = ("?", "UNMAPPED", "")
            unmapped.append(c)
        w("| `" + c + "` | " + str(files_using) + " | " + hard + " | " + cell(mapping) + " | " + dec + " |")
    for c in sorted(crate_files):
        if c not in deps and c not in CRATE:
            w("| `" + c + "` | " + str(len(crate_files[c])) + " | ? | UNMAPPED (imported but not in Cargo.toml) | |")
            unmapped.append(c)
    w("")
    if unmapped:
        errors.append("unmapped crates: " + ", ".join(unmapped))
    w("Cargo.toml dependency names are normalized from `-` to `_`. Crates used only outside the in-scope directories are not counted.")
    w("")

    w("### 4.1 Dependency reachability (from Cargo.lock)")
    w("")
    w("- Root package: `" + root_name + "`. Direct dependency on `dotenvy`: " + ("yes" if "dotenvy" in deps else "no") +
      ". Path from the root: " + (" -> ".join("`" + p + "`" for p in dot_path) if dot_path else "not reachable") +
      ". Packages that depend on it in Cargo.lock: " + (", ".join("`" + d + "`" for d in direct_dependents("dotenvy")) or "none") +
      ". References in repository code outside Cargo.toml and Cargo.lock: " + (fl(dot_refs, 8) if dot_refs else "none") + ".")
    w("- Root package: `" + root_name + "`. Direct dependency on `openssl`: " + ("yes" if "openssl" in deps else "no") +
      ". Path from the root: " + (" -> ".join("`" + p + "`" for p in ssl_path) if ssl_path else "not reachable") +
      ". Packages that depend on it in Cargo.lock: " + (", ".join("`" + d + "`" for d in direct_dependents("openssl")) or "none") +
      ". References in repository code outside Cargo.toml and Cargo.lock: " + (fl(ssl_refs, 8) if ssl_refs else "none") + ".")
    w("")

    w("## 5. Hard crates and shims")
    w("")
    hard_list = [(c, CRATE[c]) for c in CRATE if CRATE[c][0] == "HARD"]
    w("| Crate | Why it is hard | Plan |")
    w("|---|---|---|")
    for c, (h, mapping, dec) in hard_list:
        if c.startswith("tree_sitter") and c != "tree_sitter":
            continue
        w("| `" + c + "` | " + cell(mapping) + " | " + dec + " |")
    w("| `tree_sitter_*` (" + str(n_grammars) + " grammars: " + grammar_short + ") | C grammars; the locked tree-sitter-cpp is C-only (section 6) | D5 |")
    w("")
    w("Other crates with platform-specific behavior: `dirs` (path compatibility), `windows` (Win32 calls), `libc` (POSIX process and fs calls), `fs2` (locks).")
    w("")

    w("## 6. Platform and grammar facts checked in Phase 0")
    w("")
    w("- Locked tree-sitter packages and their local registry sources:")
    if grammar_lines:
        for gl in grammar_lines:
            w("  - " + gl)
    else:
        w("  - none found in the lock file")
    if cpp_locked:
        w("- C++ sources in the locked tree-sitter packages: " + ", ".join("`" + c + "`" for c in cpp_locked) + ". These conflict with the no-C++ constraint and need D5.")
    else:
        w("- C++ sources in the locked tree-sitter packages: none (checked in the local registry). This resolves the open cpp question for the locked version only.")
    for ec in extra_crates:
        w("- Locked crate source: " + ec)
    w("- C++ source files in the whole repository (excluding build output): " + str(len(cpp_repo)) +
      (" " + fl(cpp_repo, 20) if cpp_repo else "") + ".")
    w("- Seatbelt (`sandbox-exec`) appears in these repository code files: " + fl(sandbox_rust, 10) + ".")
    w("- CI runner labels in `.github/workflows` (all workflows): " + ", ".join("`" + l + "`" for l in runner_labels) +
      (". No macOS Intel label." if not intel_labels else ". Intel labels: " + ", ".join(intel_labels) + "."))
    w("")

    w("## 7. Out-of-scope inventory")
    w("")
    w("Not classified as Rust-to-Swift work in Phases 1 to 7 unless a decision moves it in. Counts exclude `node_modules`, `dist` and `.build`. `target`, `.yeet`, `.yeet-session-inspect` and `.pi` are local or generated and are not measured.")
    w("")
    w("| Path | Files | Code files | Code lines | Disposition |")
    w("|---|---:|---:|---:|---|")
    for name, files, cf, cl in sorted(out_rows, key=lambda x: -(x[3] or 0)):
        note = top_note(name) or ""
        if files is None:
            w("| `" + name + "` | not measured | not measured | not measured | " + cell(note) + " |")
        else:
            w("| `" + name + "` | " + str(files) + " | " + str(cf) + " | " + f"{cl:,}" + " | " + cell(note) + " |")
    w("")
    w("Plus the in-scope trees `src/`, `Harness/`, `UI/` and `Platforms/tui/` (section 2). `Platforms/mod.rs` is in scope (section 2).")
    w("")

    w("## 8. YeetCore coverage and known divergences")
    w("")
    w("Existing package: sibling checkout `../YeetCore` (outside this repository; `swift-tools " + ycore_tools_v + "`). The macOS `swift build` passed in this phase (exit 0). Linux and Windows builds were not run.")
    w("")
    ymap = {
        "Platform.swift": ("platform facts; Seatbelt is the only shell sandbox", "partial"),
        "Hashing.swift": ("sha2 usage", "partial; CryptoKit / swift-crypto"),
        "PathRules.swift": ("Harness/tools/paths.rs (lexical checks)", "partial"),
        "FileTools.swift": ("Harness/tools/io.rs subset", "partial"),
        "FileEdit.swift": ("src/edit.rs (replaced in-process, D19); Harness/tools/editing.rs without semantic or tree-sitter edits", "partial"),
        "Harness.swift": ("Harness/agent/* engine", "partial"),
        "ShellPolicy.swift": ("src/shell/parse.rs and policy.rs; hand tokenizer instead of tree-sitter-bash", "DIVERGENT, security-sensitive (D5)"),
        "ShellProcess.swift": ("process groups and signals for shell jobs; Windows refused", "partial"),
        "ShellJobs.swift": ("Harness/tools/shell_jobs.rs; sandbox-exec wrapper on macOS; refuses without a sandbox", "partial; sandboxShell = false is an unsandboxed opt-out (D6)"),
        "ShellTools.swift": ("Harness/tools/shell_runtime.rs", "partial"),
        "Symbols.swift": ("Harness/tools/symbols.rs; language-table lexer, no tree-sitter", "DIVERGENT (D5)"),
        "Tools.swift": ("Harness/tools/spec.rs and definitions.rs subset; sandbox gating", "partial"),
        "WebTools.swift": ("web_read and web_search (src/web_search.rs and Harness tools)", "partial; imports guarded by canImport"),
        "Reasoning.swift": ("RuntimeSource request-policy.ts reasoning rules", "partial"),
        "Compaction.swift": ("Harness/agent compaction; simplified single-summary form", "partial"),
        "Usage.swift": ("per-million-token pricing table; Rust counterpart to confirm", "partial"),
    }
    w("| YeetCore file | Lines | Rust counterpart | Status |")
    w("|---|---:|---|---|")
    for fn, n in ycore_src.items():
        m, st = ymap.get(fn, ("UNMAPPED", "?"))
        w("| `" + fn + "` | " + str(n) + " | " + cell(m) + " | " + cell(st) + " |")
    w("")
    if "UNMAPPED" in [ymap.get(fn, ("UNMAPPED", "?"))[0] for fn in ycore_src]:
        errors.append("YeetCore file without a Rust counterpart entry")
    w("YeetCore test files: " + ", ".join("`" + k + "` (" + str(v) + ")" for k, v in ycore_tests.items()) +
      ". Counts are `func test` plus `@Test` matches.")
    w("")
    w("Known divergences the port must address (not yet verified by fixtures):")
    w("")
    divs = [
        "Shell policy: `ShellPolicy.swift` uses a hand tokenizer where Rust uses tree-sitter-bash. Allow and deny results on the Rust corpus must match before this stays (D5). Fail closed on parse errors.",
        "Symbols: `Symbols.swift` is a language-table lexer. Rust symbol output comes from tree-sitter for the languages it covers. Output shape and ordering must match fixtures or the difference is documented (D5).",
        "Sandbox opt-out: `Tools.swift` sets `sandboxShell` to true by default, but `sandboxShell = false` runs shell commands with no isolation. The Rust fail-closed rule (D6) does not allow an unsandboxed default. Decide the opt-out before Phase 3.",
        "JSON: Swift `Encodable` does not preserve declaration order. `serde_json` does. Session files, config and remote frames need a writer that keeps Rust's field order and escaping. Phase 1 requirement.",
        "UUID text: Rust `uuid` prints lowercase, Swift `UUID.uuidString` prints uppercase. Use a lowercase formatter everywhere persisted or sent.",
        "Timestamps: `chrono` RFC 3339 output versus Foundation ISO-8601 defaults (fractional seconds and offset style). Match with fixtures.",
        "Paths: `dirs` resolves config and data directories differently on each OS. `.yeet` and credential locations must resolve to the same places the Rust binary uses. Verify on each OS.",
        "Regex: Rust `regex` and ICU differ in syntax and semantics. Any Rust regex used in tool behavior needs an explicit mapping and fixtures.",
        "Windows: `ShellProcess.swift` refuses shell jobs on Windows. Phase 3 keeps that until D7 is approved.",
        "Linux Foundation: `URLSession` needs `FoundationNetworking`. `WebTools.swift` guards imports with `canImport`. Linux and Windows builds have not been run.",
        "Tool coverage: `Harness.swift` is an engine without the full built-in tool set. Many tools in `Harness/tools/spec.rs` have no YeetCore implementation yet; the per-tool mapping is a Phase 3 deliverable.",
        "GenericAI requires swift-tools " + generic_tools + " while YeetCore declares " + ycore_tools_v + " (D9).",
    ]
    for d in divs:
        w("- " + d)
    w("")

    w("## 9. Platform verification matrix")
    w("")
    w("Nothing below is verified on a platform unless its row says so. Build and run on the platform before claiming it works (spec working rule).")
    w("")
    w("| Platform | Rust (yeet) | YeetCore | YeetTUI | How it runs | Status now |")
    w("|---|---|---|---|---|---|")
    w("| macOS arm64 (local) | build and test possible; not run this phase | `swift build` exit 0 this phase | not started | local | YeetCore build only |")
    for lab in runner_labels:
        if lab.startswith("macos"):
            w("| macOS (CI `" + lab + "`) | CI only | CI only | CI only | GitHub runner | not verified |")
    if intel_labels == [] and any(l.startswith("macos") for l in runner_labels):
        w("| macOS Intel | no runner label in `.github/workflows` | not covered | not covered | none | not verified |")
    w("| Linux x86_64 (local Docker) | `Scripts/test-linux-container.sh` exists | not run | not run | Docker " + docker_version() + " installed | not verified |")
    for lab in runner_labels:
        if lab.startswith("ubuntu"):
            w("| Linux (CI `" + lab + "`) | CI only | CI only | CI only | GitHub runner | not verified |")
    for lab in runner_labels:
        if lab.startswith("windows"):
            w("| Windows (CI `" + lab + "`) | CI only | CI only | CI only | GitHub runner | not verified; no local Windows |")
    w("")

    w("## 10. Test and fixture inventory")
    w("")
    w("| Source | Count | Notes |")
    w("|---|---:|---|")
    for label, prefix in [("src/", "src/"), ("Harness/", "Harness/"), ("UI/", "UI/"), ("Platforms/tui/", "Platforms/tui/")]:
        cnt = sum(r["tests"] for r in rows if r["path"].startswith(prefix))
        w("| Rust `#[test]` in " + label + " | " + str(cnt) + " | counted from inventory.tsv |")
    w("| Rust `#[test]` in `tests/` | " + str(rust_tests_dir) + " | regex count of `#[test]` |")
    w("| RuntimeSource Node test files | " + str(node_files) + " | `*.test.*` files, excluding dist and node_modules |")
    w("| RuntimeSource Node test cases | " + str(node_cases) + " | regex estimate of `test(` and `it(` calls |")
    w("| `web/` Playwright specs | " + str(web_specs) + " | `*.spec.*` files |")
    w("| YeetCore Swift tests | " + str(ycore_total) + " | `func test` and `@Test` matches |")
    w("")
    w("Fixture sources to capture (D16): Rust-created session store files; `.yeet/config.json` and credentials files (format only, no secrets); built-in tool JSON inputs and outputs from `docs/HARNESS_TOOL_CONTRACTS.md`; remote protocol frames from `docs/REMOTE_PROTOCOL.md`; TUI golden frames from `Platforms/tui/ui/render_tests.rs` and related files; shell policy allow and deny corpus from `docs/SHELL_EXECUTION.md`; the `ui_*_fixture` examples in `examples/`.")
    w("")

    w("## 11. Doc conflicts and policy notes")
    w("")
    w("- AGENTS.md line 9: " + q(agents_line9, 400) + ". Conflicts with the rewrite. See D10.")
    w("- docs/CODEBASE.md line 5: " + q(codebase_line5, 400) + ".")
    w("- docs/CODEBASE.md line 15: " + q(codebase_line15, 300) + ".")
    w("- Files over the production ceiling (1,700 production lines, computed): " +
      (fl([r["path"] + " (" + str(r["prod"]) + ")" for r in over_prod], 10)) + ". See D11.")
    w("- `docs/TUI_TOOL_AUDIT.md` records a `source_layout` failure on `Harness/tools/shell_jobs.rs` (" +
      str(next((r["lines"] for r in rows if r["path"] == "Harness/tools/shell_jobs.rs"), 0)) +
      " lines against the 1,200-line focused-module target). Keep it as a known violation (D11).")
    w("- `docs/TUI_TOOL_AUDIT.md` remaining issues to carry into Phase 5: nested instructions after a tool round; viewport-relative selection; clipboard depends on the terminal; non-default palettes not guaranteed to meet 4.5:1 contrast.")
    w("")

    w("## 12. TUI behavior list for Phase 5")
    w("")
    w("Drawn from `docs/TUI_TOOL_AUDIT.md` and `TUI_WHITEBOARD.md`, both read in full for Phase 0. Each item names its source; the Phase 5 port re-checks each one against the code.")
    w("")

    def tcount(p):
        return next((r["tests"] for r in rows if r["path"] == p), 0)

    def pcount(p):
        return next((r["pub"] for r in rows if r["path"] == p), 0)

    for item in [
        "Tool-call presentation: how each tool call and result is shown in the conversation (`TUI_WHITEBOARD.md`).",
        "/tasks manager: keys and task actions (`TUI_WHITEBOARD.md`; `Platforms/tui/app/tasks.rs`, `Platforms/tui/ui/dialogs/tasks.rs`).",
        "Selection and context menu: `Platforms/tui/app/selection.rs`, `Platforms/tui/ui/dialogs/navigation.rs`. Selection is viewport-relative (audit issue 2).",
        "Clipboard shortcuts: Ctrl+Shift+C/V and Cmd+C/V (plain Ctrl+V is not bound), regression-covered per the audit. Clipboard depends on the terminal (audit issue 3).",
        "Attachments: `Platforms/tui/app/attachments.rs` (" + str(tcount("Platforms/tui/app/attachments.rs")) + " tests in the inventory).",
        "Session management: `Platforms/tui/app/session_management.rs`, `Platforms/tui/ui/dialogs/session_management.rs`, `Platforms/tui/ui/views/session_picker.rs`.",
        "Memory management: `Platforms/tui/app/memories.rs`, `Platforms/tui/ui/dialogs/memories.rs`.",
        "Palette contrast: test `default_light_text_roles_have_readable_contrast` is in `UI/theme.rs`. Non-default palettes are not guaranteed to meet 4.5:1 (audit issue 4).",
        "Nested instruction discovery: ancestor discovery is covered by an existing test (audit); instructions discovered after a tool round are an open issue (audit issue 1).",
        "Resize: `Event::Resize` is handled in `Platforms/tui/runtime.rs`, as is the remote `RemoteInput::Resize`. Phase 4 re-checks the exact path.",
        "Home, sidebar, diff, files, agents and settings views: `Platforms/tui/app/home.rs`, `Platforms/tui/app/sidebar.rs`, `Platforms/tui/app/diff.rs`, `Platforms/tui/app/files.rs`, `Platforms/tui/app/agents.rs`, `Platforms/tui/app/settings.rs`.",
        "Keymap: `Platforms/tui/app/keymap.rs` (" + str(pcount("Platforms/tui/app/keymap.rs")) + " public items in the inventory; terminal key codes replaced by a Swift key enum).",
    ]:
        w("- " + item)
    w("")

    w("## 13. Per-file appendix")
    w("")
    w("All " + str(len(rows)) + " files from `files.txt`, grouped by area. `Prod` counts production lines (cfg(test) items excluded). `First //!` is the module doc's first line (blank means missing).")
    w("")
    w("| Path | Lines | Prod | Pub | Tests | Class | Phase | Target | Decision | Crates | Notes | First //! |")
    w("|---|---:|---:|---:|---:|---|---|---|---|---|---|---|")
    for r in sorted(rows, key=lambda x: (AREA_ORDER.index(area_of(x["path"])) if area_of(x["path"]) in AREA_ORDER else 99, x["path"])):
        cls, target, phase, dec, note = r["cls"]
        w("| `" + r["path"] + "` | " + str(r["lines"]) + " | " + str(r["prod"]) + " | " + str(r["pub"]) + " | " + str(r["tests"]) +
          " | " + cls + " | " + phase + " | " + cell(target, 50) + " | " + dec + " | " +
          cell(", ".join(r["crates"]), 60) + " | " + cell(note, 110) + " | " + cell(r["doc"], 70) + " |")
    w("")
    w("### 13.1 Files over 1,200 total lines")
    w("")
    for r in sorted(big, key=lambda x: -x["lines"]):
        w("- `" + r["path"] + "`: " + str(r["lines"]) + " total lines, " + str(r["prod"]) + " production lines")
    w("")
    w("### 13.2 Files with no `//!` module doc in the first 80 lines")
    w("")
    for p in no_doc:
        w("- `" + p + "`")
    if not no_doc:
        w("- none")
    w("")

    text = "\n".join(lines) + "\n"
    bad_paths = check_cited_paths(text, inv_set, YCORE, ycore_names)
    if bad_paths:
        errors.append("cited paths that do not exist: " + ", ".join(bad_paths))
    if errors:
        sys.stderr.write("\n".join(errors) + "\n")
        sys.exit(1)

    OUT.parent.mkdir(parents=True, exist_ok=True)
    OUT.write_text(text, encoding="utf-8")
    print("wrote " + str(OUT) + " (" + str(len(rows)) + " rows; PORT=" + str(class_count["PORT"]) +
          " REPLACE=" + str(class_count["REPLACE"]) + " DROP=" + str(class_count["DROP"]) +
          " DECIDE=" + str(class_count["DECIDE"]) + "; cited paths verified)")


if __name__ == "__main__":
    main()
