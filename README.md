<img src="assets/icon.svg" width="72" alt="AIFirstEditor icon">

# AIFirstEditor

A native video editor for Mac with an AI editor in the side panel. Cut by hand on the timeline, or say what you want and watch the timeline change. Every AI edit is an ordinary edit you can undo.

## What it does

- **Timeline editing:** split, trim, move, copy, duplicate, close gaps, speed, freeze frames, detached audio, markers, layers, transitions.
- **Text-based editing:** speech is transcribed on the Mac; delete words to cut the video, or remove pauses and filler words in one step.
- **Captions, titles, colour and effects**, drawn by the same renderer in the preview and the export.
- **Export** up to 4K in H.264, HEVC or ProRes using the Mac's hardware encoder.
- **AI chat** with Claude, ChatGPT, or any service that speaks the OpenAI chat format, including models running on your own Mac.
- **Several projects at once** in tabs and windows, each with its own chat, so more than one AI can work at a time.

## Requirements

- macOS 26 or later on Apple silicon
- Swift 6.2 or later: the Command Line Tools are enough (`xcode-select --install`), full Xcode is optional

## Build and run

```sh
scripts/build-app.sh --open    # builds dist/AIFirstEditor.app and opens it
scripts/test.sh                # runs the tests
scripts/snapshot.sh home home.png   # draws a screen to a PNG without opening a window
```

## Connect an AI

Open **Settings › AI connections**.

| Option | What you need |
|---|---|
| Claude (Claude Code CLI) | [Claude Code](https://claude.com/claude-code) installed and signed in |
| ChatGPT (Codex CLI) | [Codex](https://openai.com/codex) installed and signed in |
| Claude API, OpenAI API | Your own API key, kept in the macOS Keychain |
| Other | The address of an OpenAI-compatible service such as Gemini, OpenRouter, Ollama or LM Studio, and a key if it needs one |

What the AI receives: your message, the project's structure, the transcript, and small still frames when it asks to look at the footage. Video files themselves are not uploaded. With a local model nothing leaves the Mac.

## Keys

| Key | Action | Key | Action |
|---|---|---|---|
| Space, K | Play or pause | S | Split at playhead |
| ← → | One frame (⇧ ten) | Q / W | Trim start / end to playhead |
| ↑ ↓ | Previous / next cut | F | Freeze frame |
| ⌥← ⌥→ | Nudge selection | M | Marker |
| ⌫ | Delete | N / R | Snapping / close gaps |
| ⌘E | Export | ⌘0 | Fit timeline |

## Where things are

| Folder | Contents |
|---|---|
| `Sources/EditorCore` | The project model and every edit operation. No media frameworks |
| `Sources/EditorEngine` | Playback, rendering, export, transcription, saving |
| `Sources/EditorAI` | The editing tools, the local tool server and the AI connections |
| `Sources/AIFirstEditor` | The app's interface |

Projects are saved in `~/Library/Application Support/AIFirstEditor`. Footage stays where it is and is never changed.

Why it is built this way: [docs/tech-stack.md](docs/tech-stack.md).
