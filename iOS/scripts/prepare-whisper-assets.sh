#!/bin/zsh
set -euo pipefail

repo_root=${0:A:h:h}
asset_dir="$repo_root/.build/whisper-assets"
model="$asset_dir/ggml-small-q8_0.bin"
expected_sha256="49c8fb02b65e6049d5fa6c04f81f53b867b5ec9540406812c643f177317f779f"
source_url="https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-small-q8_0.bin"

mkdir -p "$asset_dir"
if [[ -f "$model" ]] && [[ "$(shasum -a 256 "$model" | awk '{print $1}')" == "$expected_sha256" ]]; then
    chmod 644 "$model"
    echo "Verified cached ggml-small-q8_0.bin ($expected_sha256)."
    exit 0
fi

temporary="$asset_dir/ggml-small-q8_0.bin.download"
rm -f "$temporary"
curl --fail --location --retry 3 --output "$temporary" "$source_url"
actual_sha256=$(shasum -a 256 "$temporary" | awk '{print $1}')
if [[ "$actual_sha256" != "$expected_sha256" ]]; then
    rm -f "$temporary"
    echo "Whisper model checksum mismatch: expected $expected_sha256, received $actual_sha256" >&2
    exit 1
fi
mv "$temporary" "$model"
chmod 644 "$model"
echo "Downloaded and verified ggml-small-q8_0.bin ($expected_sha256)."
