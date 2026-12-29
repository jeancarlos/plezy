#!/usr/bin/env bash
set -euo pipefail

repo=jeancarlos/plezy
serial=${ADB_SERIAL:-192.168.1.163:5555}
sdk=${ANDROID_HOME:-${ANDROID_SDK_ROOT:-$HOME/Android/sdk}}
adb="$sdk/platform-tools/adb"
build_tools=$(find "$sdk/build-tools" -mindepth 1 -maxdepth 1 -type d -printf '%f\n' | sort -V | tail -1)
aapt="$sdk/build-tools/$build_tools/aapt"
command -v gh >/dev/null && test -x "$adb" && test -x "$aapt"
work=$(mktemp -d "${TMPDIR:-/tmp}/plezy-casa-tv.XXXXXXXX")
trap 'rm -rf "$work"' EXIT
run=$(gh run list -R "$repo" --workflow casa-tv.yml --branch main --status success --limit 1 --json databaseId,number --jq '.[0] | "\(.databaseId) \(.number)"')
read -r run_id run_number <<<"$run"
[[ "$run_id" =~ ^[0-9]+$ && "$run_number" =~ ^[0-9]+$ ]] || { echo 'No successful TV build found' >&2; exit 1; }
gh run download -R "$repo" "$run_id" --name "plezy-casa-tv-$run_number" --dir "$work"
(cd "$work" && sha256sum -c app-release.apk.sha256)
expected=$(gh api "repos/$repo/commits/main" --jq .sha)
actual=$(<"$work/build-commit.txt")
[[ "$actual" == "$expected" ]] || { echo 'The build is not from the current main commit' >&2; exit 1; }
badging=$($aapt dump badging "$work/app-release.apk")
[[ "$badging" == *"package: name='dev.jeansouza.plezy'"* && "$badging" == *"'armeabi-v7a'"* ]] || { echo 'Wrong app or architecture' >&2; exit 1; }
"$adb" -s "$serial" get-state >/dev/null
"$adb" -s "$serial" shell pm path dev.jeansouza.plezy >/dev/null
"$adb" -s "$serial" install -r "$work/app-release.apk"
printf 'Plezy Casa updated on %s from %s\n' "$serial" "$actual"
