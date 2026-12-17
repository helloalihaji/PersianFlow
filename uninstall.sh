#!/bin/zsh
set -euo pipefail

APP_NAME="PersianFlow"
BUNDLE_ID="${PERSIANFLOW_BUNDLE_ID:-dev.persianflow.app}"
INSTALL_APP="$HOME/Applications/$APP_NAME.app"
PLIST_PATH="$HOME/Library/LaunchAgents/$BUNDLE_ID.plist"
USER_UID="$(id -u)"

RESET_PERMISSIONS=false
REMOVE_MODEL=false
for arg in "$@"; do
    case "$arg" in
        --reset-permissions) RESET_PERMISSIONS=true ;;
        --remove-model) REMOVE_MODEL=true ;;
    esac
done

launchctl bootout "gui/$USER_UID/$BUNDLE_ID" 2>/dev/null || true
pkill -x "$APP_NAME" 2>/dev/null || true
pkill -f "whisper-server.*--port 18178" 2>/dev/null || true

rm -f "$PLIST_PATH"
rm -rf "$INSTALL_APP"
rm -f "$HOME/Library/Logs/PersianFlow.log"*

if [[ "$RESET_PERMISSIONS" == true ]]; then
    tccutil reset Accessibility "$BUNDLE_ID" 2>/dev/null || true
    tccutil reset Microphone "$BUNDLE_ID" 2>/dev/null || true
fi

if [[ "$REMOVE_MODEL" == true ]]; then
    rm -rf "$HOME/Library/Application Support/PersianFlow"
fi

echo "✓ Uninstalled $APP_NAME"
