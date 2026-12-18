# Skydive Mods for macOS (v1)

## Demo Video (1m 45s with Real Voice & Audio Demos)

[![Watch the Skydive Mods Demo Video](assets/demo-poster.jpg)](https://github.com/gunhudson/skydive-mods/releases/download/v1.0/skydive-mods-demo.mp4)

> **[Watch / Download 1080p Demo Video (MP4, 13 MB)](https://github.com/gunhudson/skydive-mods/releases/download/v1.0/skydive-mods-demo.mp4)** — includes real local Kokoro-82M (1.75x) voice output, hands-free voice barge-in, auto-idle quota saver, gentle 75% Spotify ducking, and DoubleMouse blue-pointer drawing.

A bundle of local macOS add-ons for OpenAI Skydive:

1. **Fast Local Voice Companion (`Kokoro-82M`)** so Skydive can talk back out loud with natural speech, zero gaps between sentences, fast playback (`0.9x` to `2.0x`), and hands-free **Voice Barge-In** (start talking and it stops speaking immediately while keeping Skydive listening).
2. **Auto-Idle Quota Saver & Timeout Evaluator** that records how much time Skydive spends working vs sitting idle, simulates how much weekly quota you would save at different timeouts (1m, 2m, 3m, 5m), and automatically stops Skydive when you go quiet.
3. **One-Button Start/Stop Bridge (Hammerspoon)** that opens Skydive + Voice Companion + optional DoubleMouse in one press, and cleanly closes all of them on stop (including Skydive's top bar, without unpausing paused Spotify music).
4. **Gentle Spotify Ducking (Hammerspoon)** that lightly dips Spotify to 75% volume while Skydive talks and smoothly restores it afterward.
5. **DoubleMouse Blue-Pointer Hold-to-Draw (Hammerspoon + Swift)** so you can point and draw on screen with a second mouse while Skydive uses your main mouse, without triggering Skydive's keyboard or mouse interruption listener.
6. **Skydive Custom Instructions Starter Block** tuned for fast incremental speech and weekly quota discipline.

> **Heads-up (v1):** These mods are fresh v1 tooling built for Apple Silicon Macs (macOS 14+). Everything runs 100% locally on `127.0.0.1` with no cloud TTS keys or telemetry.

---

## Why the Auto-Idle Quota Saver Matters

Even when Skydive is sitting quietly and passively listening, **idle listening still burns your shared weekly ChatGPT Pro / Codex / Skydive pool** (because the screen and audio session stay open).

The local Usage & Auto-Idle page at `http://127.0.0.1:8765/usage` lets you:
- Measure active vs idle listening time locally (stores only timestamps and state transitions, never text or audio).
- Compare timeout thresholds (e.g., 2 min vs 3 min vs 5 min) against your own real sessions to see estimated quota saved vs false cut-offs.
- Turn on automatic idle stop once you pick a timeout you like.

---

## Installing with an AI Agent

If you hand this repo link to an AI coding agent (Claude Code, Codex, Cursor, etc.), it can install and wire up the whole stack for you:

1. **Core Voice Companion + Auto-Idle Saver (required):**
   - Ensure Xcode Command Line Tools (`xcode-select --install`) and Python 3.10 to 3.13 (`brew install python@3.12`) are installed.
   - Clone into `~/skydive-mods` and run `./scripts/setup_kokoro.sh` (creates `.venv`, installs pinned `kokoro-onnx` packages, downloads + SHA-256 verifies ~337 MB Kokoro v1.0 models, and builds + signs the 3 native Swift binaries).
   - Start with `./scripts/start.sh` (and optionally run `./scripts/install_autostart.sh` to auto-start on Mac login).
2. **Hammerspoon Mods (optional, needed for auto-idle auto-stop, one-button toggle, Spotify ducking, and drawing):**
   - Install with `brew install --cask hammerspoon` (or from [hammerspoon.org](https://www.hammerspoon.org/)).
   - Add the snippet from `hammerspoon/init_example.lua` to `~/.hammerspoon/init.lua` and reload Hammerspoon.
   - Have the user grant Hammerspoon **Accessibility** (and **Screen Recording** if using blue-pointer drawing) in System Settings -> Privacy & Security.
3. **DoubleMouse (optional, only if you want a 2nd mouse for pointing/drawing while Skydive drives your main cursor):**
   - Open-source macOS app (`com.franxc.doublemouse`). Download the latest release from [github.com/franciscoxc/DoubleMouse/releases/latest](https://github.com/franciscoxc/DoubleMouse/releases/latest) (site: [franxc.com/doublemouse](https://franxc.com/doublemouse/)) and install `DoubleMouse.app` to `/Applications/DoubleMouse.app`.
   - Have the user grant DoubleMouse **Accessibility** and **Input Monitoring** permissions on first launch.
4. **Skydive Custom Instructions:**
   - Copy the starter prompt from `docs/skydive-custom-instructions.md` into **ChatGPT -> Settings -> Integrations -> Skydive -> Custom instructions -> Edit**.
5. **Voice Barge-In (optional):**
   - Check **Voice barge-in** in the Voice Companion window and click Allow on the macOS **Microphone** permission prompt.

*(Agents: always confirm with the user before installing apps or changing macOS permissions, and never auto-grant privacy prompts.)*

---

## Quick Start (Voice Companion + Auto-Idle Recorder)

### Requirements
- macOS 14+ (tested on Apple Silicon)
- Xcode Command Line Tools (`xcode-select --install`) for `swiftc`
- Python 3.10 to 3.13 (for local Kokoro-82M; macOS built-in `say` works even without Kokoro)

### 1. Clone and run setup

```bash
git clone https://github.com/gunhudson/skydive-mods.git ~/skydive-mods
cd ~/skydive-mods
./scripts/setup_kokoro.sh
```

What `setup_kokoro.sh` does:
- Creates `.venv` and installs `kokoro-onnx` + `onnxruntime`.
- Downloads the official Kokoro-82M v1.0 model files (~337 MB total) into `models/`.
- Compiles the native macOS Swift binaries into `build/`:
  - `build/SkydiveVoiceCompanion.app` (floating speak box + menu bar icon)
  - `build/skydive-stream-player` (persistent zero-gap `AVAudioEngine` + `AVAudioUnitTimePitch` player)
  - `build/blue_pointer_tracker` (optional DoubleMouse blue-pointer tracker)

### 2. Start everything

```bash
./scripts/start.sh
```

This starts:
- Local Kokoro-82M server on `http://127.0.0.1:8880`
- Local Voice Companion & Usage API on `http://127.0.0.1:8765`
- `SkydiveVoiceCompanion.app` (press **`Control-Option-S`** anytime to focus the speak box)

Open the local web views anytime:
- Speak UI: `http://127.0.0.1:8765`
- Usage & Auto-Idle Evaluator: `http://127.0.0.1:8765/usage`

Stop everything cleanly with:

```bash
./scripts/stop.sh
```

Want it to start automatically every time you log in to your Mac?

```bash
./scripts/install_autostart.sh      # installs a user LaunchAgent (use --headless for API+Kokoro only)
./scripts/uninstall_autostart.sh    # removes it anytime
```

### 3. Add the Skydive Custom Instructions

Copy the prompt from [docs/skydive-custom-instructions.md](docs/skydive-custom-instructions.md) into **ChatGPT -> Settings -> Integrations -> Skydive -> Custom instructions -> Edit**.

---

## Controls & Shortcuts

| Shortcut | What it does |
| --- | --- |
| `Control-Option-S` | Show and focus the floating speak box (or speak clipboard if Clipboard Mode is checked) |
| `Return` (in speak box) | Speak immediately and clear the box; subsequent lines queue in FIFO order |
| `Shift-Return` | Insert a newline without submitting |
| `Esc` (in speak box) | Stop speech and clear queued audio (does **not** stop Skydive) |
| `Control-Option-.` | Global voice-only interrupt from any app (stops speech, keeps Skydive listening) |

### Hands-Free Voice Barge-In

Check **Voice Barge-In** in the companion window (macOS will ask for Microphone permission for `Skydive Voice Companion`). While the companion is speaking, it watches your mic energy and stops speaking as soon as you start talking, without ending your Skydive session.

---

## Optional Hammerspoon Mods

Install [Hammerspoon](https://www.hammerspoon.org/) and grant it **Accessibility** permission (and **Screen Recording** if you want DoubleMouse blue-pointer drawing).

Copy the snippet from [hammerspoon/init_example.lua](hammerspoon/init_example.lua) into `~/.hammerspoon/init.lua` and reload Hammerspoon.

### 1. One-Button Toggle + Auto-Idle Stopper (`hammerspoon/skydive_bridge.lua`)
- Press your chosen hotkey (default `F17` for a macro keypad, or change to any combo like `Ctrl+Opt+Space`) to launch Skydive, enter talking mode, open Voice Companion, and optionally launch DoubleMouse.
- Press it again to stop Skydive, close its top bar, close Voice Companion, and cleanly quit DoubleMouse.
- Polls `http://127.0.0.1:8765/skydive/state` every few seconds so your configured idle timeout automatically stops Skydive when you walk away or go quiet.
- Includes a Spotify pause guard so stopping Skydive never accidentally unpauses paused music.

### 2. Gentle Spotify Ducking (`hammerspoon/spotify_ducking.lua`)
- Automatically dips Spotify to **75% volume** (never muted) while Voice Companion speaks and ramps back smoothly afterward.
- Works out of the box whenever Hammerspoon is running (the API sends `hammerspoon://skydive-duck` automatically).
- Respects manual volume changes if you adjust Spotify mid-sentence, and never starts paused music.
- Tune the factor with `SKYDIVE_SPOTIFY_DUCK_FACTOR=0.75` or disable with `SKYDIVE_SPOTIFY_DUCK=0`.

### 3. DoubleMouse Blue-Pointer Hold-to-Draw (`hammerspoon/blue_pointer_draw.lua`)
- If you use [DoubleMouse](https://github.com/franciscoxc/DoubleMouse) ([site](https://franxc.com/doublemouse/)) with a second mouse to point while Skydive drives your main cursor, hold `F19` (configurable) to draw smooth fading red strokes along the blue pointer, and release to stop.
- Never moves the system mouse, never sends mouse clicks, and swallows the draw key inside `kCGSessionEventTap` before Skydive's keyboard interruption listener sees it.
- Includes fading Pen, Arrow, Highlighter, plus stay-on-screen color Pens, Arrows, and Ellipses. Cycle presets with `Ctrl+Opt+Cmd+[` / `]` (or a volume dial while drawing), click the top swatch pill in normal draw mode, and press `Esc` to clear.
- Outside DoubleMouse mode, tapping the same key (or `Ctrl+Opt+Cmd+D`) toggles normal click-drag screen drawing.

---

## Key Technical Notes & Lessons Learned

- **Natural speech at `1.5x` / `1.75x` / `2.0x`:** Kokoro-82M starts clipping opening phonemes when run directly at `>= 1.5x` speed. We cap Kokoro's internal synthesis at `1.25x` (preserving clean word starts) and apply Apple's real-time `AVAudioUnitTimePitch` inside `StreamPlayer.swift` for smooth high-speed playback with zero gaps.
- **Zero-gap playback:** Instead of spawning `afplay` per chunk (which adds 60 to 120 ms spawn pauses), `build/skydive-stream-player` keeps one persistent `AVAudioEngine` alive and schedules raw 24 kHz PCM frames back to back with natural sentence/clause pauses.
- **DoubleMouse Bluetooth mouse quirk:** Toggling DoubleMouse's menu item off can sometimes leave a Bluetooth secondary mouse stuck in HID-seized state on macOS. Quitting `DoubleMouse.app` on stop and relaunching it on start releases the mouse cleanly every time.
- **Why `kCGSessionEventTap` for drawing:** Standard Carbon hotkeys and slow event taps let stray key events leak into Skydive's `kCGAnnotatedSessionEventTap`, interrupting Skydive's typing. Keeping the Hammerspoon event tap completely free of synchronous IPC swallows the hold key cleanly.

---

## Running Tests

```bash
python3 -m unittest discover -s tests -p 'test_*.py' -v
```

## License

MIT. See [LICENSE](LICENSE).
