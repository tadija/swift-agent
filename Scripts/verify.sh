#!/bin/sh
# Local verification entrypoint mirroring .github/workflows/test.yml.
set -eu

usage() {
  cat <<'EOF'
Usage: sh Scripts/verify.sh [OPTIONS]

Run local SwiftAgent verification checks mirroring .github/workflows/test.yml.

Modes (mutually exclusive):
  --quick                Format lint and unit test suite (fast inner loop)
  --ci                   Default. Format lint, DocC check, unit tests, debug CLI, and core smoke suites
  --full                 Release CI parity: adds integration tests, release CLI, and all smoke suites

Options:
  --workers N            Parallel worker count for swift test (default: 4)
  --xunit-output PATH    Write JUnit XML test timings to PATH
  --dry-run              Print planned steps and commands without executing them
  -h, --help             Show this help message
EOF
}

mode=""
workers=4
xunit_output=""
dry_run=0

set_mode() {
  if [ -n "$mode" ] && [ "$mode" != "$1" ]; then
    printf 'verify.sh: conflicting mode flags: --%s and --%s\n' "$mode" "$1" >&2
    exit 2
  fi
  mode=$1
}

while [ $# -gt 0 ]; do
  case "$1" in
    --quick)
      set_mode quick
      ;;
    --ci)
      set_mode ci
      ;;
    --full)
      set_mode full
      ;;
    --workers)
      if [ $# -lt 2 ]; then
        printf 'verify.sh: --workers requires a positive integer value\n' >&2
        exit 2
      fi
      shift
      workers=$1
      ;;
    --workers=*)
      workers=${1#--workers=}
      ;;
    --xunit-output)
      if [ $# -lt 2 ] || [ -z "$2" ]; then
        printf 'verify.sh: --xunit-output requires a file path\n' >&2
        exit 2
      fi
      shift
      xunit_output=$1
      ;;
    --xunit-output=*)
      xunit_output=${1#--xunit-output=}
      if [ -z "$xunit_output" ]; then
        printf 'verify.sh: --xunit-output requires a file path\n' >&2
        exit 2
      fi
      ;;
    --dry-run)
      dry_run=1
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      printf 'verify.sh: unknown argument: %s\n' "$1" >&2
      usage >&2
      exit 2
      ;;
  esac
  shift
done

if [ -z "$mode" ]; then
  mode=ci
fi

case "$workers" in
  ''|*[!0-9]*)
    printf 'verify.sh: --workers must be a positive integer, got: %s\n' "$workers" >&2
    exit 2
    ;;
esac
if [ "$workers" -lt 1 ]; then
  printf 'verify.sh: --workers must be at least 1, got: %s\n' "$workers" >&2
  exit 2
fi

