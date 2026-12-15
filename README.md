# Freefall

Freefall is an open-source macOS app that lets Claude operate your Mac in real time. You tell it what you want, by typing or by talking, and it clicks, types and scrolls for you while you watch. You can change your mind halfway through, grab the mouse to pause it, or ask it to point something out on screen instead of doing it.

It was inspired by OpenAI's Skydive and covers the same ground: voice or text in, actions out, drawings on screen, and the ability to interrupt and steer at any moment. Freefall is not affiliated with OpenAI or Anthropic.

Freefall runs on your own Claude Code CLI, under your own Claude subscription or API key. There is no Freefall server and no Freefall account.

## Using it

1. Press **⌃⌥Space** (Control-Option-Space) to bring up the command bar. The shortcut can be changed in Settings.
2. Type an instruction and press Return, or click the microphone and say it.
   - "Open a new Safari tab and go to apple.com"
   - "Reply to Sam's last message in Messages saying I'll be ten minutes late"
   - "Turn on Do Not Disturb"
3. Freefall starts acting as soon as the first command arrives. The command bar shows what it is doing ("Click #12 Send"), and an orange cursor badge follows the pointer it moves.

While it works:

- **Steer.** Type or say a new instruction at any time. It goes to Claude right away and Claude follows the newest instruction.
- **Stop.** Press Escape twice, or click Stop in the command bar.
- **Take over.** Move the mouse, click or type in another app and Freefall pauses. Leave the mouse alone for a moment and it carries on. (You can turn this off in Settings.)
- **Confirm.** Before anything that is hard to undo or that other people will see, such as sending a message, posting, submitting a form, buying something or deleting files, Freefall stops and asks you to approve the exact step.
- **Ask "show me".** Questions like "where do I turn on dark mode?" get a short answer and a drawing on screen (a circle, an arrow, a box or a note) instead of clicks.

When you talk, every short pause sends what you have said so far. Freefall can start on "open Mail" while you are still saying "and write to Sam".

## Requirements

- macOS 14 Sonoma or later, on Apple Silicon or Intel.
- Xcode 15 or later, or its command line tools (`xcode-select --install`), to build.
- The Claude Code CLI, installed and signed in. Check with `claude --version` in Terminal, then sign in with `claude auth login` using a Claude Pro or Max subscription. Alternatively, set `ANTHROPIC_API_KEY` in the environment Claude Code sees.

Freefall looks for `claude` in `~/.local/bin`, `~/.claude/local`, `/opt/homebrew/bin`, `/usr/local/bin` and your `PATH`. If it lives somewhere else, set the path in Settings.

## Build and run

```sh
git clone <this repository> Freefall
cd Freefall
scripts/build_app.sh            # builds build/Freefall.app
open build/Freefall.app
```

Other options:

```sh
scripts/run.sh                  # build, quit any running Freefall, then open the new build
scripts/build_app.sh --install  # also copy the app to ~/Applications
swift test                      # run the unit tests for the core logic
```

The build script signs the app with the identity in `CODESIGN_IDENTITY` if you set it, otherwise with the first valid "Apple Development" or "Developer ID Application" certificate in your keychain. If it finds neither, it signs ad hoc and prints a warning: macOS ties privacy permissions to the code signature, so an ad hoc build asks for its permissions again after every rebuild. A free Apple Development certificate (Xcode > Settings > Accounts) avoids that.

Freefall has no Dock icon. Use the shortcut to open it.

## Permissions

macOS asks for these the first time Freefall needs them. You can review them in System Settings > Privacy & Security.

| Permission | Required | Why |
| --- | --- | --- |
| Accessibility | Yes | Read the controls of the frontmost app (buttons, fields, menus), move the pointer, click and type. Also needed to notice your key presses in other apps (double Escape, pause on typing). |
| Screen Recording | Yes | Take a screenshot when the controls alone are not enough, for example in games, canvases or apps with poor accessibility support. |
| Microphone | Only for voice | Hear your instructions while the microphone is on. |
| Speech Recognition | Only for voice | Turn your speech into text. Freefall asks macOS to do this on your Mac when the language model for your language is installed. |

## How it works, and why it is fast

Speed is the main design goal. Most of the time goes into the model round trip, so Freefall tries to start that round trip sooner, make it shorter and need fewer of them.

