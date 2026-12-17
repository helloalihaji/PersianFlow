# Troubleshooting

## 1. Trigger Key Does Nothing

PersianFlow needs macOS **Accessibility** permission to monitor global modifier keys and send `⌘V` into the active app.

1. Open **System Settings → Privacy & Security → Accessibility**.
2. Ensure **PersianFlow** is enabled.
3. If you rebuilt with `--adhoc`, remove the stale entry and re-add `~/Applications/PersianFlow.app`, or run:
   ```zsh
   ./install.sh --reset-permissions
   ```

## 2. Microphone Not Recording

1. Open **System Settings → Privacy & Security → Microphone** and enable **PersianFlow**.
2. Or click the PersianFlow Menu Bar icon → **Grant / Open Microphone Settings…**.

## 3. "persian-v3-turbo is loading…" or Model Missing

Ensure both `whisper-server` and the model file are present:

```zsh
which whisper-server || brew install whisper-cpp
ls -lh "$HOME/Library/Application Support/PersianFlow/models/"
```

If the model directory is empty, run:

```zsh
./scripts/download-model.sh
```

Then click the PersianFlow Menu Bar icon → **Engine & Logs → Restart Whisper Engine**.

## 4. Text Copies to Clipboard Instead of Pasting

macOS enables **Secure Event Input** when a password field (or certain terminal/login prompts) is focused. PersianFlow detects this automatically and keeps the transcript on your clipboard so you can paste manually with `⌘V`.

## 5. Coexistence with CmdFlip & ClaudeFlow

- **CmdFlip (`Right ⌘` single-tap):** `CmdFlip` triggers on quick taps `<= 300ms`. PersianFlow activates Hold-to-Talk on `Right ⌘` after `320ms`, so quick taps keep switching keyboard language while holding `Right ⌘` starts Persian dictation.
- **ClaudeFlow (`Right ⌥`):** Uses Right Option by default, so both apps can run side-by-side without conflict.

## 6. Inspecting Logs & Engine Health

```zsh
tail -f ~/Library/Logs/PersianFlow.log
```

Check whether the local `whisper-server` is healthy:

```zsh
curl -I http://127.0.0.1:18178/
```