if [ -n "$xunit_output" ]; then
  case "$xunit_output" in
    /*) ;;
    *) xunit_output="$(pwd)/$xunit_output" ;;
  esac
fi

repo_root=$(CDPATH= cd -- "$(dirname -- "$0")/.." && pwd)
cd "$repo_root"

find_docc() {
  if command -v docc >/dev/null 2>&1; then
    command -v docc
    return 0
  fi
  if command -v xcrun >/dev/null 2>&1; then
    xcrun --find docc 2>/dev/null && return 0
  fi
  return 1
}

step() {
  printf '==> %s\n' "$1"
}

run_cmd() {
  if [ "$dry_run" -eq 1 ]; then
    printf '  '
    first=1
    for arg in "$@"; do
      if [ "$first" -eq 1 ]; then
        printf '%s' "$arg"
        first=0
      else
        printf ' %s' "$arg"
      fi
    done
    printf '\n'
    return 0
  fi
  "$@"
}

stage=""
if [ "$dry_run" -eq 0 ]; then
  if ! command -v swift >/dev/null 2>&1; then
    printf 'verify.sh: swift not found on PATH\n' >&2
    exit 1
  fi
  if ! command -v git >/dev/null 2>&1; then
    printf 'verify.sh: git not found on PATH\n' >&2
    exit 1
  fi
  if [ "$mode" != "quick" ]; then
    docc_bin=$(find_docc || true)
    if [ -z "$docc_bin" ]; then
      printf 'verify.sh: docc not found on PATH or via xcrun\n' >&2
      exit 1
    fi
  fi
  stage=$(mktemp -d)
  trap 'rm -rf "$stage"' EXIT HUP INT TERM
  swift --version
else
  docc_bin="docc"
  stage="<tmp>"
fi

step "Format lint"
run_cmd swift format lint --strict --recursive Package.swift Sources Tests Plugins

if [ "$mode" != "quick" ]; then
  step "DocC catalog check"
  if [ "$dry_run" -eq 1 ]; then
    run_cmd swift package dump-symbol-graph
    run_cmd "$docc_bin" convert Sources/SwiftAgentKit/SwiftAgentKit.docc \
      --fallback-display-name SwiftAgentKit \
      --fallback-bundle-identifier SwiftAgentKit \
      --fallback-bundle-version 0.1.0 \
      --additional-symbol-graph-dir "$stage/docc-sg" \
      --output-dir "$stage/docc-out" \
      --warnings-as-errors
  else
    sg_output=$(swift package dump-symbol-graph)
    sg_dir=$(printf '%s\n' "$sg_output" | sed -n 's/^Files written to //p' | tail -n 1)
    if [ -z "$sg_dir" ]; then
      printf 'verify.sh: failed to locate symbol graph output directory\n' >&2
      exit 1
    fi
    mkdir -p "$stage/docc-sg" "$stage/docc-out"
    matched=0
    for symbol_file in "$sg_dir"/SwiftAgentKit*.symbols.json; do
      [ -f "$symbol_file" ] || continue
      cp "$symbol_file" "$stage/docc-sg/"
      matched=1
    done
    if [ "$matched" -eq 0 ]; then
      printf 'verify.sh: no SwiftAgentKit symbol graph files found in %s\n' "$sg_dir" >&2
      exit 1
    fi
    "$docc_bin" convert Sources/SwiftAgentKit/SwiftAgentKit.docc \
      --fallback-display-name SwiftAgentKit \
      --fallback-bundle-identifier SwiftAgentKit \
      --fallback-bundle-version 0.1.0 \
      --additional-symbol-graph-dir "$stage/docc-sg" \
      --output-dir "$stage/docc-out" \
      --warnings-as-errors
  fi
fi

integration_tests=0
if [ "$mode" = "full" ]; then
  integration_tests=1
fi

step "Test suite (SWIFT_AGENT_INTEGRATION_TESTS=$integration_tests)"
if [ -n "$xunit_output" ]; then
  run_cmd env SWIFT_AGENT_INTEGRATION_TESTS="$integration_tests" \
    swift test --parallel --num-workers "$workers" --xunit-output "$xunit_output"
else
  run_cmd env SWIFT_AGENT_INTEGRATION_TESTS="$integration_tests" \
    swift test --parallel --num-workers "$workers"
fi

if [ "$mode" = "quick" ]; then
  printf 'Verification passed (%s).\n' "$mode"
  exit 0
fi

swag_bin="$stage/bin/swag"
step "Build CLI for smoke tests"
if [ "$mode" = "full" ]; then
  run_cmd swift build -c release --product swag
  if [ "$dry_run" -eq 0 ]; then
    bin_dir=$(swift build -c release --show-bin-path)
    mkdir -p "$stage/bin"
    cp "$bin_dir/swag" "$swag_bin"
  fi
else
  run_cmd swift build --product swag
  if [ "$dry_run" -eq 0 ]; then
    bin_dir=$(swift build --show-bin-path)
    mkdir -p "$stage/bin"
    cp "$bin_dir/swag" "$swag_bin"
  fi
fi

step "Core integration smoke tests"
run_cmd sh Tests/Integration/generic-cli-smoke.sh "$swag_bin"
run_cmd sh Tests/Integration/cli-commands-smoke.sh "$swag_bin"
run_cmd sh Tests/Integration/workspace-smoke.sh "$swag_bin"
run_cmd sh Tests/Integration/missions-smoke.sh "$swag_bin"
run_cmd sh Tests/Integration/delivery-smoke.sh "$swag_bin"
run_cmd swift Tests/Integration/workflows-smoke.swift "$swag_bin"
run_cmd sh Tests/Integration/scaffolding-smoke.sh "$swag_bin"

if [ "$mode" = "full" ]; then
  step "Full release integration smoke tests"
  run_cmd sh Tests/Integration/build-tool-smoke.sh
  run_cmd sh Tests/Integration/build-stamp-smoke.sh
  run_cmd sh Tests/Integration/package-consumer-smoke.sh
  run_cmd sh Tests/Integration/source-update-smoke.sh
fi

printf 'Verification passed (%s).\n' "$mode"
