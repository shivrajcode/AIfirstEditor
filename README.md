<div align="center">

<img src="assets/icon.svg" width="84" alt="AIFirstEditor icon">

# AIFirstEditor

**The video editor for Mac you can talk to.**

Cut by hand on a real timeline, or type what you want and watch the timeline change.

[**Website**](https://shivrajcode.github.io/AIfirstEditor/) · [**Download for Mac**](https://github.com/shivrajcode/AIfirstEditor/releases/latest/download/AIFirstEditor.dmg) · [All releases](https://github.com/shivrajcode/AIfirstEditor/releases)

[![Build and publish](https://github.com/shivrajcode/AIfirstEditor/actions/workflows/release.yml/badge.svg)](https://github.com/shivrajcode/AIfirstEditor/actions/workflows/release.yml)

macOS 26 or later · Apple silicon · under 2 MB to download, about 9 MB installed

<a href="https://shivrajcode.github.io/AIfirstEditor/"><img src="docs/screenshots/editor-with-chat.webp" alt="The editor: media library, video preview, AI chat and a timeline with captions, two video tracks and music"></a>

</div>

This is a real edit from one message: *"Cut the pauses and the um. Add bold captions, cut in the beach and ocean shots, and put soft music underneath."* It took 20 seconds, and the clip went from 19.2 to 10.3 seconds. Every AI edit is an ordinary edit, so you can change it by hand or undo it.

## What it does

### Edit by deleting words

Speech is turned into text on your Mac. Delete a word and it is cut from the video. Pauses go in one click, and so do filler words like "um".

<img src="docs/screenshots/transcript.webp" alt="Transcript panel with the word being spoken highlighted next to the video">

### Captions that follow the voice

Six styles light up each word as it is spoken. Change the size, position, colors and wording. Captions stay in time when you cut or change speed.

<img src="docs/screenshots/captions.webp" alt="Captions panel with style presets, size, position and color controls">

### One project, every shape

Switch between 16:9, 9:16, 1:1, 4:5 and 21:9 at any time. Add effects, color changes, titles and transitions.

<img src="docs/screenshots/vertical.webp" alt="The same project as a vertical 9:16 video, with the effects panel open">

### Dark or light

<table>
<tr>
<td width="50%"><img src="docs/screenshots/main-window.webp" alt="Home screen in the dark theme with a prompt box, recent projects and styles"></td>
<td width="50%"><img src="docs/screenshots/light.webp" alt="The editor in the light theme with the styles panel open"></td>
</tr>
</table>

### And the rest

- **Timeline:** split, trim, move, copy, close gaps, speed, freeze frames, detached audio, markers, transitions, and as many video and audio tracks as you need.
- **Export:** up to 4K in H.264, HEVC or ProRes, using the Mac's own video hardware.
- **Several projects at once:** in tabs and windows, each with its own chat. The AI keeps working while the chat is hidden.

## Install

1. [Download the app](https://github.com/shivrajcode/AIfirstEditor/releases/latest/download/AIFirstEditor.dmg), open the file and drag **AIFirstEditor** to **Applications**.
2. Open it. macOS blocks it the first time, because the app is **not notarized by Apple yet**. Click **Done**.
3. Within an hour, go to **System Settings › Privacy & Security**, scroll down and click **Open Anyway**. Confirm, and enter your login password if asked.

macOS may ask again after you install a newer version. [Apple's guide to opening such apps](https://support.apple.com/102445)

## Connect your AI

Open **Settings › AI connections**. You can edit by hand without any AI.

| Option | What you need |
|---|---|
| Claude (Claude Code CLI) | [Claude Code](https://claude.com/claude-code) installed and signed in |
| ChatGPT (Codex CLI) | [Codex](https://openai.com/codex) installed and signed in |
| Claude API, OpenAI API | Your own API key, kept in the macOS Keychain |
| Other | The address of an OpenAI-compatible service such as Gemini, OpenRouter, Ollama or LM Studio, and a key if it needs one |

**What the AI receives:** your message, the project's structure, the transcript, and small still frames when it asks to look at the footage. Video files are not uploaded. With a model running on your own Mac, nothing leaves it.

## Keyboard shortcuts

| Key | Action | Key | Action |
|---|---|---|---|
| Space, K | Play or pause | S | Split at playhead |
| ← → | One frame (⇧ for ten) | Q / W | Trim start / end to playhead |
| ↑ ↓ | Previous / next cut | F | Freeze frame |
| ⌥← ⌥→ | Nudge selection | M | Marker |
| ⌫ | Delete | N / R | Snapping / close gaps |
| ⌘E | Export | ⌘0 | Fit timeline |
| ⌘J | Show or hide the AI chat | ⇧⌘T / ⌥⌘T | Add a video / audio track |

## Build it yourself

You need Swift 6.2 or later. The Command Line Tools are enough (`xcode-select --install`), full Xcode is optional.

```sh
scripts/build-app.sh --open         # builds dist/AIFirstEditor.app and opens it
scripts/test.sh                     # runs the tests
scripts/snapshot.sh home home.png   # draws a screen to a PNG without opening a window
```

| Folder | Contents |
|---|---|
| `Sources/EditorCore` | The project model and every edit operation. No media frameworks |
| `Sources/EditorEngine` | Playback, rendering, export, transcription, saving |
| `Sources/EditorAI` | The editing tools, the local tool server and the AI connections |
| `Sources/AIFirstEditor` | The app's interface |
| `site` | The website |

Projects are saved in `~/Library/Application Support/AIFirstEditor`. Footage stays where it is and is never changed.

**Automatic releases:** every merge to `main` that changes the app runs the tests on GitHub, builds it, publishes a release and updates the website. Other merges only update the website. After changing a picture in `docs/screenshots`, run `python3 scripts/site-images.py`. Why the app is native Swift: [docs/tech-stack.md](docs/tech-stack.md).

## Credits

Footage in the pictures: [Oregon Coast Odyssey](https://commons.wikimedia.org/wiki/File:Oregon_Coast_Odyssey-_FPV_Drone_Captures_Stunning_Ocean_Views.webm) by EagleView, [CC BY 3.0](https://creativecommons.org/licenses/by/3.0/), cropped and edited.
