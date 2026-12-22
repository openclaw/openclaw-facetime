#!/bin/sh
set -eu

. "$(dirname "$0")/cli-help.sh"
show_help "" "$@"

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
swift build --package-path "$repo_root/native" -c release
"$repo_root/scripts/native-version.sh" > "$repo_root/native/.build/release/VERSION"
codesign --force --sign - "$repo_root/native/.build/release/facetime-audio-capture"
codesign --verify --strict "$repo_root/native/.build/release/facetime-audio-capture"
