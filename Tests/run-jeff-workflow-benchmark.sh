#!/bin/bash
# Phase 2B Simulator & Multi-Step Workflow Benchmark launcher (test-only).
# Usage:
#   bash Tests/run-jeff-workflow-benchmark.sh                   # fast offline scripted suite (default)
#   bash Tests/run-jeff-workflow-benchmark.sh --live --config gemma_alone --workflow both
#   bash Tests/run-jeff-workflow-benchmark.sh --live --build-only
#
# Optional env vars for --live:
#   JEFF_MODEL, JEFF_BUILD         Pin specific Jeff v4 checkpoint/CoreAI build (no silent fallback)
#   ANEMLL_REMOTE_LAN_URL          Loopback or LAN Forge endpoint (e.g. http://127.0.0.1:8099)
#   ANEMLL_REMOTE_SSH_HOST         SSH Forge host for --qwen-server m6
#   SWIFTC_EXTRA_FLAGS             Optional extra swiftc flags (e.g. "-Xfrontend -disable-sandbox")
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build build/cc-modules

MODE="scripted"
NO_BUILD=0
BUILD_ONLY=0
PASS_ARGS=()

while [[ $# -gt 0 ]]; do
  case "$1" in
    --live)
      MODE="live"
      PASS_ARGS+=("--live")
      shift
      ;;
    --scripted)
      MODE="scripted"
      shift
      ;;
    --no-build)
      NO_BUILD=1
      shift
      ;;
    --build-only)
      BUILD_ONLY=1
      shift
      ;;
    *)
      PASS_ARGS+=("$1")
      shift
      ;;
  esac
done

EXTRA_FLAGS=()
if [[ -n "${SWIFTC_EXTRA_FLAGS:-}" ]]; then
  # shellcheck disable=SC2206
  EXTRA_FLAGS=(${SWIFTC_EXTRA_FLAGS})
fi

if [[ "$MODE" == "scripted" ]]; then
  BIN="build/jeff-workflow-scripted"
  if [[ "$NO_BUILD" -eq 0 ]]; then
    xcrun swiftc -j 4 -swift-version 5 -D COMMAND_PANEL_TESTS \
      -module-cache-path build/cc-modules \
      ${EXTRA_FLAGS[@]+"${EXTRA_FLAGS[@]}"} \
      AnemllAgentHost/Voice*.swift Tests/JeffWorkflowBenchmark.swift \
      -o "$BIN"
  fi
  if [[ "$BUILD_ONLY" -eq 1 ]]; then exit 0; fi
  exec "$BIN" ${PASS_ARGS[@]+"${PASS_ARGS[@]}"}
else
  BIN="build/jeff-workflow-benchmark"
  src="AnemllAgentHost/Gemma4Native"
  if [[ "$NO_BUILD" -eq 0 ]]; then
    xcrun clang -mmacosx-version-min=27.0 -O3 -std=c17 -c "$src/gemma4_native.c" -o build/wf-gemma.o
    xcrun clang -mmacosx-version-min=27.0 -O3 -std=c17 -fno-math-errno -c "$src/vision.c" -o build/wf-vision.o
    xcrun swiftc -j 4 -O -swift-version 5 -target arm64-apple-macos27.0 \
      -module-cache-path build/cc-modules \
      ${EXTRA_FLAGS[@]+"${EXTRA_FLAGS[@]}"} \
      -import-objc-header AnemllAgentHost/Gemma4Native-Bridging-Header.h \
      AnemllAgentHost/{Voice*,CoreAIRuntime,AppUpdater}.swift "$src/CoreAIBridge.swift" \
      build/wf-gemma.o build/wf-vision.o -framework Accelerate \
      Tests/JeffWorkflowBenchmark.swift \
      -o "$BIN"
  fi
  if [[ "$BUILD_ONLY" -eq 1 ]]; then exit 0; fi
  exec "$BIN" --jeff-v4 ${PASS_ARGS[@]+"${PASS_ARGS[@]}"}
fi
