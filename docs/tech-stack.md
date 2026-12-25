# Tech stack decision

**Decision:** a native Swift app. SwiftUI for panels, one custom AppKit view for the timeline, AVFoundation and Core Image on Metal for playback and rendering, VideoToolbox for encoding, Apple's on-device speech recognition.

**Date:** December 2026

## What it had to do

Edit 2K footage smoothly, use little memory, not crash, run on Mac, and let people connect the AI they already use.

## Options

| | Swift and Apple frameworks | Tauri (Rust and web view) | Electron |
|---|---|---|---|
| Video path | Frames stay in GPU-shared memory from decoder to screen | Frames must cross into a web view, or need a separate native layer | Same, plus a bundled browser |
| Codecs | Built into macOS, hardware-accelerated | Apple's through bindings, or FFmpeg | Usually FFmpeg |
| Baseline memory | No browser engine | System web view | Bundled Chromium |
| Licences | None for codecs | FFmpeg is LGPL, or GPL with x264 | Same |
| Other platforms | Mac only | Windows and Linux too | Windows and Linux too |

One published comparison measured about 409 MB for Electron and 172 MB for Tauri with six empty windows ([Hopp](https://dev.to/gethopp/tauri-vs-electron-performance-bundle-size-and-the-real-trade-offs-1el4)). We found no published test of whole video editors across these stacks, so the choice rests on the architecture above rather than on a benchmark. Several other AI editors for Mac made the same choice, including [Palmier Pro](https://github.com/palmier-io/palmier-pro) and [BashCut](https://github.com/stanleytho/BashCut).

**What we give up:** Windows and Linux. The edit model and AI tools do not depend on Apple media frameworks, but the renderer and interface would have to be rewritten.

## How it stays fast and small

- The preview renders at 720p by default and the export at full size, both through one compositor, so they match.
- Only the project in front holds a player and decoders. Projects in the background can still be edited by an AI.
- Thumbnails are small, decoded one at a time and capped at 64 MB. Waveforms are measured once and cached on disk.
- The timeline draws only visible clips, and the playhead is its own layer.
- Changes to looks, text or volume update the current player item. Only cuts rebuild it.

## How it avoids losing work

- Edits are operations on plain values: each one completes or changes nothing. A randomised test checks that clips never overlap or run past their source.
- Projects save within a second of a change by writing a new file and swapping it in, and the previous copy is kept as a fallback.
- The AI can only call editing tools. It has no access to files or the shell through this app.

## AI connections

The app runs a small tool server on the loopback address with a random token per request. Claude Code and Codex connect to it with the user's own installed command-line apps, signed in through their own login screens. The app never reads or stores those sign-ins.

**Before distributing this app**, review each provider's current terms. [Anthropic's](https://code.claude.com/docs/en/legal-and-compliance) allow a product to run a user's own unmodified Claude Code when users sign in themselves, but not to offer Claude.ai login, pass requests through a user's subscription, or use its names as branding. API keys are the simplest route for a public release.

## Sources

[AVVideoCompositing](https://developer.apple.com/documentation/avfoundation/avvideocompositing) · [Core Image and video (WWDC20)](https://developer.apple.com/videos/play/wwdc2020/10008) · [SpeechTranscriber](https://developer.apple.com/documentation/speech/speechtranscriber) · [SpeechAnalyzer (WWDC25)](https://developer.apple.com/videos/play/wwdc2025/277/) · [Codex and MCP](https://learn.chatgpt.com/docs/extend/mcp?surface=cli) · [FFmpeg licence](https://www.ffmpeg.org/legal.html) · [Tauri and Electron compared](https://betterstack.com/community/guides/scaling-nodejs/tauri-vs-electron-vs-deno-vs-electrobun/)
