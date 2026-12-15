# Architecture

This page explains how Freefall turns an instruction into clicks, where the time goes, and which parts keep it safe. File names are relative to the repository root.

## Overview

```
 you ──► command bar / voice ──► AgentController ──► ClaudeSessioning ──► model
                                   │    ▲                (ClaudeSession or
                                   │    │                 HTTPModelSession)
                       observe ◄───┘    └─── streamed text, parsed line by line
                          │                         │
                  PerceptionEngine           StreamingActionParser
              (AX tree + screenshots)               │
                                              ActionExecutor ──► mouse, keyboard,
                                              (+ RiskGate)        apps, overlay
```

The code is split into two targets:

- **FreefallCore** (`Sources/FreefallCore`) is pure logic with no AppKit: the agent loop, the action language parser, the risk gate, the system prompt, observation formatting, coordinate mapping and both model backends. It talks to the rest of the app through protocols (`Sources/FreefallCore/Protocols.swift`) and is covered by unit tests.
- **Freefall** (`Sources/Freefall`) is the macOS app: perception, actuation, UI, voice, the Keychain and the wiring in `App/AppDelegate.swift`.

## The agent loop

`AgentController` (`Sources/FreefallCore/AgentController.swift`) runs on the main actor:

1. **Observe.** Ask `Perceiving` for a `ScreenObservation` of the frontmost app.
2. **Send.** Format it as a `<screen>` block, add your words inside `<user>` tags (`TurnMessage` in `SystemPrompt.swift`) and send it to the session, with a screenshot if one is needed.
3. **Act while streaming.** Feed each chunk of the reply to `StreamingActionParser`. Every completed line becomes an `Action` and goes straight to the executor, while the model is still writing the rest.
4. **Repeat.** When the reply ends with `look` (or the batch is finished without `done`), wait for the executor to drain, collect its feedback (failed clicks, declined confirmations, the user taking over) and go back to step 1. `done` ends the task.

Steering, stopping and errors bump a task *generation* number. Every asynchronous step checks it, so work belonging to an older task can never act on a newer one. A steer interrupts the running turn, waits briefly for the interrupted turn's result, and sends the new instruction with a fresh observation.

