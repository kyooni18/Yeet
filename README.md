# Yeet

Yeet is a native agent CLI/TUI with a TypeScript runtime, Remote WebUI, MCP support, and cross-platform releases.

## Install

Yeet's harness is written in Swift (the `Package.swift` at the repository root), and the Web UI and the native app talk to
it through the Remote protocol. Build and install `yeet` and the Web UI from a checkout with:

```sh
./install.sh            # yeet into ~/.local/bin, the Web UI into ~/.local/share/yeet/webui
```

On Windows (x64 or arm64), install the latest release from PowerShell, no toolchain needed:

```powershell
iwr https://raw.githubusercontent.com/kyooni18/Yeet/main/install.ps1 -UseBasicParsing | iex
```

Or build from a checkout with Swift 6 for Windows:

```powershell
./install.ps1 -Build     # yeet.exe into ~\.local\bin, the Web UI into ~\.local\share\yeet\webui
```

Building needs Swift 6.2 or newer and two more packages:

- GenericAI, the provider layer, is a Git submodule in `third_party/GenericAI`. Clone with `--recurse-submodules`, or run
  `git submodule update --init` in an existing checkout and after a pull that moves the pin. GitHub's source archives
  leave submodules out, so they cannot be built.
- Tessera, the terminal layer, is checked out next to this repository (`../Tessera`).

When both repositories have new commits, push GenericAI before Yeet. Otherwise the pinned commit does not exist on GitHub,
and every clone and CI run fails. The current pin is GenericAI `e103366` (the credential-redaction fixes on top of
`a8aaacc`); it was taken from the local GenericAI clone, so the owner must confirm that commit is on GitHub's `main`
before Yeet is pushed.

The release notes below describe the earlier Rust releases.

Prebuilt macOS and Linux releases require Node.js 20 or newer at runtime, but they do not require Rust, npm, or a local Yeet source checkout.

Install the latest signed-by-checksum GitHub release:

```sh
curl -fsSL https://raw.githubusercontent.com/kyooni18/Yeet/main/install.sh | sh
```

The installer detects macOS/Linux and arm64/x86_64, downloads the matching GitHub Release archive, verifies its SHA-256 sidecar, and installs Yeet under `~/.local`. Set `YEET_PREFIX` to change the install prefix or `YEET_VERSION` to install a specific release.

Homebrew on macOS or Linux:

```sh
brew install kyooni18/tap/yeet
```

Homebrew supplies the Node.js runtime dependency automatically. Linux releases also publish native `.deb` packages for amd64 and arm64.

To explicitly build and install the current source checkout instead of downloading a release:

```sh
git clone --recurse-submodules https://github.com/kyooni18/Yeet.git
cd Yeet
./install.sh --build
```

Source and release installers build or stage the replacement before stopping
running Yeet executables and their runtime, tool, and MCP child processes. They
replace the complete runtime tree and binary together, including other Yeet
installations on PATH, then restart background,
remote, and HTTP MCP services with their previous arguments. Sessions, API keys,
and MCP configuration are retained. Interactive sessions reopen in new terminal
windows when a desktop terminal is available; headless terminals print the reopen
command. External stdio MCP clients must reconnect. On macOS the process inventory also
requires Python 3 and `lsof` to preserve arguments containing spaces.

Windows source installation remains available through PowerShell:

```powershell
iwr https://raw.githubusercontent.com/kyooni18/Yeet/main/install.ps1 -UseBasicParsing | iex
```

Foundation is optional and is not cloned or built with Yeet. Enable it when needed:

```sh
yeet install foundation
```

That clones Foundation into Yeet-managed state, runs its normal npm build, registers its stdio MCP server, and enables memory for the current workspace. Remove it with `yeet uninstall foundation`. Apple Foundation Models remain an optional Foundation-specific build and are not part of this path.

Other components use the same CLI surface:

```sh
yeet install web
yeet install computer-use
yeet install status
```

