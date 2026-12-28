#!/bin/bash
set -euo pipefail
repo_root=$(cd "$(dirname "$0")/.." && pwd)
destination="${TARGET_BUILD_DIR:?}/${UNLOCALIZED_RESOURCES_FOLDER_PATH:?}/MeetExtension"
mkdir -p "$destination"
/usr/bin/ditto "$repo_root/Integrations/GoogleMeet/extension" "$destination"

python3 - "$destination" <<'PYJSON'
import json,sys
from pathlib import Path
root=Path(sys.argv[1])
p=root/'manifest.json'
manifest=json.loads(p.read_text())
manifest['permissions']=[value for value in manifest['permissions'] if value!='nativeMessaging']
p.write_text(json.dumps(manifest,indent=2)+'\n')
(root/'transport.js').write_text('globalThis.brainMeetDirectoryOnly = true;\n')
PYJSON