- **A warm Claude Code process.** Freefall runs `claude -p --input-format stream-json --output-format stream-json` once and keeps it running, so there is no startup cost per instruction and the prompt cache stays warm. A second process is started in the background as a standby, so starting a new conversation doesn't wait for a cold start either.
- **Commands run while the model is still writing.** Claude replies in a tiny action language, one command per line. Each line is parsed and executed the moment its newline arrives, so the first click usually happens while the rest of the reply is still streaming.
- **Text instead of pictures.** Freefall reads the frontmost app's accessibility tree and sends it as a compact list, one element per line, with ids the model can refer to (`#12 button "Send" @1180,640`). That is far smaller and quicker to read than a screenshot, and clicking `#12` is more reliable than guessing pixel coordinates.
- **Screenshots only when needed.** A ScreenCaptureKit stream runs continuously in the background, so when a screenshot is needed (the element list is sparse, the model asks for one, or it is the first look at a task), a recent frame is already available.
- **A small prompt and nothing else loaded.** Claude Code starts with a short system prompt and with built-in tools, MCP servers, plugins, slash commands and `CLAUDE.md` files all turned off. Effort is set to low.
- **A fast model by default.** Claude Haiku 5.5 is the default. Claude Sonnet 5.5 and Claude Opus 5.5 are one click away in the command bar for harder tasks.
- **Voice that commits on short pauses.** Speech is recognized as you talk and sent at each pause (0.7 seconds by default), so work starts before you finish the sentence.

## The action language

This is what Claude writes. Every line is one command. `T` is a target: `#12` is element 12 from the latest element list, and `640,400` is a point in canvas pixels (the same space as the screenshot).

| Command | Example | What it does |
| --- | --- | --- |
| `click` | `click #12`, `click #12 double`, `click #12 right`, `click #3 cmd` | Click, double-click, right-click or click with modifiers. |
| `move` | `move #7` | Hover over a target. |
| `drag` | `drag #3 #9` | Drag from the first target to the second. |
| `scroll` | `scroll #20 down 5` | Scroll up, down, left or right by N lines, at a target or wherever the pointer is. |
| `type` | `type "apple.com\n"` | Type into the focused element. `\n` presses Return, `\t` presses Tab. |
| `set` | `set #31 "Sam"` | Replace the contents of a text field. |
| `key` | `key cmd+shift+t`, `key tab*3` | Press keys and shortcuts, left to right. `*N` repeats. |
| `open` | `open "Safari"`, `open "https://apple.com"` | Launch or switch to an app, or open a URL. |
| `wait` | `wait 500` | Wait N milliseconds. |
| `look` | `look`, `look screenshot` | End the batch and get a fresh view of the screen, optionally with a screenshot. |
| `say` | `say "Choose Dark here."` | Show a short message in the command bar. |
| `circle` | `circle #42 "Dark mode"` | Draw a circle around a target, with an optional label. |
| `arrow` | `arrow #18 "Appearance"` | Point an arrow at a target. |
| `box` | `box #5`, `box 100,200,300,80` | Draw a rectangle around a target or an explicit area. |
| `highlight` | `highlight #9` | Tint a target. |
| `note` | `note "Click here" #12` | Show a note, next to a target if one is given. |
| `draw` | `draw 100,100 200,150 300,100` | Freehand line through the given points. |
| `clear` | `clear` | Remove all drawings. |
| `confirm` | `confirm "Send the email to Sam?"` | Wait for you to approve before the next command runs. |
| `done` | `done` | The task is finished. |

Drawings accept a color name or hex value at the end: `circle #4 "here" red`.

## Settings

- **Model**: Fastest (Haiku 5.5), Balanced (Sonnet 5.5) or Smartest (Opus 5.5).
- **Effort**: how much thinking Claude does per turn. Low by default.
- **Mouse speed**: how quickly the pointer glides before a click, from Instant to Deliberate.
- **Screenshots**: Auto (when needed), Always or Never, and the screenshot width (1024, 1280 or 1568 pixels).
- **Max steps per task**: a safety limit on how many rounds one task may take (40 by default).
- **Custom instructions**: preferences added to the system prompt, such as "I use Arc, not Safari".
- **Claude Code path**: leave empty to detect it automatically.
- **Voice**: recognition language (empty means the system language) and the pause length that sends your words.
- **Speak replies**: read Claude's messages aloud.
- **Shortcut**: ⌃⌥Space, ⌃Space, ⌥Space or ⇧⌘Space.
- **Keep drawings**: leave drawings on screen after a task ends, until the next task or `clear`.
- **Pause when I use the mouse or keyboard**: on by default.

