# PersianFlow

100% local, offline Persian voice dictation for macOS — hold `Right Command (⌘)` in any app, speak naturally in Persian, and release to paste accurate colloquial Persian text directly at your cursor.

Powered by [`givia/whisper-large-v3-turbo-persian`](https://huggingface.co/givia/whisper-large-v3-turbo-persian) (v6) running on Apple Silicon Metal GPU via a warm local `whisper-server` (`whisper.cpp`). Zero cloud calls, zero API keys, zero latency from model reloads.

## Features

- **Hold-to-Talk on `Right ⌘` (CmdFlip-Safe)**: Hold `Right Command (⌘)` for 320ms+ in any app to record and release to transcribe and paste. Quick taps (`<= 300ms`) remain untouched for keyboard-layout switchers like [CmdFlip](https://github.com/helloalihaji/CmdFlip), and modifier chords (`Right ⌘ + C/V/Tab`) abort cleanly.
- **Instant Local Metal GPU Inference**: Keeps `whisper-server` warm on `127.0.0.1:18178` using an 8-bit quantized (`q8_0`, ~834 MB) build of `persian-v3-turbo` v6 — transcribing typical spoken Persian clips in ~1 second on Apple M1 Pro.
- **Natural Colloquial Persian**: Preserves spoken Persian («نمی‌دونم»، «میشه»، «داره»), half-spaces (نیم‌فاصله), and punctuation («،», «.», «؟»).
- **Minimal Floating Voice Pill**: Non-activating dark capsule (`NSPanel`) with live 5-bar green voice waveform visible across all macOS Spaces and full-screen windows without stealing focus.
- **Flexible Trigger Modes**: Switch between **Hold to Talk**, **Single-Click Toggle**, or optional **Double-Tap for Hands-Free**, and choose from `Right ⌘`, `Right ⌥`, `Left ⌥`, `Right ⌃`, or `Fn / Globe` in the Menu Bar.
- **Zero-Loss Transcript Vault & Crash Recovery**: Streams live recording checkpoints to disk every ~1.5s, persists the complete `.wav` file before transcription, saves up to 50 transcripts permanently in `~/Library/Application Support/PersianFlow/history.json`, keeps the last 20 audio recordings for 1-click Retry, and automatically recovers & transcribes any recording interrupted by a crash or restart.
- **Instant Menu Bar History & Searchable Vault Window**: Access **Copy Last Transcript**, your latest 6 transcripts with live status/retry directly at the top of the Menu Bar, or open the full RTL-friendly searchable **Transcript Vault** window.
- **Clipboard Preservation**: Snapshots `NSPasteboard` (skipping password-manager concealed items), pastes transiently into your active app without polluting clipboard managers, and restores your prior clipboard automatically.
- **Audio & Video File Transcription**: Pick any `.mp3`, `.m4a`, `.wav`, `.ogg`, or `.mp4` file from the Menu Bar (`Transcribe Audio/Video File…`) to transcribe locally via `ffmpeg` + `whisper-server` and copy the result.
- **Native Swift 6**: Compiled directly with `swiftc` against macOS system frameworks — no Electron, no Python runtime required for dictation.

## Requirements

- macOS 14.0 (Sonoma) or later (Apple Silicon recommended for Metal GPU acceleration)
- Xcode Command Line Tools (`xcode-select --install`)
- [Homebrew](https://brew.sh) + `whisper-cpp` (`brew install whisper-cpp`)
- Optional: `ffmpeg` (`brew install ffmpeg`) for the Menu Bar audio/video file transcription feature

## Quick Install

```zsh
git clone https://github.com/helloalihaji/PersianFlow.git
cd PersianFlow
./install.sh
```

What `./install.sh` does automatically:
1. Installs `whisper-cpp` via Homebrew if `whisper-server` is not already installed.
2. Downloads `givia/whisper-large-v3-turbo-persian` (v6 GGML) and quantizes it to `q8_0` (~834 MB) into `~/Library/Application Support/PersianFlow/models/` (pass `--skip-model` to skip or run `./scripts/download-model.sh --fp16` to keep full FP16).
3. Compiles `Sources/*.swift` (Swift 6) into `~/Applications/PersianFlow.app` and signs it with a local `PersianFlow Local Dev` certificate in your Login Keychain so Accessibility and Microphone permissions persist across rebuilds.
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
               WhisperEngine (local warm whisper-server on 127.0.0.1:18178, Metal GPU)
                      │
                      ▼
                PasteEngine (transient NSPasteboard + CGEvent ⌘V + clipboard restore)
```

## Privacy

- **100% Offline & Local**: Microphone audio never leaves your Mac. Zero telemetry, zero analytics, and zero network requests during dictation (network is used only once during initial model download from Hugging Face).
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
# Also remove downloaded model weights (~834 MB):
./uninstall.sh --remove-model
# Also reset macOS Accessibility & Microphone entries:
./uninstall.sh --reset-permissions
```

## Attribution & Licenses

- **PersianFlow** app source code is licensed under the [MIT License](LICENSE).
- **Speech recognition model**: [`givia/whisper-large-v3-turbo-persian`](https://huggingface.co/givia/whisper-large-v3-turbo-persian) by Seyed Ali Javadi Kivi (`givia`), fine-tuned from `openai/whisper-large-v3-turbo`, licensed under [CC-BY-4.0](https://creativecommons.org/licenses/by/4.0/).
- **Local inference engine**: [`whisper.cpp`](https://github.com/ggml-org/whisper.cpp) (MIT License).
