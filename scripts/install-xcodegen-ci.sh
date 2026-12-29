#!/usr/bin/env bash
set -euo pipefail

# Match the checked-in scheme and avoid compiling Homebrew's formula on Intel.
version=2.45.4
sha256=090ec29491aad50aec10631bf6e62253fed733c50f3aab0f5ffc86bc170bdbef
install_dir="$(mktemp -d "$RUNNER_TEMP/xcodegen.XXXXXX")"
cd "$install_dir"
gh release download "$version" --repo yonaskolb/XcodeGen --pattern xcodegen.zip
echo "$sha256  xcodegen.zip" | shasum -a 256 -c -
ditto -x -k xcodegen.zip .
./xcodegen/bin/xcodegen --version
echo "$install_dir/xcodegen/bin" >> "$GITHUB_PATH"
