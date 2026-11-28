#!/bin/sh
set -eu
source_directory=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
generator="$source_directory/Plugins/AgentProductPlugin/stamp.sh"
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT HUP INT TERM
mkdir "$fixture/source"
git -C "$fixture/source" init -q -b main
git -C "$fixture/source" -c user.name=Fixture -c user.email=fixture@example.invalid commit --allow-empty -qm First
output="$fixture/generated/EmbeddedBuild.swift"
check_hash() {
    sh "$generator" "$1" "$fixture/generated"
    expected=$(git -C "$1" rev-parse --short=7 HEAD)
    grep -q "stamp = \"$expected\"" "$output"
}
check_hash "$fixture/source"
# An unchanged revision must not cause recompilation.
touch -t 200001010000 "$output"
touch "$fixture/newer"
check_hash "$fixture/source"
[ "$output" -ot "$fixture/newer" ]
# Recheck HEAD rather than caching the first build's value.
git -C "$fixture/source" -c user.name=Fixture -c user.email=fixture@example.invalid commit --allow-empty -qm Second
check_hash "$fixture/source"
git -C "$fixture/source" pack-refs --all
check_hash "$fixture/source"
git -C "$fixture/source" worktree add -q --detach "$fixture/linked" HEAD~1
check_hash "$fixture/linked"
# Archives nested in a repository must use a UTC timestamp, not its parent's hash.
mkdir "$fixture/source/archive"
before=$(date -u +%Y%m%d%H%M%S)
sh "$generator" "$fixture/source/archive" "$fixture/generated"
after=$(date -u +%Y%m%d%H%M%S)
stamp=$(sed -n 's/.*stamp = "\([0-9]*\)".*/\1/p' "$output")
[ "${#stamp}" -eq 14 ]
[ "$stamp" -ge "$before" ]
[ "$stamp" -le "$after" ]
printf 'Agent build stamp smoke test passed\n'