`yeet install web` enables Yeet's native Exa web search on supported platforms without installing Python, npm packages, or a search server. It uses the remote Exa MCP service over HTTPS; `yeet search test` checks connectivity. When Exa fails or a search needs language, time or page filters, Yeet runs the SearXNG engines bundled in `share/yeet/searxng`: one short process per search, no server or key. Public search engines often block automated requests, so this fallback can fail too. SearXNG is [AGPL-3.0](https://github.com/searxng/searxng/blob/master/LICENSE); its source and licence sit in that folder. Exa's keyless endpoint is rate limited per IP address; if searches report that limit, set `EXA_API_KEY` to a [free Exa key](https://dashboard.exa.ai/mcp-key) and restart Yeet. Advanced users can still configure other providers, including SearXNG for language, category, time and pagination filters.

The built-in `computer_use` tool uses [Open Computer Use](https://github.com/iFurySt/open-computer-use), installed by `yeet install computer-use`. This requires npm and installs the pinned upstream package in `<Yeet state>/computer-use`, independently of Codex. `YEET_CONFIG_DIR` controls the state directory; `YEET_NPM` overrides npm. No source checkout or separate MCP registration is required. Use `yeet install status` to check it and `yeet uninstall computer-use` to remove it. Restart active Yeet sessions after installing or removing the runtime. macOS requires 14+ with Accessibility and Screen Recording permissions; Linux and Windows need a logged-in graphical session.

Release binaries do not include Yeet Remote (`yeet remote`) or its WebUI. Build from source to use them.

## Use

Yeet reads user-wide instructions from `AGENT.md` in its configuration directory
(`YEET_CONFIG_DIR`, or the platform's default Yeet state directory). It also reads
each workspace's root `AGENT.md`, `AGENTS.md`, and `YEET.md` on every turn.
Nested files with those names are loaded when file tools touch their subtree;
the nearest nested instruction directory applies. These files are user-managed:
Yeet does not create or overwrite them when loading instructions.

Start the TUI:

```sh
yeet
```

In the chat and agent composers, Enter sends and Shift+Enter inserts a newline
when the terminal reports it distinctly. Ctrl+J or Alt+Enter also inserts a
newline. Some terminals send the same bytes for Enter and Shift+Enter; in that
case, configure the terminal's Shift+Enter binding to send LF (`0x0a`), or use
Ctrl+J. A terminal multiplexer or SSH connection must forward the binding too.

Use `/tasks` to manage scheduled agent jobs: run once at a timestamp, at an
interval, or at the next reported 5h quota reset, with a browsable working folder.
The background service runs jobs independently of the terminal; it does not
install OS autostart or wake a sleeping computer.
See [Scheduled tasks](docs/SCHEDULED_TASKS.md) for controls and backend contracts.

### Headless / SSH authentication

Use `yeet auth login codex-cli --no-browser` (or `gemini`, `openrouter`, `mistral`).
SSH sessions select this mode automatically. Yeet prints a URL to open on your
local machine and instructions for forwarding the callback or completing it
manually—no browser is launched on the server. See
[headless login](docs/PLATFORM_SUPPORT.md#headless--ssh-login) for details and
provider limitations.

### OpenCode Go

`yeet auth login opencode-go` signs in with an OpenCode account: approve the shown code at opencode.ai, then pick an
`opencode-go/` model. The sign-in belongs to the workspace chosen there. A Console API key works too, with
`yeet auth set-key opencode-go` or `OPENCODE_API_KEY`. The approval page names the OpenCode CLI, whose public client
Yeet uses. Each model speaks the protocol Go's catalog lists for it.

### Grok subscription

`yeet auth login grok-cli` (alias `grok`) signs in with a SuperGrok or X Premium account: approve the shown code at
x.ai, then pick a `grok-cli/` model. Yeet keeps its own sign-in and does not read or change `~/.grok/auth.json`, so the
`grok` command stays signed in. Requests go to the subscription endpoint Grok Build uses (`cli-chat-proxy.grok.com`), not
the separately billed `api.x.ai`. It requires a Grok CLI version, which Yeet declares; if it answers HTTP 426, set
`YEET_GROK_CLIENT_VERSION` to a current one. xAI does not document this endpoint for other clients and may change or block it.

### Claude Code

With [Claude Code](https://claude.com/claude-code) installed and signed in (`claude auth login`), pick `claude-code/opus`,
`claude-code/sonnet`, `claude-code/haiku` or `claude-code/fable`. The turn runs in the `claude` CLI, with its own tools,
MCP servers and `CLAUDE.md`, billed to whatever `claude` is signed in with (`ANTHROPIC_API_KEY`, if set, takes precedence
there). Yeet shows the work, asks for its approvals under the workspace's sandbox policy, and resumes the session on the
next turn. Yeet's own tools and Seatbelt sandbox do not apply. See
[docs/claude-code-backend](docs/claude-code-backend/PLAN.md).

### Mistral Vibe

Sign in from Provider settings or run `yeet auth login mistral` to open Mistral's browser sign-in and provision a Vibe key. Alternatively set `MISTRAL_API_KEY`, or save a key with `printf '%s' "$MISTRAL_API_KEY" | yeet auth set-key mistral`. Select an available `mistral/` model. Yeet calls Mistral's hosted API directly and runs its own tools; it does not run the Vibe CLI or import its keyring. The monthly Vibe allowance and plan are shown when the account and key permit access to Mistral's billing API (organization usage permission may be required). Model access and billing depend on the account.

### MCP client authentication

Register an HTTP server, then sign in with OAuth or a bearer token/API key:

```sh
yeet mcp add-http example https://example.com/mcp
yeet mcp login example                 # Browser OAuth with PKCE
yeet mcp login example --token         # Hidden bearer token prompt
printf '%s' "$MCP_TOKEN" | yeet mcp login example --token-stdin
yeet mcp logout example                # Remove Yeet's saved credentials
```

OAuth discovers the server's protected-resource and authorization-server metadata,
uses dynamic client registration when available, and refreshes expiring tokens.
Use `--client-id ID` for a pre-registered public client, `--scope "scope1 scope2"`
to select scopes, and `--no-browser` to open the displayed URL yourself. The callback
uses a temporary loopback port on the machine running Yeet and expires after three
minutes. Servers must support PKCE S256. Authentication requires HTTPS except for
loopback development servers.

Credentials are stored separately from server configuration in `mcp-credentials.json`
in Yeet's configuration directory, with owner-only file permissions on Unix (not an
encrypted keychain). They are bound to the configured server URL and omitted from
`mcp list`. Logout removes these saved credentials; explicit `--header Authorization=...`
configuration is independent and must be removed separately. API keys here are sent
as `Authorization: Bearer ...`; use `add-http --header` for other authentication schemes.

### Experimental Remote WebUI

Release packages leave out Yeet Remote and the WebUI, so `yeet remote` needs a source or Docker build. To build it into Yeet from a source checkout, first build the compatible Mün workspace and set `MUN_PATH` as described in [`docs/RELEASING.md`](docs/RELEASING.md), then run:

```sh
./install.sh --build --experimental-webui
```

To redeploy only the WebUI after changing `web/`, without rebuilding the binary or restarting Yeet:

```sh
./install.sh --web-only
```

It builds `web/` and swaps the result into `~/.local/share/yeet/webui`. A Yeet binary built from this source or later serves that directory instead of its embedded copy, reading it on each page load. `--build` keeps the directory in step with the binary it installs.

On Windows, run `./install.ps1 -Build` in PowerShell; it builds the Web UI too unless `-NoWeb` is passed. `yeet install web` installs web search, not the Remote WebUI.

Yeet Remote is built into the Yeet binary and is workspace-neutral: the Remote server itself owns no project directory and never derives one from the shell current directory. Each browser client restores or selects its own workspace, falling back to the user's home directory.

Start the semantic WebUI in the foreground:

```sh
yeet remote
```

Or detach a single Remote process in the background:

```sh
yeet remote --background
```

`--background` only detaches the current process. It does not install a launchd/systemd service or register a supervisor or restart policy, so a stopped or killed Remote stays dead and will not automatically respawn.

Check status or stop the background Remote:

```sh
yeet remote status
yeet remote stop
```

## Maintenance

Check the installation:

```sh
yeet doctor
```

Check for updates:

```sh
yeet update check
```

Run `yeet update` to install the latest release.

## Docker

```sh
docker build -t yeet .
docker run --rm yeet doctor
docker run --rm -it -v "$PWD:/workspace" yeet
```

## Development

```sh
swift build
swift test
```

## Frontend development

The future UI design specification starts at [`app/ui/ContentView.ui`](app/ui/ContentView.ui) and the meaningful regions under `app/ui`. Edit those design documents and ask an AI agent to synchronize the normal implementation; they are never interpreted at runtime.

The blank foundation for future user-designed UI is [`frontend/react-native`](frontend/react-native/README.md), using React Native and Expo for iOS, iPadOS, Android and web. The current `web` client remains available experimentally during incremental parity work. See [`docs/FRONTEND_ARCHITECTURE.md`](docs/FRONTEND_ARCHITECTURE.md) for boundaries and migration details.

## Releases

Release assets include SHA-256 checksums and GitHub build-provenance attestations. See [`docs/RELEASING.md`](docs/RELEASING.md) for the release process and [`docs/PLATFORM_SUPPORT.md`](docs/PLATFORM_SUPPORT.md) for platform details.

## License

Apache-2.0. See [`LICENSE.txt`](LICENSE.txt).