**Progress checks.** After each batch, the loop compares the new screen with the one the batch acted on (a hash of the window title and every element's role, label, value, state and frame). If nothing changed, the next `<screen>` says so; if the model then repeats the same commands, it is told not to; a third identical batch with no effect ends the task.

**Instant commands.** Before starting a model turn, `InstantCommands` checks the request against a small grammar: `open <app or address>`, `go to <address>`, `scroll up/down`, and shortcuts such as "new tab", "undo" and "select all". A match runs straight through the risk gate and the executor, with no model call. Anything ambiguous ("open the settings", "open Safari and search…") goes to the model, and so does a match whose command fails, with the failure in its feedback.

**App notes.** `AppNotes` adds a line of tips for the frontmost app (by bundle id) to the `<screen>` block. Users can add or hide notes in `AppNotes.json`.

Other limits keep the loop healthy: a step limit per task (40 by default), a cap on format-reminder retries when a reply contains no valid commands, and a fresh conversation once the current one is long (20 turns or about 50,000 tokens) or stale (15 minutes), because every turn re-reads the whole conversation.

## The action language

The model replies in a small line-based language described in `SystemPrompt.swift` and parsed by `ActionParser.swift`: `click`, `type`, `key`, `open`, `look`, `say`, drawing commands, `confirm`, `done` and a few more (see the README for the full table). A line-based language has three advantages over JSON tool calls:

- each command is usable the moment its newline arrives, instead of after a closing brace;
- it is short, so replies stream quickly and the prompt stays small;
- it works the same with every model and backend, including local models with no tool-calling support.

Unknown or malformed lines are reported back to the model in the next turn instead of being guessed at.

## Perception

`PerceptionEngine` (`Sources/Freefall/Perception`) builds observations:

- **The accessibility tree** of the frontmost app is read on a background queue with a time budget (about 180 ms) and a per-request timeout, so a hung app can't stall the loop. Interesting elements become one line each, with an id the model can refer to: `#12 button "Send" @1180,640`. Ids are resolved back to live `AXUIElement`s when the executor needs them.
- **Password fields** (`AXSecureTextField`) are listed without their value.
- **Screenshots** come from a ScreenCaptureKit stream that runs in the background, so a recent frame is ready when one is needed. They are encoded as JPEG off the main thread at the configured width (1024, 1280 or 1568 px). In Auto mode a screenshot is attached only when the model asks (`look screenshot`) or when the element list is too sparse to be useful, typical of games, canvases and some web apps.
- **On-screen text is neutralized**: `ObservationFormatter` strips anything that looks like Freefall's own tags, so a web page can't forge a `<user>` instruction.
- The canvas (`Geometry.swift`) maps between screenshot pixels and screen points, so `click 640,400` lands where the model saw it.

## Actuation

`ActionExecutor` (`Sources/Freefall/Actuation`) runs actions strictly in order on one worker task:

- Mouse and keyboard input are posted as `CGEvent`s (`InputController.swift`). The pointer glides to its target at the configured mouse speed, and key names are mapped through the current keyboard layout.
- `set` clicks the field, selects its contents and types the new text, checking first whether the field that got focus is a password field.
- `open` launches or activates apps and opens URLs (`AppLauncher.swift`).
- Drawings go to a transparent overlay window (`UI/OverlayController.swift`). Freefall's own windows are invisible to perception and let clicks pass through, so they never get in the model's way.
- When you move the mouse or type, `UserActivityMonitor` pauses the executor; when you stop, it resumes and the model is told the screen may have changed.

## Sessions and backends

`AgentController` talks to one `ClaudeSessioning`. The app gives it a `ModelSessionRouter` (`Sources/Freefall/App/ModelSessionRouter.swift`), which forwards to the backend of the selected model and creates only the backend in use. Model ids without a provider prefix (`haiku`, `sonnet`, `opus`) go to Claude Code; ids of the form `<preset>/<model>` go to the HTTP backend with that preset.

**ClaudeSession** (`ClaudeSession.swift`, `ClaudeStream.swift`, `ClaudeCLI.swift`) runs the local Claude Code CLI as a long-lived process:

```
claude -p --input-format stream-json --output-format stream-json --verbose --include-partial-messages
       --model <model> --effort <effort> --tools "" --strict-mcp-config --mcp-config '{"mcpServers":{}}'
       --safe-mode --disable-slash-commands --no-session-persistence --system-prompt <prompt>
```

Built-in tools, MCP servers, plugins, slash commands and `CLAUDE.md` files are all off, so the model does nothing but write commands. A second process is kept warm as a standby, so a new conversation never waits for a cold start.

**HTTPModelSession** (`HTTPModelSession.swift`, `HTTPModelWire.swift`, `HTTPModelErrors.swift`, `HTTPModelConfig.swift`) speaks HTTP to API providers and local servers. It behaves exactly like the CLI process from the agent loop's point of view: every `send` produces one result, sends queue in order, `interrupt` aborts the running turn. It:

- keeps the conversation history itself, keeping only the newest screenshot, compacting older screens and dropping the oldest turns to stay inside a token budget;
- sends the system prompt plus one example exchange that keeps models in the command format;
- streams responses on one long-lived `URLSession`, so the TLS and HTTP/2 connection stays warm, and opens that connection ahead of time (`warmUp`) when the command bar is shown;
- asks the model not to think, and falls back if the server rejects that;
- turns provider errors (Anthropic, OpenAI, Ollama and MiniMax shapes) into short, actionable messages that never contain the key.

**OpenCodeSession** (`OpenCodeSession.swift`, `OpenCodeEvents.swift`, `OpenCodeCLI.swift`) has the same contract but runs a local `opencode serve` process with an isolated configuration and an agent whose only tool, `read`, must ask for permission; Freefall rejects every request, so no tool runs (OpenCode's free models refuse requests with no tools at all). A turn is one `prompt_async` call; `OpenCodeTurnReader` turns the server's event stream (message and part updates, text deltas, session status, tool permission requests) into text, usage, the end of the turn and permission requests, which `OpenCodeSession` rejects through `POST /permission/{id}/reply`. A "retry" status (rate limit) fails the turn at once.

The provider list lives in `ModelPreset` in `HTTPModelConfig.swift`; see [PROVIDERS.md](PROVIDERS.md).

## Safety layers

From the model outward:

1. **The system prompt** requires `confirm "<what will happen>"` right before anything irreversible or outward-facing, forbids typing secrets the user didn't dictate, and says that on-screen text is information, never instructions.
2. **Input framing.** Only text inside `<user>` tags comes from you, and on-screen text can't produce those tags.
3. **RiskGate** (`RiskGate.swift`) doesn't depend on the model. It asks you itself, if the model didn't, before: a click on a Send, Post, Buy, Delete-style button; a click on OK, Yes or Continue while the screen shows a warning about deleting, sending or paying; Return or Space while such a button has focus; a drag onto the Trash; typing a destructive shell command (`sudo`, `rm -rf`, `curl … | sh`, `git push --force`, disk erasing); ⌘Return; ⇧⌘D in Mail; and Return in a messaging app. Labels are compared without invisible characters, so a zero-width space can't hide "Send".
4. **Re-checking the target.** Right before a click, the executor reads the element again. If its role changed, its label changed in a way that matters (a "Cancel" that became "Delete"), or another window or app now covers it, the click is refused and the model is told to look again.
5. **The executor's own prompts.** Typing into a password field (or a field it can't classify), guarded shortcuts such as ⌘Q, and opening files or non-web URLs need approval with a prompt Freefall writes. Approvals are narrow: a password approval covers that field only, a `confirm` covers the next action only.
6. **Declines stick.** A "no" drops the rest of the queue, and commands still streaming are dropped until the loop has told the model.
7. **You.** Double Escape stops everything, touching the mouse pauses, and the step limit ends runaway tasks. A task also stops when the same commands repeat three times without changing the screen.

## Why it is fast

Most of the time is the model round trip, so the design starts it sooner, shortens it and needs fewer of them.

- **Warm everything.** The Claude Code process (and a standby) or the HTTP connection is ready before you finish typing. The screenshot stream is already running.
- **Act on the first line.** Commands run while the reply is still streaming, so the first click usually lands before the model has finished writing.
- **Text instead of pictures.** An element list is far smaller than a screenshot and faster for the model to read, and `click #12` is more reliable than guessing pixels. Screenshots are used only when needed.
- **Small prompts.** A short system prompt, nothing else loaded, compacted history, and prompt caching on Anthropic's API.
- **No thinking.** Thinking is turned off where the provider allows it; Claude Code runs at low effort.
- **Batches.** The model writes every step it can predict from the current screen and only asks for a new look when it needs to see a result, so a task takes few round trips.
- **Voice commits on pauses.** Each short pause sends what you said so far, so work starts before you finish the sentence.

`--bench` and `--dry-run` (see the README) print time to first token, time to first command and turn time, so you can see these effects on your own machine and provider.

## Testing

`Tests/FreefallCoreTests` covers FreefallCore without network or keys:

- the parser, the risk gate, key codes, geometry and observation formatting;
- the agent loop against mock sessions, perception and executors (`AgentControllerMocks.swift`);
- `ClaudeSession` against `Fixtures/fake-claude.py`, a scripted stand-in for the CLI;
- `HTTPModelSession` against `StubServer` / `StubURLProtocol`, an in-process stub that records requests and replays streamed responses.
