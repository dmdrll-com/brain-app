#!/bin/zsh
set -euo pipefail

script_dir=${0:A:h}
repo_root=${script_dir:h}
model_source="$repo_root/.build/whisper-assets/ggml-small-q8_0.bin"
destination="${TARGET_BUILD_DIR:?}/${UNLOCALIZED_RESOURCES_FOLDER_PATH:?}/ggml-small-q8_0.bin"

"$repo_root/scripts/prepare-whisper-assets.sh"
mkdir -p "${destination:h}"
/usr/bin/ditto "$model_source" "$destination"

[[ -f "$destination" ]]
[[ "$(shasum -a 256 "$destination" | awk '{print $1}')" == "49c8fb02b65e6049d5fa6c04f81f53b867b5ec9540406812c643f177317f779f" ]]
