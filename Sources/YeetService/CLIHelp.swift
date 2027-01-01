import Foundation

/// The `yeet` help text, verbatim from `HELP` in src/cli.rs so both CLIs print the same usage.
public enum CLIHelp {
    public static let text = #"""
Usage:
  yeet remote [--background] [--bind ADDRESS] [--size COLSxROWS] [--origin URL]
  yeet remote status
  yeet remote stop
  yeet kill [--dry-run]
  yeet remote --set-key [KEY] | --enroll
  yeet remote key list
  yeet remote key add NAME [--allow prompt,approve,manage,admin] [--workspace FOLDER]... [--expires DAYS]
  yeet remote key revoke ID
  yeet doctor
  yeet install [binary|runtime|web|remote|computer-use|all]...
  yeet uninstall [binary|runtime|web|remote|computer-use|all]...
  yeet install status
  yeet update [check]
  yeet model get
  yeet model set provider/model
  yeet model context [get [provider/model]|set [provider/model] length|auto [provider/model]]
  yeet theme get
  yeet theme list
  yeet theme set [dark|light|both] NAME_OR_PATH
  yeet theme appearance [auto|dark|light]
  yeet cache [latest|SESSION_ID]
  yeet memory help
  yeet run [--model provider/model] [--image path] [prompt]
  yeet agent [--model provider/model] [--reasoning LEVEL] [--benchmark] [--json|--stream-json] [--timeout-seconds N] [prompt]
  yeet auth status [provider]
  yeet usage [codex|claude|gemini|provider]
  printf key | yeet auth set-key provider
  yeet auth login provider [--no-browser]
  yeet auth logout provider
  yeet provider list
  yeet provider add id base-url [--require-api-key] [--header Name=Value]
  yeet provider remove id
  yeet provider models [id]
  yeet extension list
  yeet extension path
  yeet extension validate PATH
  yeet extension install PATH [--project] [--force]
  yeet extension remove ID [--project]
  yeet extension info|enable|disable ID
  yeet extension trust|untrust ID
  yeet extension config ID [KEY [VALUE|--unset]]
  yeet extension run COMMAND [ARGS]
  yeet skill list
  yeet skill show name
  yeet skill read name path
  yeet skill validate path
  yeet skill install path|git-url|zip
  yeet skill remove name
  yeet mcp list
  yeet mcp add-stdio name command [args...]
  yeet mcp add-http name url [--header Name=Value]...
  yeet mcp login name [--token|--token-stdin] [--client-id ID] [--scope SCOPE] [--no-browser]
  yeet mcp logout name
  yeet mcp remove name
  yeet mcp tools [server]
  yeet mcp call server/tool [json-arguments]
  yeet mcp resources [server]
  yeet mcp resource server uri
  yeet mcp prompts [server]
  yeet mcp prompt server name [json-string-arguments]
  yeet sandbox [show|path|reset|scratch|workspace|network|env|secret|limits] ...
  yeet search [backend [builtin|mcp [SERVER]]|install [all|native|searxng|agent-reach]|status|test|path|remove [all|searxng|agent-reach]]

State:
  YEET_CONFIG_DIR overrides the per-user state directory.
  Existing ~/.yeet installs are preserved on every OS.
  Clean Linux installs use XDG config paths; clean Windows installs use AppData.
  Project state remains under ./.yeet/.

Runtime:
  Yeet is Rust-native. The TypeScript provider/MCP runtime is shipped separately
  and requires Node.js 20+. Set YEET_RUNTIME_DIR and YEET_NODE to override paths.

Remote:
  Remote mode is opt-in, workspace-neutral, and runs in the current Yeet process.
  Add --background to detach one Remote process without installing a supervisor or
  restart policy. It serves the semantic WebUI on 127.0.0.1:7331 by default. Each
  browser client restores or selects its own workspace; a new client falls back to
  the home directory. Client backends stay in-process, while provider/edit/search
  sidecars start only when needed. Access keys and WebAuthn passkeys are optional.
  Port forwarding and tunneling are user-managed.
"""#
}
