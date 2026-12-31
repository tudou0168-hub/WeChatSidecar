#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
export PATH="$HOME/.cargo/bin:$PATH" MACOSX_DEPLOYMENT_TARGET=14.0
if [[ -d "$PWD/.cache/cargo/registry" ]];then export CARGO_HOME="$PWD/.cache/cargo";fi
mkdir -p .cache
npm run build
node --test src/upstream/agent/test/*.mjs tests/*.mjs
(cd src-tauri && cargo test --locked --release)
swiftc -swift-version 5 -O src-tauri/mac/{Recognition,Sample}.swift tests/RecognitionTest.swift -o .cache/vision-test
.cache/vision-test
swiftc -swift-version 5 -O src-tauri/mac/*.swift tests/FillCheck.swift -o .cache/fill-check
.cache/fill-check
if [[ "${1:-}" == "--windows" ]]; then
  for suite in WindowCheck Transitions; do
    swiftc -swift-version 5 -O src-tauri/mac/*.swift "tests/$suite.swift" -o ".cache/$suite"
    ".cache/$suite"
  done
fi
