#!/bin/sh
# Regression harness for training load freshness (no iOS test target).
# Compiles the real manager, models and view model against stubs.swift.
set -e
cd "$(dirname "$0")"
SRC="$(cd ../.. && pwd)/RideWeather Pro/TrainingLoad"
OUT="$(mktemp -d)"
trap 'rm -rf "$OUT"' EXIT
# The view model is the last declaration in the SwiftUI view file.
{ printf 'import Foundation\nimport Combine\n@MainActor\n'
  sed -n '/^class TrainingLoadViewModel/,$p' "$SRC/TrainingLoadView.swift"; } > "$OUT/ViewModel.swift"
swiftc -default-isolation MainActor -o "$OUT/training-load-harness" main.swift stubs.swift "$OUT/ViewModel.swift" \
  "$SRC/TrainingLoadManager.swift" "$SRC/TrainingLoadModels.swift" "$SRC/PhysiologicalReadiness.swift" \
  "$SRC/FTPHistory.swift"
"$OUT/training-load-harness" >/dev/null
