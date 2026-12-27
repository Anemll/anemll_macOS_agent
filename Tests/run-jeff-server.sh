#!/bin/bash
# Start the local Jeff decision server for the experiment in docs/CC-jeff-experiment.md.
# Loopback only. Needs the System 1 checkout beside this repo and a Core AI Python.
set -euo pipefail
SYSTEM1="${SYSTEM1_ANE_DIR:-$(cd "$(dirname "$0")/../../system1-ane" && pwd)}"
export COREAI_PYTHON="${COREAI_PYTHON:-$SYSTEM1/../anemll-forge/coreai/.venv/bin/python}"
BASE="${JEFF_BASE:-$HOME/Models/jeff-ane/base}"
port="${JEFF_PORT:-8797}"
profile=macos-v2
if [[ "$port" == 8796 ]]; then profile=macos-seed; fi
ADAPTER="${JEFF_MACOS_ADAPTER:-$HOME/Models/jeff-coreai/adapters/$profile/coreai}"
[[ -d "$ADAPTER" ]] || { echo "Missing Jeff adapter at $ADAPTER" >&2; exit 1; }
args=(--model "$BASE/model" --build "$BASE/coreai" --host 127.0.0.1 --port "$port" --adapter "macos=$ADAPTER")
cd "$SYSTEM1"
exec .venv/bin/python forge.py system1-ane-serve "${args[@]}"
