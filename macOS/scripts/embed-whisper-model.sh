#!/bin/zsh
set -euo pipefail
export BRAIN_MODEL_ROOT="${BRAIN_MODEL_ROOT:-${SRCROOT:-${0:A:h:h}}/.build/whisper-assets}"
export BRAIN_EPHEMERAL_ROOT="${BRAIN_EPHEMERAL_ROOT:-${TMPDIR:-/tmp}}"

script_dir=${0:A:h}
repo_root=${script_dir:h}
model_source="$BRAIN_MODEL_ROOT/ggml-large-v3-q5_0.bin"
destination="${TARGET_BUILD_DIR:?}/${UNLOCALIZED_RESOURCES_FOLDER_PATH:?}/ggml-large-v3-q5_0.bin"

"$repo_root/scripts/prepare-whisper-assets.sh"
mkdir -p "${destination:h}"
/usr/bin/ditto "$model_source" "$destination"

[[ -f "$destination" ]]
[[ "$(shasum -a 256 "$destination" | awk '{print $1}')" == "d75795ecff3f83b5faa89d1900604ad8c780abd5739fae406de19f23ecd98ad1" ]]
