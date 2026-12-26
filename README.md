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

`yeet install web` enables Yeet's native Exa web search on supported platforms without installing Python, npm packages, or a search server. It uses the remote Exa MCP service over HTTPS; `yeet search test` checks connectivity. Advanced users can still configure other providers, including SearXNG for language, category, time and pagination filters.

The built-in `computer_use` tool uses [Open Computer Use](https://github.com/iFurySt/open-computer-use), installed by `yeet install computer-use`. This requires npm and installs the pinned upstream package in `<Yeet state>/computer-use`, independently of Codex. `YEET_CONFIG_DIR` controls the state directory; `YEET_NPM` overrides npm. No source checkout or separate MCP registration is required. Use `yeet install status` to check it and `yeet uninstall computer-use` to remove it. Restart active Yeet sessions after installing or removing the runtime. macOS requires 14+ with Accessibility and Screen Recording permissions; Linux and Windows need a logged-in graphical session.

The [MCP server](#mcp-server) is part of the main Yeet binary and needs no install step. The Remote server and prebuilt compatibility WebUI are included in release binaries.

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

Release packages include the prebuilt Remote WebUI embedded in the binary, so standard binary installers need no frontend build. Source and Docker builds remain opt-in. To build it into Yeet from a source checkout, first build the compatible Mün workspace and set `MUN_PATH` as described in [`docs/RELEASING.md`](docs/RELEASING.md), then run:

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

### MCP server

`yeet mcpserver` lets other AI apps use Yeet's file, command and web tools over MCP (Streamable HTTP), at `http://127.0.0.1:7332/mcp` by default:

```sh
yeet mcpserver                 # in the foreground
yeet mcpserver --background    # detached, like yeet remote --background
yeet mcpserver status
yeet mcpserver stop
```

The first start prints an access key, once. There are two ways to use it:

- **Bearer token:** send `Authorization: Bearer KEY` with every request.
- **OAuth:** give the client only the address. It registers itself and opens a page where you type the key to approve it. The client never sees the key.

`--set-key` makes a new key, or takes yours (`--set-key KEY`; without a value nothing lands in your shell history), and signs out every connected client. It also works while the background server runs, which then uses the new key at once. `yeet mcpserver clients` lists clients connected with OAuth, and `yeet mcpserver revoke ID` (or `all`) disconnects them.

For apps outside this computer, such as claude.ai, put an https tunnel or reverse proxy in front and pass its public address:

```sh
yeet mcpserver --background --origin https://yeet.example.com
```

ChatGPT works the same way: enter `https://yeet.example.com/mcp` as the server address in ChatGPT and choose OAuth. Pages on `chatgpt.com` and `openai.com` may also call the server from the browser; other sites are refused. Every request still needs a token.

With `--origin`, OAuth works only through that public address, also for apps on this computer. The access key works at both addresses.

`--bind HOST:PORT` changes the local address. Binding beyond loopback serves plain http to the network, so prefer the tunnel.

A connected client acts as you. Its commands and edits follow the sandbox policy of the folder they run in (`yeet sandbox`), and without one nothing confines them. `--workspace PATH` sets the starting folder. `--restrict-workspace` keeps the file tools in that folder and fixes its policy when the server starts, but shell commands are confined only if that policy is `sandboxed`. Under `--restrict-workspace`, clients also cannot change the folder's git config or hooks.

Shell commands are offered only where Yeet can sandbox them, which today means macOS. Elsewhere clients get the file and web tools.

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
