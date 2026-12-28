#!/bin/zsh
set -euo pipefail
export BRAIN_MODEL_ROOT="${BRAIN_MODEL_ROOT:-${SRCROOT:-${0:A:h:h}}/.build/whisper-assets}"
export BRAIN_EPHEMERAL_ROOT="${BRAIN_EPHEMERAL_ROOT:-${TMPDIR:-/tmp}}"

repo_root=${0:A:h:h}
asset_dir="${BRAIN_MODEL_ROOT:?Explicit retained model store required}"
model="$asset_dir/ggml-large-v3-q5_0.bin"
expected_sha256="d75795ecff3f83b5faa89d1900604ad8c780abd5739fae406de19f23ecd98ad1"
source_url="https://huggingface.co/ggerganov/whisper.cpp/resolve/5359861c739e955e79d9a303bcbc70fb988958b1/ggml-large-v3-q5_0.bin"

mkdir -p "$asset_dir"
if [[ -f "$model" ]] && [[ "$(shasum -a 256 "$model" | awk '{print $1}')" == "$expected_sha256" ]]; then
    chmod 644 "$model"
    echo "Verified cached ggml-large-v3-q5_0.bin ($expected_sha256)."
    exit 0
fi
[[ ! -e "$model" ]] || { echo 'Existing model failed verification; preserve it for owner review' >&2; exit 1; }

mkdir -p "$BRAIN_EPHEMERAL_ROOT"
temporary=$(mktemp "$BRAIN_EPHEMERAL_ROOT/whisper-model.download.XXXXXX")
curl --fail --location --retry 3 --output "$temporary" "$source_url"
actual_sha256=$(shasum -a 256 "$temporary" | awk '{print $1}')
if [[ "$actual_sha256" != "$expected_sha256" ]]; then
    echo "Whisper model checksum mismatch: expected $expected_sha256, received $actual_sha256" >&2
    exit 1
fi
mv -n "$temporary" "$model"
[[ "$(shasum -a 256 "$model" | awk '{print $1}')" == "$expected_sha256" ]] || { echo 'Concurrent model output requires review; retained both inputs' >&2; exit 1; }
chmod 644 "$model"
echo "Downloaded and verified ggml-large-v3-q5_0.bin ($expected_sha256)."
