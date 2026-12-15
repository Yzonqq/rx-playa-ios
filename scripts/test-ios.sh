#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
if [[ ! -d RXPlaya.xcodeproj ]]; then xcodegen generate --spec project.yml; fi
mkdir -p build
result="$PWD/build/Tests.xcresult"
if [[ -e "$result" ]]; then
  result="$PWD/build/Tests-$(date +%Y%m%d-%H%M%S).xcresult"
fi
device=$(xcrun simctl list devices available --json | python3 scripts/simulator.py)
xcodebuild test -project RXPlaya.xcodeproj -scheme RXPlaya -configuration Debug \
  -destination "platform=iOS Simulator,id=$device" -derivedDataPath "$PWD/build/Simulator" \
  -parallel-testing-enabled NO -resultBundlePath "$result"
