#!/bin/bash
# Download the whisper.cpp model used by start.sh (~547 MB) into models/
set -euo pipefail
cd "$(dirname "$0")/.."
MODEL="ggml-large-v3-turbo-q5_0.bin"
URL="https://huggingface.co/ggerganov/whisper.cpp/resolve/main/$MODEL"
mkdir -p models
if [[ -f "models/$MODEL" ]]; then echo "models/$MODEL already exists"; exit 0; fi
curl -L --fail --progress-bar -o "models/$MODEL.part" "$URL"
mv "models/$MODEL.part" "models/$MODEL"
echo "Saved models/$MODEL"
