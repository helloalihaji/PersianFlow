# PersianFlow

**Local, offline Persian voice dictation for macOS.** Hold `Right ⌘` in any app, speak Persian, release, and the text is pasted at your cursor.

![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)
![Platform: macOS 14+](https://img.shields.io/badge/platform-macOS%2014%2B-lightgrey.svg)
![Swift 6](https://img.shields.io/badge/Swift-6-orange.svg)

PersianFlow is a small menu bar app written in Swift 6. It records your voice with `AVAudioEngine`, sends the audio to a `whisper-server` (from [`whisper.cpp`](https://github.com/ggml-org/whisper.cpp)) running on `127.0.0.1`, and pastes the transcript into whatever app has focus. Speech recognition uses [`givia/whisper-large-v3-turbo-persian`](https://huggingface.co/givia/whisper-large-v3-turbo-persian) (v6), a Whisper model fine-tuned for Persian.

The server stays loaded in the background, so the model is not reloaded for each dictation. You need no cloud service or API key. The only network access is the one-time model download from Hugging Face during install.

---

## Table of contents

- [Features](#features)
- [How it works](#how-it-works)
- [Requirements](#requirements)
- [Installation](#installation)
- [Permissions](#permissions)
- [Usage](#usage)
- [Settings](#settings)
- [Files and data locations](#files-and-data-locations)
- [Project structure](#project-structure)
- [Development and testing](#development-and-testing)
- [Troubleshooting](#troubleshooting)
- [Privacy](#privacy)
- [Uninstall](#uninstall)
- [Attribution and licenses](#attribution-and-licenses)

---

## Features

- **Hold-to-talk on `Right ⌘`, safe to use with CmdFlip.** Hold `Right Command` for at least 320 ms to start recording, then release to transcribe and paste. Quick taps of 300 ms or less are ignored, so tap-based keyboard-layout switchers such as [CmdFlip](https://github.com/helloalihaji/CmdFlip) keep working. Chords such as `Right ⌘ + C`, `Right ⌘ + V` or `Right ⌘ + Tab` cancel cleanly instead of starting a recording.
- **Several trigger keys and modes.** You can use `Right ⌘`, `Right ⌥`, `Left ⌥`, `Right ⌃` or `Fn / Globe` as the trigger key. Modes are **Hold to Talk**, **Single-Click Toggle**, and an optional **Double-Tap for Hands-Free**. Trigger keys other than `Right ⌘` activate after 160 ms.
- **The model stays loaded on the GPU.** `whisper-server` runs on `127.0.0.1:18178` with Metal acceleration on Apple Silicon. By default it uses an 8-bit quantized (`q8_0`, about 834 MB) build of `persian-v3-turbo` v6. In the author's tests on an M1 Pro, short clips took about a second to transcribe.
- **Natural colloquial Persian.** The model keeps spoken forms such as «نمی‌دونم»، «میشه»، «داره», half-spaces (نیم‌فاصله) and Persian punctuation («،», «.», «؟»).
- **Floating voice pill.** A dark, non-activating `NSPanel` capsule with a live 5-bar waveform. It shows on every Space and over full-screen apps without taking focus.
- **Recordings survive crashes.**
  - While you record, audio is written to disk about every 1.5 seconds.
  - The full `.wav` file is saved before transcription starts.
  - If the app crashes or the Mac restarts mid-dictation, the interrupted recording is recovered and transcribed automatically on the next launch.
- **Transcript history.**
  - The 50 most recent transcripts are kept in `history.json`, along with the audio of the 20 most recent recordings so you can retry with one click.
  - The menu bar shows **Copy Last Transcript** and your 6 latest transcripts with their status. Clicking one copies it, or retries it if it failed.
  - **Open Transcript History…** opens a searchable, RTL-friendly vault window.
- **Your clipboard is preserved.** PersianFlow saves the current `NSPasteboard` contents, pastes the transcript with a synthetic `⌘V`, then puts your previous clipboard back. Items that password managers mark as concealed are not copied. If macOS **Secure Event Input** is on (for example, a password field has focus), the transcript is copied to the clipboard instead of pasted.
- **Transcribe audio and video files.** **Transcribe Audio/Video File…** in the menu bar accepts audio and movie files such as `.mp3`, `.m4a`, `.wav` or `.mp4`. `ffmpeg` converts the file to 16 kHz mono and the same local server transcribes it. The result goes to your clipboard.
- **Cancel at any time.** Press `Esc` while recording or transcribing.
- **Built with `swiftc` alone.** The app is a single Swift 6 executable that uses only Apple system frameworks. There is no Xcode project, Electron or Python runtime.

## How it works

```text
 Trigger key (Right ⌘ hold)
        │
        ▼
 HotkeyMonitor ── NSEvent flagsChanged / keyDown monitors, IOKit device-side masks
        │          (320 ms hold delay, chord & Esc cancellation)
        ▼
 AudioRecorder ── AVAudioEngine → 16 kHz mono Int16 PCM WAV + live RMS level
        │          (checkpoints to disk every ~1.5 s)
        ▼
 TranscriptStore ─ saves the .wav + history entry before transcribing
        │
        ▼
 WhisperEngine ── multipart POST to local whisper-server (127.0.0.1:18178, Metal)
        │          language = fa, model = ggml-persian-v3-turbo-v6-q8_0.bin
        ▼
 PasteEngine ──── snapshot clipboard → write transcript → CGEvent ⌘V → restore clipboard
        │
        ▼
 FloatingHUD ──── non-activating NSPanel showing recording / transcribing state
```

`FlowCoordinator` connects these components and owns the app's state: loading model, idle, recording, transcribing, notice and error. `AppDelegate` builds the menu bar UI.

When the app starts, `WhisperEngine` launches `whisper-server` from `/opt/homebrew/bin` or `/usr/local/bin` with the model it finds in `~/Library/Application Support/PersianFlow/models/`. Before starting, it stops any old server still running on port 18178, and it waits up to 60 seconds for the new server to report healthy.

## Requirements

| Requirement | Details |
| --- | --- |
| macOS | 14.0 (Sonoma) or later. The build target is `macos14.0` and `LSMinimumSystemVersion` is `14.0`. |
| Hardware | Apple Silicon is recommended for Metal GPU acceleration. The build script compiles for the machine's own architecture (`uname -m`). |
| Toolchain | Xcode Command Line Tools with a Swift 6 compiler (`xcode-select --install`) |
| Speech engine | [Homebrew](https://brew.sh) + `whisper-cpp`, which provides `whisper-server` and `whisper-quantize`. `install.sh` installs it if it is missing. |
| Disk | About 834 MB for the quantized model, or about 1.62 GB if you keep the full FP16 model |
| Optional | `ffmpeg` (`brew install ffmpeg`), needed only for audio/video file transcription |

## Installation

```zsh
git clone https://github.com/helloalihaji/PersianFlow.git
cd PersianFlow
./install.sh
```

`./install.sh` does the following:

1. Installs `whisper-cpp` with Homebrew if `whisper-server` isn't found in `/opt/homebrew/bin` or `/usr/local/bin`.
2. Runs `scripts/download-model.sh`. The script downloads `givia/whisper-large-v3-turbo-persian` (v6, GGML, about 1.62 GB), quantizes it to `q8_0` (about 834 MB) and stores it in `~/Library/Application Support/PersianFlow/models/`.
3. Compiles `Sources/*.swift` with `swiftc -O -swift-version 6` into `build/PersianFlow.app`, then copies the app to `~/Applications/PersianFlow.app`.
4. Signs the app with a self-signed `PersianFlow Local Dev` code-signing certificate. If the certificate isn't in your login keychain yet, the script creates it there. Because the signature stays the same, macOS keeps the Accessibility and Microphone permissions when you rebuild.
5. Writes and loads a LaunchAgent, `~/Library/LaunchAgents/dev.persianflow.app.plist`, with `RunAtLoad` and `KeepAlive`. PersianFlow then starts at login and restarts if it quits unexpectedly.

### Install options

| Flag | Effect |
| --- | --- |
| `--skip-model` | Skip the model download, for example if you already have one |
| `--adhoc` | Sign ad hoc instead of with the local certificate. You may need to grant permissions again after each rebuild. |
| `--reset-permissions` | Reset the Accessibility and Microphone entries for the bundle ID during install |

You can override two settings with environment variables: `PERSIANFLOW_BUNDLE_ID` (default `dev.persianflow.app`) and `PERSIANFLOW_SIGN_IDENTITY` (default `PersianFlow Local Dev`).

### Model options

```zsh
./scripts/download-model.sh           # download + quantize to q8_0 (default, ~834 MB)
./scripts/download-model.sh --fp16    # keep the full FP16 model (~1.62 GB)
./scripts/download-model.sh --force   # re-download even if a model already exists
```

The app looks for the model in this order: `ggml-persian-v3-turbo-v6-q8_0.bin`, `ggml-persian-v3-turbo-v6-fp16.bin`, `ggml-persian-v3-turbo.bin`, then any other `.bin` file in the models folder. If `whisper-quantize` isn't available, the script keeps the FP16 file.

## Permissions

PersianFlow asks for only two permissions:

1. **Accessibility.** PersianFlow needs it to detect the trigger key globally and to send `⌘V` into the active app. Turn on **PersianFlow** in **System Settings → Privacy & Security → Accessibility**. Until you do, the menu bar shows **Open Accessibility Settings…**.
2. **Microphone.** Click **Allow** when macOS asks. To change it later, go to **System Settings → Privacy & Security → Microphone**, or use **Grant / Open Microphone Settings…** in the menu bar.

## Usage

| Action | How | Behavior |
| --- | --- | --- |
| Hold to talk (default) | Hold `Right ⌘` for 320 ms or more | Recording starts. Release to transcribe and paste at the cursor. |
| Cancel | `Esc` while recording or transcribing | Stops right away without pasting |
| Hands-free | Double-tap the trigger key | Requires **Double-Tap for Hands-Free** to be on. Tap again to stop and paste. |
| Single-click toggle | Choose **Mode → Single-Click Toggle** | Tap once to start recording, tap again to stop and paste |
| Manual start | Menu bar → **Start Dictation Now** | Starts recording without the hotkey |
| File transcription | Menu bar → **Transcribe Audio/Video File…** | Transcribes the file you pick and copies the text to the clipboard |
| Copy last result | Menu bar → **Copy Last Transcript** | Copies the newest transcript |
| History | Menu bar → **Open Transcript History…** | Opens the searchable vault window |

### Menu bar overview

- Status header, plus permission shortcuts when a permission is missing
- **Copy Last Transcript**, **Open Transcript History…**, and **Recent Transcripts** (latest 6; click to copy or retry)
- **Start Dictation Now** and **Transcribe Audio/Video File…**
- **Preferences** (see [Settings](#settings)). Below the settings, this submenu also shows the active model name and has **Open Saved Recordings Folder**, **Restart Whisper Engine** and **Open Debug Log**.
- **Quit PersianFlow** (`⌘Q`)

## Settings

All settings are in the **Preferences** submenu of the menu bar and are saved in `UserDefaults`.

| Setting | Options | Default |
| --- | --- | --- |
| Trigger Key | Right Command (⌘), Right Option (⌥), Left Option (⌥), Right Control (⌃), Fn / Globe | Right Command |
| Mode | Hold to Talk (CmdFlip-safe), Single-Click Toggle | Hold to Talk |
| Double-Tap for Hands-Free | on / off | off |
| Restore Previous Clipboard | on / off | on |
| Show Floating Indicator | on / off | on |
| Sound Feedback | on / off | on |

The same submenu shows the active model and has **Open Saved Recordings Folder**, **Restart Whisper Engine** and **Open Debug Log**. Transcription language is fixed to Persian (`fa`).

## Files and data locations

| Path | Contents |
| --- | --- |
| `~/Applications/PersianFlow.app` | The installed app |
| `~/Library/LaunchAgents/dev.persianflow.app.plist` | LaunchAgent that starts the app at login |
| `~/Library/Application Support/PersianFlow/models/` | Whisper model weights |
| `~/Library/Application Support/PersianFlow/history.json` | Up to 50 saved transcripts |
| `~/Library/Application Support/PersianFlow/recordings/` | Audio of up to 20 recent recordings, plus crash-recovery checkpoints |
| `~/Library/Logs/PersianFlow.log` | Debug log. It rotates to `PersianFlow.log.old` when it reaches 1 MB. |

## Project structure

```text
PersianFlow/
├── Sources/
│   ├── Main.swift              # entry point
│   ├── AppDelegate.swift       # menu bar UI, preferences, file transcription
│   ├── FlowCoordinator.swift   # state machine wiring all components together
│   ├── HotkeyMonitor.swift     # global trigger-key detection, hold / tap / double-tap, Esc
│   ├── AudioRecorder.swift     # AVAudioEngine capture, WAV encoding, disk checkpoints
│   ├── WhisperEngine.swift     # whisper-server lifecycle + HTTP transcription, ffmpeg decode
│   ├── PasteEngine.swift       # clipboard snapshot/restore and synthetic ⌘V
│   ├── TranscriptStore.swift   # history.json, saved recordings, crash recovery
│   ├── HistoryWindow.swift     # searchable Transcript Vault window (SwiftUI)
│   ├── FloatingHUD.swift       # floating voice pill
│   └── Models.swift            # trigger keys, modes, settings, logging
├── Resources/Info.plist
├── Tests/VerifyPersianFlow.swift
├── scripts/download-model.sh
├── docs/TROUBLESHOOTING.md
├── install.sh
├── uninstall.sh
└── test.sh
```

## Development and testing

Run the verification suite. It compiles every source file except `Main.swift` together with `Tests/VerifyPersianFlow.swift`, using `-swift-version 6 -warnings-as-errors`.

```zsh
./test.sh
```

The suite covers:

- trigger-key definitions
- transcript cleaning
- the WAV header encoder
- transcript vault storage and crash recovery
- the hold-to-talk delay that keeps CmdFlip taps working
- chord cancellation, `Esc` cancellation and single-click toggle mode

To rebuild and reinstall after changing the code, run `./install.sh --skip-model`.

## Troubleshooting

The full guide is in [docs/TROUBLESHOOTING.md](docs/TROUBLESHOOTING.md). The most common cases:

- **The trigger key does nothing.** Check that PersianFlow is turned on under **Accessibility**. If you built with `--adhoc`, remove the old entry and add it again, or run `./install.sh --reset-permissions`.
- **"persian-v3-turbo is loading…" never finishes, or the model is missing.** Run `which whisper-server` and `ls -lh "$HOME/Library/Application Support/PersianFlow/models/"`. If either is missing, run `./scripts/download-model.sh` and then use **Preferences → Restart Whisper Engine**.
- **The text is copied but not pasted.** Secure Event Input is on, for example because a password field or certain terminal prompts have focus. Paste with `⌘V` yourself.
- **File transcription fails.** Install `ffmpeg` with `brew install ffmpeg`. The app looks for it in `/opt/homebrew/bin` and `/usr/local/bin`.
- **Logs and server health:**
  ```zsh
  tail -f ~/Library/Logs/PersianFlow.log
  curl -I http://127.0.0.1:18178/
  ```

### Using it alongside CmdFlip and ClaudeFlow

- **CmdFlip** switches keyboard layouts on a quick `Right ⌘` tap (300 ms or less). PersianFlow waits 320 ms before it starts recording, so both apps can share the key.
- **ClaudeFlow** uses `Right ⌥` by default, so it doesn't conflict with PersianFlow either.

## Privacy

- **Audio stays on your Mac.** Audio goes only to the `whisper-server` on `127.0.0.1`. The app has no telemetry, no analytics and no cloud API calls. The only network access is the model download from Hugging Face, done by `scripts/download-model.sh` during install.
- **Transcripts and recordings are stored locally.**
  - `history.json` holds up to 50 transcripts, and `recordings/` holds up to 20 recent `.wav` files.
  - Both stay on your Mac. You can clear them with **Clear All** in the history window, or remove the whole folder with `./uninstall.sh --remove-model`.
- **Logs don't contain transcript text.** The debug log records timings and character counts, not what you said.

## Uninstall

```zsh
./uninstall.sh                        # stop the app, remove the LaunchAgent, app bundle and logs
./uninstall.sh --remove-model         # also delete ~/Library/Application Support/PersianFlow (model, history, recordings)
./uninstall.sh --reset-permissions    # also reset the Accessibility & Microphone entries
```

The self-signed `PersianFlow Local Dev` certificate stays in your login keychain. You can delete it in **Keychain Access** if you don't need it anymore.

## Attribution and licenses

- **PersianFlow** source code: MIT. See [LICENSE](LICENSE).
- **Speech recognition model:** [`givia/whisper-large-v3-turbo-persian`](https://huggingface.co/givia/whisper-large-v3-turbo-persian) by Seyed Ali Javadi Kivi (`givia`). It is fine-tuned from `openai/whisper-large-v3-turbo` and licensed under [CC-BY-4.0](https://creativecommons.org/licenses/by/4.0/).
- **Local inference engine:** [`whisper.cpp`](https://github.com/ggml-org/whisper.cpp) (MIT).
