# YeetCore
One class, `Harness`: provider routing + settings + the agent tool loop, on top of GenericAI. Meant as the execution engine under richer harnesses.

```swift
let h = Harness(settingsDirectory: URL(fileURLWithPath: NSHomeDirectory() + "/.yeet"),  // config.json + credentials.json (Yeet format)
                apiKeys: ["gemini": "..."])                                              // optional, wins over files/env
h.tools = [Tool("get_weather", "…", parameters: .object(["city": .string()])) { (a: JSON) in "sunny" }]
h.toolGate = { call in .allow }          // permission hook
h.prepare  = { messages in messages }    // compaction / request-only guidance hook
for try await e in h.run("Weather in Paris?", model: "claude-api/claude-haiku-5-5") { … }  // .text .reasoning .toolCall .toolResult .turn .finished
```
Models are `provider/model`: `anthropic|claude-api`, `gemini`, `openai`, `openrouter`, custom ids from `config.json` `providers`, or `register(provider, as:)`. Env keys (`ANTHROPIC_API_KEY`, …) are the last fallback. Cancel by cancelling the consuming task.
