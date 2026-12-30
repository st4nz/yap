#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
mkdir -p models

BASE="https://raw.githubusercontent.com/dkaraush/tinyasr/main/models"

if [ ! -f models/en-fa.tzf ]; then
  echo "Downloading en-fa.tzf.gz (~29 MB)..."
  curl -fL "$BASE/en-fa.tzf.gz" | gunzip -c > models/en-fa.tzf
fi

if [ ! -f models/silero_vad.onnx ]; then
  echo "Downloading silero_vad.onnx.gz (~1.8 MB)..."
  curl -fL "$BASE/silero_vad.onnx.gz" | gunzip -c > models/silero_vad.onnx
fi

ls -lh models/en-fa.tzf models/silero_vad.onnx
