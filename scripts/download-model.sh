#!/bin/zsh
set -euo pipefail

MODEL_DIR="$HOME/Library/Application Support/PersianFlow/models"
BASE_URL="https://huggingface.co/TelegramMessenger/TinyASR/resolve/main/models"

ASR_MODEL="fa"
FORCE=false
WITH_PARA=true

for arg in "$@"; do
    case "$arg" in
        --en-fa) ASR_MODEL="en-fa" ;;
        --fa) ASR_MODEL="fa" ;;
        --no-para) WITH_PARA=false ;;
        --force) FORCE=true ;;
        -h|--help)
            echo "Usage: ./scripts/download-model.sh [--fa | --en-fa] [--no-para] [--force]"
            echo "  Default  : downloads TinyASR Persian v2 (fa.tzf, ~34 MB) + Silero VAD (~1.9 MB) + tinypar (~715 KB)."
            echo "  --en-fa  : downloads combined English+Persian model (en-fa.tzf, ~29 MB) instead of fa.tzf."
            echo "  --no-para: skip optional tinypar paragraphing model."
            echo "  --force  : re-download even if model files already exist."
            exit 0
            ;;
    esac
done

mkdir -p "$MODEL_DIR"

download_and_gunzip() {
    local remote_name="$1"
    local local_name="$2"
    local label="$3"
    local dest="$MODEL_DIR/$local_name"

    if [[ "$FORCE" == false && -s "$dest" ]]; then
        echo "✓ Already present: $dest ($(du -h "$dest" | awk '{print $1}'))"
        return 0
    fi

    local tmp_gz="$MODEL_DIR/.${local_name}.gz.tmp"
    local tmp_out="$MODEL_DIR/.${local_name}.tmp"
    rm -f "$tmp_gz" "$tmp_out"

    echo "Downloading $label ($remote_name)..."
    curl -L --fail --retry 3 --progress-bar -o "$tmp_gz" "$BASE_URL/$remote_name"
    gzip -dc "$tmp_gz" > "$tmp_out"
    mv "$tmp_out" "$dest"
    rm -f "$tmp_gz"
    echo "✓ Ready: $dest ($(du -h "$dest" | awk '{print $1}'))"
}

download_and_gunzip "${ASR_MODEL}.tzf.gz" "${ASR_MODEL}.tzf" "TinyASR ${ASR_MODEL} model"
download_and_gunzip "silero_vad.onnx.gz" "silero_vad.onnx" "Silero VAD"

if [[ "$WITH_PARA" == true ]]; then
    download_and_gunzip "tinypar.tpar.gz" "tinypar.tpar" "TinyPar paragraph model"
fi
