# PersianFlow

100% local, offline Persian voice dictation for macOS — hold `Right Command (⌘)` in any app, speak naturally in Persian, and release to paste accurate colloquial Persian text directly at your cursor.

Powered by [**TinyASR**](https://github.com/dkaraush/tinyasr) (`TelegramMessenger/TinyASR` Persian v2, ~34 MB INT4 quantized Zapformer + Silero VAD + TinyPar) compiled natively and linked **in-process** into `PersianFlow.app` with Apple Silicon GCD multi-core acceleration. Zero cloud calls, zero external background server daemon, ~45 MB RAM footprint, sub-second cold start.

## Features

- **Live In-Field Streaming Typing**: Watch Persian words appear directly inside your currently focused input field as you speak using TinyASR's live streaming session (`tinyasr_session_*`), with hybrid native Accessibility + Unicode `CGEvent` injection, 1-word frontier stabilization to minimize jitter, community fix for `tinyasr#30` (preventing dropped first words after sentence commits), instant `Esc` undo, and a Menu Bar toggle (`Preferences → Live Typing While Speaking`).
- **Auto-Leveling for Quiet Speech**: Adaptive noise-floor-aware streaming & batch leveling raises distant or whispered speech toward `-32 dBFS` before Silero VAD without amplifying steady room noise or touching normal-volume audio (`Preferences → Auto-Level Quiet Speech`).
- **Custom Dictionary & Active Window Context Biasing**: Add custom Persian/English names, brands, ZWNJ compounds, and tech terms (`Preferences → Custom Dictionary…`, stored in `~/Library/Application Support/PersianFlow/dictionary.txt`) plus optional active window title context (`Preferences → Use Active Window Context`) fed directly into TinyASR's in-beam shallow-fusion context graph.
- **Hold-to-Talk on `Right ⌘` (CmdFlip-Safe)**: Hold `Right Command (⌘)` for 320ms+ in any app to record and release to transcribe and paste. Quick taps (`<= 300ms`) remain untouched for keyboard-layout switchers like [CmdFlip](https://github.com/helloalihaji/CmdFlip), and modifier chords (`Right ⌘ + C/V/Tab`) abort cleanly.
- **Ultra-Light & Fast In-Process Inference**: Runs `libtinyasr.a` directly inside `PersianFlow.app` using Apple Silicon SIMD (`dotprod`/`i8mm`/NEON) + Grand Central Dispatch across Performance cores — **~34 MB** model download (`fa.tzf`), **~0.3s** startup, **~45 MB** RAM, and **~25×+ realtime** full-context (`beam=4`) transcription on Apple M1 Pro.
- **Natural Colloquial Persian + Inline English**: Uses TinyASR's Persian v2 (`fa.tzf`) model with ZWNJ (نیم‌فاصله) preservation, spoken colloquial Persian, punctuation («،», «.», «؟»), native English code-switching, and automatic paragraph formatting (`tinypar`) for long recordings (>300 chars).
- **Minimal Floating Voice Pill**: Non-activating dark capsule (`NSPanel`) with live 5-bar green voice waveform visible across all macOS Spaces and full-screen windows without stealing focus.
- **Flexible Trigger Modes**: Switch between **Hold to Talk**, **Single-Click Toggle**, or optional **Double-Tap for Hands-Free**, and choose from `Right ⌘`, `Right ⌥`, `Left ⌥`, `Right ⌃`, or `Fn / Globe` in the Menu Bar.
- **Zero-Loss Transcript Vault & Crash Recovery**: Streams live recording checkpoints to disk every ~1.5s, persists the complete `.wav` file before transcription, saves up to 50 transcripts permanently in `~/Library/Application Support/PersianFlow/history.json`, keeps the last 20 audio recordings for 1-click Retry, and automatically recovers & transcribes any recording interrupted by a crash or restart.
- **Instant Menu Bar History & Searchable Vault Window**: Access **Copy Last Transcript**, your latest 6 transcripts with live status/retry directly at the top of the Menu Bar, or open the full RTL-friendly searchable **Transcript Vault** window.
- **Clipboard Preservation**: Snapshots `NSPasteboard` (skipping password-manager concealed items), pastes transiently into your active app without polluting clipboard managers, and restores your prior clipboard automatically.
- **Audio & Video File Transcription**: Pick any `.mp3`, `.m4a`, `.wav`, `.ogg`, or `.mp4` file from the Menu Bar (`Transcribe Audio/Video File…`) to transcribe locally with constant ~2–3 MB streaming audio memory via `ffmpeg` + TinyASR.
- **Native Swift 6 + Rust Static Library**: Compiled directly with `swiftc` + `libtinyasr.a` against macOS system frameworks — no Electron, no Python runtime, no external localhost server.

## Requirements

- macOS 14.0 (Sonoma) or later (Apple Silicon recommended)
- Xcode Command Line Tools (`xcode-select --install`)
- Rust toolchain (`brew install rust` — installed automatically by `./install.sh` if Homebrew is available) to build `libtinyasr.a`
- Optional: `ffmpeg` (`brew install ffmpeg`) for the Menu Bar audio/video file transcription feature

## Quick Install

```zsh
git clone https://github.com/helloalihaji/PersianFlow.git
cd PersianFlow
./install.sh
```

What `./install.sh` does automatically:
1. Builds `libtinyasr.a` from [`dkaraush/tinyasr`](https://github.com/dkaraush/tinyasr) (sparse source checkout, zero external Rust crate dependencies) via `./scripts/build-tinyasr.sh`.
2. Downloads TinyASR Persian v2 (`fa.tzf`, ~34 MB), Silero VAD (`silero_vad.onnx`, ~1.9 MB), and TinyPar (`tinypar.tpar`, ~715 KB) from [`TelegramMessenger/TinyASR`](https://huggingface.co/TelegramMessenger/TinyASR) into `~/Library/Application Support/PersianFlow/models/` (pass `--skip-model` to skip, or run `./scripts/download-model.sh --en-fa` to use the bilingual `en-fa.tzf` model instead).
3. Compiles `Sources/*.swift` (Swift 6) linked directly with `libtinyasr.a` into `~/Applications/PersianFlow.app` and signs it with a local `PersianFlow Local Dev` certificate in your Login Keychain so Accessibility and Microphone permissions persist across rebuilds.
4. Installs and starts the `dev.persianflow.app` `LaunchAgent` so PersianFlow runs cleanly in your Menu Bar on login.

### First-Run Permissions

1. **Accessibility**: Enable **PersianFlow** in **System Settings → Privacy & Security → Accessibility** (needed to detect `Right ⌘` globally and paste via `⌘V`).
2. **Microphone**: Click **Allow** when macOS asks for microphone access (or enable in **System Settings → Privacy & Security → Microphone**).

## Usage & Shortcuts

| Action | Shortcut | Behavior |
| --- | --- | --- |
| Hold-to-Talk (default) | Hold `Right ⌘` (320ms+) | Starts recording; release to transcribe locally and paste at cursor |
| Cancel | `Esc` while recording or transcribing | Cancels immediately without pasting |
| Hands-Free Mode | Double-tap `Right ⌘` | Optional (toggle in Menu Bar); tap again to stop and paste |
| Single-Click Toggle | Mode → `Single-Click Toggle` | Tap once to start recording, tap again to stop and paste |
| Manual / File | Menu Bar | `Start Dictation Now` or `Transcribe Audio/Video File…` |

## Architecture

```text
Right ⌘ Hold ─► HotkeyMonitor (NSEvent flagsChanged, IOKit device masks)
                      │
                      ▼
               AudioRecorder (AVAudioEngine → 16 kHz mono Int16 PCM WAV + live RMS)
                      │
                      ▼
               TinyASREngine (in-process libtinyasr.a · fa.tzf + Silero VAD + GCD P-cores)
                      │
                      ▼
                PasteEngine (transient NSPasteboard + CGEvent ⌘V + clipboard restore)
```

## Privacy

- **100% Offline & Local**: Microphone audio never leaves your Mac. Zero telemetry, zero analytics, zero local network ports, and zero network requests during dictation (network is used only once during initial model download from Hugging Face).
- **Local Transcript Vault**: Saved transcripts (`~/Library/Application Support/PersianFlow/history.json`, up to 50 entries) and recent audio backups (`recordings/`, last 20 `.wav` files) remain strictly on your Mac and can be cleared anytime from the History window or `./uninstall.sh --remove-model`. The rotating debug log (`~/Library/Logs/PersianFlow.log`) records timings and character counts rather than spoken text.

## Development & Testing

Run the Swift 6 verification suite (`-warnings-as-errors`):

```zsh
./test.sh
```

See [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md) for diagnostics and common fixes.

## Uninstall

```zsh
./uninstall.sh
# Also remove downloaded TinyASR models (~41 MB) and local vault:
./uninstall.sh --remove-model
# Also reset macOS Accessibility & Microphone entries:
./uninstall.sh --reset-permissions
```

## Attribution & Licenses

- **Speech recognition engine & models**: [`tinyasr`](https://github.com/dkaraush/tinyasr) and [`TelegramMessenger/TinyASR`](https://huggingface.co/TelegramMessenger/TinyASR) models (`fa.tzf`, `tinypar.tpar`), licensed under [GPL-3.0-or-later](https://www.gnu.org/licenses/gpl-3.0.en.html).
- **Voice Activity Detection**: [Silero VAD](https://github.com/snakers4/silero-vad) (MIT License).
- **PersianFlow** Swift macOS wrapper code: originally MIT; binaries distributed linked with `tinyasr` are subject to GPL-3.0-or-later.
