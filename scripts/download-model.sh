#!/bin/zsh
set -euo pipefail

MODEL_DIR="$HOME/Library/Application Support/PersianFlow/models"
FP16_PATH="$MODEL_DIR/ggml-persian-v3-turbo-v6-fp16.bin"
Q8_PATH="$MODEL_DIR/ggml-persian-v3-turbo-v6-q8_0.bin"
MODEL_URL="https://huggingface.co/givia/whisper-large-v3-turbo-persian/resolve/main/ggml-persian-v3-turbo.bin"

QUANTIZE=true
FORCE=false
for arg in "$@"; do
    case "$arg" in
        --fp16) QUANTIZE=false ;;
        --force) FORCE=true ;;
        -h|--help)
            echo "Usage: ./scripts/download-model.sh [--fp16] [--force]"
            echo "  Default: downloads persian-v3-turbo v6 and quantizes to q8_0 (~834 MB)."
            echo "  --fp16 : keep full FP16 model (~1.62 GB) without quantization."
            echo "  --force: re-download even if model file already exists."
            exit 0
            ;;
    esac
done

mkdir -p "$MODEL_DIR"

if [[ "$QUANTIZE" == true && "$FORCE" == false && -f "$Q8_PATH" ]]; then
    echo "✓ Model already present: $Q8_PATH"
    exit 0
fi

if [[ "$QUANTIZE" == false && "$FORCE" == false && -f "$FP16_PATH" ]]; then
    echo "✓ Model already present: $FP16_PATH"
    exit 0
fi

echo "Downloading givia/whisper-large-v3-turbo-persian (v6 GGML, ~1.62 GB)..."
curl -L --fail --retry 3 -C - -o "$FP16_PATH" "$MODEL_URL"

if [[ "$QUANTIZE" == true ]]; then
    QUANT_BIN="$(command -v whisper-quantize || echo /opt/homebrew/bin/whisper-quantize)"
    if [[ ! -x "$QUANT_BIN" ]]; then
        echo "whisper-quantize not found; keeping FP16 model at $FP16_PATH"
        exit 0
    fi
    echo "Quantizing model to q8_0 (~834 MB, ~5 seconds)..."
    "$QUANT_BIN" "$FP16_PATH" "$Q8_PATH" q8_0
    rm -f "$FP16_PATH"
    echo "✓ Ready: $Q8_PATH"
else
    echo "✓ Ready: $FP16_PATH"
fi
