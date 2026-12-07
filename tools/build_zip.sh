#!/bin/sh
# Build the mod zip for the Factorio mod portal / GitHub release: agent-bridge_<version>/ with the committed files.
set -e
cd "$(dirname "$0")/.."
V=$(python -c "import json;print(json.load(open('info.json'))['version'])")
OUT="agent-bridge_${V}.zip"
git -c core.autocrlf=false archive --format=zip --prefix="agent-bridge_${V}/" -o "$OUT" HEAD
echo "$OUT"
