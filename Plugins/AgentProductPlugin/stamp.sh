#!/bin/sh
set -eu
source_directory=${1:?source directory required}
output_directory=${2:?output directory required}

resolve_git_head() {
    gitdir="$1/.git"
    if [ -f "$gitdir" ]; then
        target=$(sed -n 's/^gitdir:[[:space:]]*//p' "$gitdir" | head -n 1)
        [ -n "$target" ] || return 1
        case "$target" in
            /*) gitdir="$target" ;;
            *) gitdir="$1/$target" ;;
        esac
    fi
    [ -f "$gitdir/HEAD" ] || return 1
    head=$(tr -d '\r\n' < "$gitdir/HEAD")
    case "$head" in
        "ref: "*)
            ref=${head#"ref: "}
            commondir="$gitdir"
            if [ -f "$gitdir/commondir" ]; then
                rel=$(tr -d '\r\n' < "$gitdir/commondir")
                case "$rel" in
                    /*) commondir="$rel" ;;
                    *) commondir="$gitdir/$rel" ;;
                esac
            fi
            if [ -f "$gitdir/$ref" ]; then
                sha=$(tr -d '\r\n' < "$gitdir/$ref")
            elif [ -f "$commondir/$ref" ]; then
                sha=$(tr -d '\r\n' < "$commondir/$ref")
            elif [ -f "$commondir/packed-refs" ]; then
                sha=$(awk -v r="$ref" '$2 == r && $1 ~ /^[0-9a-f]{40,}$/ { print $1; exit }' "$commondir/packed-refs")
            else
                return 1
            fi
            ;;
        *)
            sha="$head"
            ;;
    esac
    case "$sha" in
        ''|*[!0-9a-f]*) return 1 ;;
    esac
    [ "${#sha}" -ge 7 ] || return 1
    printf '%.7s\n' "$sha"
}

stamp=
# A .git file also supports linked worktrees. Do not use a parent repository
# when building an extracted archive inside another checkout.
if [ -e "$source_directory/.git" ]; then
    stamp=$(git -C "$source_directory" rev-parse --short=7 --verify HEAD 2>/dev/null) || stamp=
    case "$stamp" in
        ''|*[!0-9a-f]*) stamp=$(resolve_git_head "$source_directory" 2>/dev/null) || stamp= ;;
    esac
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
