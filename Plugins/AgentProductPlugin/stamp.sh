#!/bin/sh
set -eu
source_directory=${1:?source directory required}
output_directory=${2:?output directory required}
stamp=
# A .git file also supports linked worktrees. Do not use a parent repository
# when building an extracted archive inside another checkout.
if [ -e "$source_directory/.git" ]; then
    stamp=$(git -C "$source_directory" rev-parse --short=7 --verify HEAD 2>/dev/null) || stamp=
fi
case "$stamp" in
    ''|*[!0-9a-f]*) stamp=$(date -u +%Y%m%d%H%M%S) ;;
esac
mkdir -p "$output_directory"
output="$output_directory/EmbeddedBuild.swift"
staged="$output_directory/EmbeddedBuild.tmp"
printf '// Generated build identity. Do not edit.\nenum EmbeddedBuild { static let stamp = "%s" }\n' "$stamp" > "$staged"
# Preserve the output timestamp when HEAD is unchanged to avoid recompilation.
if [ -f "$output" ] && cmp -s "$staged" "$output"; then
    rm "$staged"
else
    mv "$staged" "$output"
fi
