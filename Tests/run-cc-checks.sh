#!/bin/bash
# Offline checks. Opt-in hardware, temporary AppKit windows and Pi PTY checks
# are documented separately in docs/CC-build19.md.
set -euo pipefail
cd "$(dirname "$0")/.."

# Optional local regrade only. Keep its verdict even if a later build fails.
# Live browser trials run separately on the QC Mac. See docs/skybench-qc.md.
skybench_status=0
if [[ -n "${SKYBENCH_RESULTS:-}" ]]; then
    python3 Tests/check-skybench.py "${SKYBENCH_DIR:?Set SKYBENCH_DIR to the trusted SkyBench checkout}" \
        "$SKYBENCH_RESULTS" || skybench_status=$?
    echo "SkyBench regrade exit status $skybench_status"
fi

plutil -lint AnemllAgentHost.xcodeproj/project.pbxproj AnemllAgentHost/Info.plist
for check in action grant control window-binding observation-cache voice desktop-context gemma-cancellation capture; do
    echo "Running $check checks"
    "Tests/run-$check-checks.sh"
done
node --test Tests/pi-*.test.mjs
exit "$skybench_status"