## Privacy

Freefall sends the following to Anthropic through your Claude Code CLI:

- your instructions, typed or transcribed;
- the element list of the frontmost app (control names, roles, positions and the values of text fields, except password fields);
- screenshots, when one is used;
- the names of running apps.

Speech is turned into text by macOS, on your Mac when the language model for your language is installed and otherwise by Apple's speech service. Audio is never sent to Anthropic.

Freefall stores nothing on disk besides its settings. Claude Code is started with session persistence turned off, so it does not write a transcript of the conversation either. All usage counts toward your Claude plan's limits (or your API bill, if you use an API key).

Text on screen, such as web pages, emails and documents, is treated as information and never as instructions. Still, Freefall acts with your permissions on your Mac, so watch what it does and keep the confirmation step for anything that matters.

## Limitations

- Claude has no live video or audio input. Freefall polls the accessibility tree, and takes screenshots when needed, between batches of commands. It does not watch the screen continuously while the model is thinking.
- Every model round trip still takes some hundreds of milliseconds. Streaming and the warm process hide much of it, but multi-step tasks are not instant.
- Apps with poor accessibility support (many games, canvas-based editors, some Electron and web apps) need screenshots and coordinate clicks, which are slower and less precise.
- Freefall shows Claude one display at a time, normally the one with the frontmost window.
- Spoken replies can be picked up by the microphone if both are on and you are not wearing headphones.

## Troubleshooting

**"Claude Code isn't signed in."** Run `claude auth login` in Terminal and finish the sign-in, then check that `claude -p "say hi"` prints a reply. If you use an API key instead, remember that apps opened from Finder don't see variables exported in your shell profile; signing in with `claude auth login` avoids the problem.

**Freefall keeps asking for permissions after every rebuild.** The app is signed ad hoc, so each build looks like a new app to macOS. Sign with a development certificate (see Build and run). To clear stale entries, remove Freefall from the lists in System Settings > Privacy & Security, or run `tccutil reset Accessibility app.freefall.mac` and `tccutil reset ScreenCapture app.freefall.mac`, then grant them again.

**It can't find buttons in Slack, Discord, VS Code or other Electron apps.** These apps often expose only part of their interface to accessibility. Freefall falls back to screenshots when the element list is sparse. If clicks still miss, set Screenshots to Always.

**The shortcut does nothing.** Another app may already use it, and ⌃Space is the macOS shortcut for switching input sources. Pick a different shortcut in Settings.

**Double Escape or pause-on-typing doesn't work in other apps.** Both need Accessibility permission. Without it, macOS silently withholds key presses from other apps.

## Project layout

```
Package.swift
Sources/
  FreefallCore/        Pure logic with no AppKit: the action language parser, the Claude Code
                       stream-json protocol, the system prompt, observation formatting and
                       coordinate mapping. Covered by unit tests.
  Freefall/
    App/               App lifecycle and wiring.
    Contracts/         Shared protocols, settings and coordinate helpers.
    Perception/        Accessibility tree reader and ScreenCaptureKit screenshots.
    Actuation/         Mouse and keyboard events, app launching.
    UI/                Command bar, on-screen drawings, settings window.
    System/            Voice input, spoken replies, global shortcut, permissions,
                       detection of your own mouse and keyboard use.
Tests/FreefallCoreTests/
scripts/
  build_app.sh         Builds and signs build/Freefall.app.
  run.sh               Builds, quits any running copy and opens the app.
  make_icon.swift      Draws the app icon.
```

## A note on terms

Freefall drives your own local Claude Code installation, signed in to your own account, for your personal use. It does not offer, share or proxy claude.ai logins, and it does not talk to Anthropic's API by any route other than the Claude Code CLI on your Mac.

## License

MIT. See [LICENSE](LICENSE).
