#!/bin/bash
# Local Apple Core AI only. Reuse the Forge SentencePiece dependency.
# Python reads fixed test data via AST. All model execution is native Swift.
set -euo pipefail
cd "$(dirname "$0")/.."
forge="${ANEMLL_FORGE_ROOT:-../anemll-forge-gemma-e2b}"
gemma="$forge/research/qwen4/ios_qwen4_verify/GemmaE2B"
deps="${ANEMLL_SENTENCEPIECE_DEPS:-$gemma/build/deps}"
sp="$deps/sentencepiece-0.2.1/sentencepiece"
lib="$deps/sp-build/src/libsentencepiece.a"
work=build/native-index
mkdir -p "$work"
xcrun clang++ -arch arm64 -std=c++17 -O3 -I"$sp/src" -c "$gemma/tokenizer.cc" -o "$work/tokenizer.o"
xcrun swiftc -swift-version 5 -O -target arm64-apple-macos27.0 -module-cache-path build/cc-modules \
    -import-objc-header "$gemma/gemma4_native.h" Gemma/NativeTextIndex.swift Tests/NativeIndexChecks.swift \
    "$forge/coreai/swift_bridge/CoreAIBridge.swift" "$work/tokenizer.o" "$lib" -lc++ -o "$work/check"
python3 - <<'PY' > "$work/labels.json"
import ast,json,pathlib
tree = ast.parse(pathlib.Path("Tests/check-embedding-labels.py").read_text())
corpus = {n.targets[0].id: ast.literal_eval(n.value) for n in tree.body if isinstance(n, ast.Assign)
          and getattr(n.targets[0], "id", "") in ("LABELS","CASES")}
print(json.dumps(dict(labels=corpus["LABELS"], rows=[dict(query=q,expected=e) for q,e in corpus["CASES"]])))
PY
"$work/check" "$@" < "$work/labels.json"
