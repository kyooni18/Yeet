# Yeet extensions

An extension is a program that runs beside Yeet and talks to it over stdin and stdout, one JSON object per line. It can
watch runs, add commands and tools, and, with the permissions it declares, change how a run executes.

`Extensions/Guard` is a small working example.

## Install and manage

Global extensions live in `<config dir>/extensions/<id>/`, project extensions in `<workspace>/.yeet/extensions/<id>/`.
Each folder holds an `extension.json`.

```sh
yeet extension install PATH [--project] [--force]
yeet extension list
yeet extension info ID
yeet extension validate PATH
yeet extension enable|disable ID
yeet extension trust|untrust ID
yeet extension config ID [KEY [VALUE|--unset]]
yeet extension run COMMAND [ARGS]
yeet extension remove ID [--project]
yeet extension path
```

A change takes effect when Yeet next starts (for Yeet Remote, for the next client runtime).

## Trust

A global extension runs because you put it there. A **project** extension comes with a repository, so it runs only after
`yeet extension trust ID`. Trust covers the folder's contents as they were: any changed file ends it. Files the
extension reaches outside its folder (an absolute `entry.command`, a `${workspace}` argument) are not covered, so read
the `runs:` line that `trust` prints.

A trusted project extension replaces a global one of the same id. An untrusted or disabled one does not, so a
repository cannot switch off your own extension. Trust, disabled ids and settings are stored in
`<config dir>/extension-state.json`, which a repository cannot write.

An extension is an ordinary program with your user's rights. The sandbox and the permission prompts cover the model's
tool calls, not what an extension does itself. Permissions limit what it can ask *Yeet* to do.

## Manifest

```json
{
  "schemaVersion": 2,
  "id": "example",
  "name": "Example",
  "version": "1.0.0",
  "description": "What it does",
  "autoStart": true,
  "platforms": ["macos", "linux"],
  "permissions": ["tools.intercept", "context"],
  "settings": { "block": ["git push"] },
  "required": false,
  "timeoutSeconds": 10,
  "toolTimeoutSeconds": 600,
  "commands": [{ "name": "example", "description": "Do the thing" }],
  "entry": { "command": "python3", "args": ["-I", "main.py"], "env": {} }
}
```

- `entry.command` with a `/` is relative to the extension folder; a bare name is found on `PATH`. The working directory
  is the extension folder. `${HOME}` and `${workspace}` expand in the command, arguments and environment values.
- `autoStart: true` is needed to take part in runs. Without it the extension starts only when one of its commands is used.
- `settings` are defaults. `yeet extension config` overrides them, and the result arrives with `initialize`.
- `required: true` fails closed: if the extension does not start, exits or times out, the prompts and tool calls it was
  permitted to check are refused. Otherwise a failure is reported and skipped.

| Permission | Allows |
| --- | --- |
| `prompt` | rewrite or refuse the user's prompt, add text to the first model call |
| `context` | add sections to the system instructions |
| `request` | change one model call: model, reasoning, temperature, output limit, offered tools, extra note |
| `tools` | offer new tools to the model |
| `tools.intercept` | refuse or rewrite tool calls, replace their results |
| `tools.override` | replace a built-in tool, or answer a call instead of running it |
| `continue` | keep a run going after the model stops |
| `compaction` | write the summary when a conversation is compacted |
| `session` | submit prompts and cancel runs |

## Protocol `yeet.extension.v2`

Yeet sends requests with an `id`; answer each with `{"id": N, "result": {...}}` or
`{"id": N, "error": {"message": "..."}}`. An empty result changes nothing. Messages without an `id` need no answer.
stderr is discarded. The environment holds `YEET_EXTENSION_PROTOCOL`, `YEET_EXTENSION_ID`, `YEET_EXTENSION_DIR` and
`YEET_WORKSPACE`.

The first request is `initialize` (`protocol`, `workspace`, `settings`, `permissions`). Its result says what to send:

```json
{
  "hooks": ["prompt", "beforeTool", "event"],
  "tools": [{ "name": "deploy", "description": "Deploy the site", "parameters": { "type": "object" }, "replaces": false }]
}
```

A hook or tool without its permission is ignored with a notice. Every hook request carries
`run: {model, workspace, sessionId, turn}`.

| Method | Params | Result | Permission |
| --- | --- | --- | --- |
| `prompt` | `text` | `text`, `block` (reason), `context` | `prompt` |
| `system` | | `sections` (strings) | `context` |
| `request` | | `model`, `reasoning`, `temperature`, `maxTokens`, `hiddenTools`, `note` | `request` |
| `beforeTool` | `call {id,name,arguments}` | `deny` (reason), `arguments`, or `result {content,isError}` | `tools.intercept`; `result` needs `tools.override` |
| `tool` | `call` | `content`, `isError` | `tools` or `tools.override` |
| `afterTool` | `call`, `result {content,isError}` | `content`, `isError` | `tools.intercept` |
| `stop` | `reply` | `continue` (the next instruction) | `continue` |
| `compact` | `transcript` | `summary` | `compaction` |
| `command` | `name`, `args` | `notice`, `submit` (needs `session`) | none |

The `event` hook delivers notifications with `method: "event"` and `params.type` of `runStarted`, `toolStarted`,
`toolFinished`, `turn` or `runFinished`. `cancelRequest` (`params.id`) says an answer is no longer wanted.

An extension may send these at any time:

```json
{"method": "notify", "params": {"text": "Tests passed"}}
{"method": "submit", "params": {"text": "Now fix the lint errors"}}
{"method": "cancel"}
```

`submit` waits for the current run to end. `submit` and `cancel` need `session`.

Several extensions apply in id order. Each sees what earlier ones changed, and the first refusal wins. Rewritten tool
arguments still go through the tool's own sandbox and permission checks, and the result says that they were rewritten.

## Where each part works

| Host | Runs | Commands | `submit` / `cancel` |
| --- | --- | --- | --- |
| TUI | yes | yes | yes |
| `yeet remote`, `yeet gateway` | yes | yes | yes |
| `yeet agent`, scheduled tasks | yes | `yeet extension run` | no |
| `yeet run` | no | no | no |

Each host process, and each Remote client runtime, starts its own copy of an extension. With a `claude-code/` model,
Claude Code runs its own loop, so only `prompt` (rewrite, refuse, context), `system` and `event` apply.

## Loop limits

The run loop's own limits need no extension. Set them in `config.json`:

```json
{
  "engine": {
    "maxTurns": 40,
    "parallelTools": false,
    "lengthContinuations": 1,
    "pauseContinuations": 5,
    "repairAttempts": 1,
    "stopContinuations": 3
  }
}
```

`maxTurns` is unset by default. The other values shown, except `parallelTools` (default `true`), are the defaults.

## Version 1

A `schemaVersion: 1` extension only watches. It receives envelopes (`protocol: "yeet.extension.v1"`, `sequence`,
`timestamp`, `event`, `workspace`, `payload`): `hello`, then `state` when the run's phase changes if `events` includes
`"state"`, and `command` when one of its commands is used. Its output is not read.

## Writing one in Swift

A Swift host can skip the process: conform to `EngineExtension` (see `Sources/YeetCore/EngineExtension.swift`) and pass
it to `Harness.setEngineExtensions`.
