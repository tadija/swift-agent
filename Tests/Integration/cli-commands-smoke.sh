#!/bin/sh
set -eu
# CLI commands; fake executables validate actual argv and working directories.
# No installed coding harness, model, credentials, or network is used.
agent=${1:?usage: cli-commands-smoke.sh /absolute/path/to/swag}
# The old flag must fail before invoking a harness.
if "$agent" run --action commit >/dev/null 2>&1; then
    echo 'Obsolete --action flag was accepted' >&2
    exit 1
fi
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT HUP INT TERM
mkdir -p "$fixture/bin" "$fixture/project"
cat > "$fixture/bin/codex" <<'CODEX'
#!/bin/sh
if [ "$1" = --ask-for-approval ]; then
  [ "$2" = never ] || exit 2
  shift 2
fi
if [ "$2" = --help ]; then
  echo '--sandbox --cd --output-last-message --dangerously-bypass-approvals-and-sandbox'
  exit 0
fi
[ "$1" = exec ] || exit 2
shift
if [ "${SWIFT_AGENT_TEST_YOLO:-0}" = 1 ]; then
  [ "$1" = --dangerously-bypass-approvals-and-sandbox ] || exit 2
  shift
else
  [ "$1 $2" = '--sandbox workspace-write' ] || exit 2
  shift 2
fi
[ "$1" = --cd ] && [ "$2" -ef . ] || exit 2
shift 2
[ "$#" = 3 ] && [ "$1" = --output-last-message ] || exit 2
if [ -n "${SWIFT_AGENT_TEST_PROMPT:-}" ]; then printf '%s\n' "$3" > "$SWIFT_AGENT_TEST_PROMPT"; fi
printf 'after\n' > value.txt
printf 'Correct the value fixture\n' > "$2"
CODEX
chmod +x "$fixture/bin/codex"
# Shadow any host-installed built-in CLIs so early auto-detect assertions stay hermetically isolated.
for other in claude pi opencode agy copilot; do
  printf '#!/bin/sh\nexit 1\n' > "$fixture/bin/$other"
  chmod +x "$fixture/bin/$other"
done
export PATH="$fixture/bin:$PATH"
export XDG_DATA_HOME="$fixture/data"
export XDG_CONFIG_HOME="$fixture/config-home"
cd "$fixture"
"$agent" --version > "$fixture/version"
grep -Eq '^Swift Agent [0-9]+\.[0-9]+\.[0-9]+[^ ]*( \([^()]+\))?$' "$fixture/version"
if "$agent" --version extra > "$fixture/invalid-version" 2>&1; then exit 1; fi
cd "$fixture/project"
"$agent" init > "$fixture/init"
cp swag.json "$fixture/defaults.json"
if "$agent" init > "$fixture/existing-init" 2>&1; then exit 1; fi
cmp swag.json "$fixture/defaults.json"
mkdir "$fixture/preset-node"
printf '{}\n' > "$fixture/preset-node/package.json"
(cd "$fixture/preset-node" && "$agent" init --preset auto) > "$fixture/preset-init"
grep -q '"npm test"' "$fixture/preset-node/swag.json"
grep -q '"node_modules"' "$fixture/preset-node/swag.json"
# Unknown flags on init route to initCommand validation instead of scaffolding.
if "$agent" init --unknown > "$fixture/init-unknown-out" 2> "$fixture/init-unknown-error"; then exit 1; fi
[ ! -s "$fixture/init-unknown-out" ]
grep -q 'Unknown init option: --unknown' "$fixture/init-unknown-error"
# -C / --workspace targets another directory without cd.
mkdir "$fixture/workspace-flag"
printf '{}\n' > "$fixture/workspace-flag/package.json"
"$agent" -C "$fixture/workspace-flag" init --preset auto > "$fixture/workspace-flag-init"
grep -q '"npm test"' "$fixture/workspace-flag/swag.json"
# Scaffold errors use stderr, including when the requested destination is invalid.
if "$agent" init ../bad > "$fixture/init-out" 2> "$fixture/init-error"; then exit 1; fi
[ ! -s "$fixture/init-out" ]
grep -q 'swag init:' "$fixture/init-error"
if "$agent" init ../invalid > "$fixture/invalid-init" 2>&1; then exit 1; fi
for command in init update run flow squash config status history logs stop doctor harness task schedule clean completion; do
  "$agent" "$command" --help > "$fixture/command-help"
  if [ "$command" = init ]; then
    grep -q 'init IDENTIFIER' "$fixture/command-help"
  else
    grep -q "Usage: swag $command" "$fixture/command-help"
  fi
done
if "$agent" update extra > "$fixture/invalid-update" 2>&1; then exit 1; fi
"$agent" schedule add --help > "$fixture/schedule-help"
"$agent" config --help > "$fixture/config-help"
grep -q 'Schedule subcommands:' "$fixture/schedule-help"
if "$agent" config show > "$fixture/obsolete-config" 2>&1; then exit 1; fi
git init -q -b main
git config user.name 'Fixture User'
git config user.email 'fixture@example.invalid'
printf 'before\n' > value.txt
printf '{"verification":["test -s value.txt"],"instructions":"CONFIG_INSTRUCTIONS_MUST_BE_OVERRIDDEN"}\n' > swag.json
git add .
git commit -qm Initial
# Doctor reports workspace, harness, and check readiness alongside a missing-mission warning when no mission is configured.
"$agent" doctor > "$fixture/doctor-out" 2> "$fixture/doctor-error"
grep -q 'Workspace (Git) OK (no mission configured)' "$fixture/doctor-out"
grep -q 'Harnesses: codex.' "$fixture/doctor-out"
grep -q 'Warning: No mission configured' "$fixture/doctor-error"
"$agent" doctor --check > "$fixture/doctor-nomission-check" 2> "$fixture/doctor-nomission-check-err"
grep -q '\[verification\] test -s value.txt: exit 0' "$fixture/doctor-nomission-check"
"$agent" doctor --format json > "$fixture/doctor-nomission-json"
grep -q '"missionConfigured" : false' "$fixture/doctor-nomission-json"
# Targeting the workspace from another directory works with both -C and --workspace.
(cd "$fixture" && "$agent" -C "$fixture/project" doctor --check) > "$fixture/doctor-flag-c" 2> "$fixture/doctor-flag-c-err"
grep -q '\[verification\] test -s value.txt: exit 0' "$fixture/doctor-flag-c"
(cd "$fixture" && "$agent" doctor --workspace "$fixture/project" --format json) > "$fixture/doctor-flag-ws"
grep -q '"missionConfigured" : false' "$fixture/doctor-flag-ws"
# Explicitly configured invalid missions still fail doctor.
cp swag.json "$fixture/valid-swag.json"
printf '{"mission":{"name":"missing-mission"},"verification":["test -s value.txt"]}\n' > swag.json
if "$agent" doctor > "$fixture/doctor-invalid-out" 2> "$fixture/doctor-invalid-err"; then exit 1; fi
[ ! -s "$fixture/doctor-invalid-out" ]
grep -q 'Unknown mission: missing-mission' "$fixture/doctor-invalid-err"
cp "$fixture/valid-swag.json" swag.json
# Relative and empty XDG bases both use the normal user configuration location.
XDG_CONFIG_HOME= "$agent" config > "$fixture/default-config"
mkdir -p relative-config/swag
printf '%s\n' '{"misspelledSetting":true}' > relative-config/swag/config.json
XDG_CONFIG_HOME=relative-config "$agent" config > "$fixture/relative-config"
cmp "$fixture/default-config" "$fixture/relative-config"
rm -rf relative-config
# The generic executable requires an explicit mission. Global paths still resolve at repo root.
printf 'FIXTURE_MISSION: improve one fixture.\n' > "$fixture/default-mission.md"
mkdir -p "$XDG_CONFIG_HOME/swag"
printf '%s\n' '{"mission":{"prompt":"../default-mission.md"},"workspace":{"delivery":"git"},"git":{"action":"commit","branch":"swag/project"}}' > "$XDG_CONFIG_HOME/swag/config.json"
"$agent" config > "$fixture/config-instructions"
grep -q 'CONFIG_INSTRUCTIONS_MUST_BE_OVERRIDDEN' "$fixture/config-instructions"
"$agent" config --prompt > "$fixture/prompt-preview"
grep -q FIXTURE_MISSION "$fixture/prompt-preview"
grep -q 'CONFIG_INSTRUCTIONS_MUST_BE_OVERRIDDEN' "$fixture/prompt-preview"
# Mission, execution contract, and runtime context each occur once.
[ "$(grep -c '^# Execution contract' "$fixture/prompt-preview")" = 1 ]
[ "$(grep -c FIXTURE_MISSION "$fixture/prompt-preview")" = 1 ]
[ "$(grep -c '^# Runtime context' "$fixture/prompt-preview")" = 1 ]
cp swag.json "$fixture/project-config.json"
cp "$fixture/defaults.json" swag.json
"$agent" config > "$fixture/initial-config"
cmp "$fixture/initial-config" "$fixture/defaults.json"
cp "$fixture/project-config.json" swag.json
printf 'uncommitted user work\n' > value.txt
"$agent" --help > "$fixture/help"
"$agent" status > "$fixture/before"
git branch swag/project
export SWIFT_AGENT_TEST_PROMPT="$fixture/prompt"
instructions='Focus on error handling; preserve "$HOME" and `literal` text.'
if "$agent" run --instructions > "$fixture/missing-instructions" 2>&1; then exit 1; fi
"$agent" run --force --identity "CLI Fixture <cli@example.invalid>" --instructions "$instructions" > "$fixture/run" 2> "$fixture/progress"
grep -Fq -- "$instructions" "$SWIFT_AGENT_TEST_PROMPT"
if grep -q 'CONFIG_INSTRUCTIONS_MUST_BE_OVERRIDDEN' "$SWIFT_AGENT_TEST_PROMPT"; then exit 1; fi
unset SWIFT_AGENT_TEST_PROMPT
"$agent" status > "$fixture/status"
grep -q 'Baseline' "$fixture/progress"
grep -q 'Harness' "$fixture/progress"
grep -q 'Verification' "$fixture/progress"
grep -q 'Time: .*Harness: .*Verification:' "$fixture/run"
grep -q 'Commit: swag/project (' "$fixture/run"
grep -q '^swag: ' "$fixture/run"
grep -q '^Started .*, finished .* (total .*)\.$' "$fixture/run"
grep -q 'Outcome: committed' "$fixture/status"
[ "$(git rev-list --all --count)" = 2 ]
[ "$(cat value.txt)" = 'uncommitted user work' ]
[ "$(git show swag/project:value.txt)" = after ]
[ "$(git show -s --format='%an <%ae>|%cn <%ce>' swag/project)" = 'CLI Fixture <cli@example.invalid>|CLI Fixture <cli@example.invalid>' ]
[ "$(git config user.name)" = 'Fixture User' ]
[ "$(git config user.email)" = 'fixture@example.invalid' ]
[ "$(git symbolic-ref --short HEAD)" = main ]
"$agent" run --count 100 > "$fixture/empty"
grep -q 'Stopped after 2 consecutive attempts without a candidate' "$fixture/empty"
[ "$(grep -c 'no_candidate on' "$fixture/empty")" = 2 ]
[ "$(git rev-list --all --count)" = 2 ]
# CLI paths resolve from the invocation directory and override repository missions.
cp swag.json "$fixture/prompt-config-backup"
printf '%s\n' '{"mission":{"prompt":"missing-config-mission.md"},"verification":["test -s value.txt"]}' > swag.json
printf 'CLI_MISSION_MARKER\n' > "$fixture/mission.md"
mkdir "$fixture/project/nested"
export SWIFT_AGENT_TEST_PROMPT="$fixture/override-prompt"
(cd nested && "$agent" run --mission ../../mission.md) > "$fixture/override-run"
grep -q CLI_MISSION_MARKER "$SWIFT_AGENT_TEST_PROMPT"
grep -q 'Do not commit, push' "$SWIFT_AGENT_TEST_PROMPT"
if grep -q FIXTURE_MISSION "$SWIFT_AGENT_TEST_PROMPT"; then exit 1; fi
# Option-looking values remain guidance, not mutually exclusive option names.
"$agent" run --mission "$fixture/mission.md" --instructions --flow > "$fixture/option-value-run"
grep -Fxq -- '--flow' "$SWIFT_AGENT_TEST_PROMPT"
"$agent" run --mission "$fixture/mission.md" --harness codex --instructions --harness > "$fixture/harness-value-run"
grep -Fxq -- '--harness' "$SWIFT_AGENT_TEST_PROMPT"
for path in "$fixture/missing.md" "$fixture/empty.md"; do
  : > "$fixture/empty.md"
  if "$agent" run --mission "$path" > "$fixture/bad-prompt" 2>&1; then exit 1; fi
  grep -q 'Cannot load mission' "$fixture/bad-prompt"
done
if "$agent" run --mission > "$fixture/missing-prompt-option" 2>&1; then exit 1; fi
unset SWIFT_AGENT_TEST_PROMPT
# Configuration precedence and repository-relative resolution, including global paths.
mkdir -p "$XDG_CONFIG_HOME/swag"
printf '%s\n' '{"mission":{"prompt":"../mission.md"}}' > "$XDG_CONFIG_HOME/swag/config.json"
printf '%s\n' '{}' > swag.json
"$agent" config --prompt > "$fixture/global-prompt"
grep -q CLI_MISSION_MARKER "$fixture/global-prompt"
printf 'REPO_MISSION_MARKER\n' > repo-mission.md
printf '%s\n' '{"mission":{"prompt":"repo-mission.md"}}' > swag.json
"$agent" config --prompt > "$fixture/repo-prompt"
grep -q REPO_MISSION_MARKER "$fixture/repo-prompt"
if grep -q CLI_MISSION_MARKER "$fixture/repo-prompt"; then exit 1; fi
printf '%s\n' '{"mission":{"prompt":null}}' > swag.json
if "$agent" config --prompt > "$fixture/default-prompt" 2>&1; then exit 1; fi
grep -q 'A mission is required' "$fixture/default-prompt"
rm repo-mission.md
printf '%s\n' '{"mission":{"prompt":"../default-mission.md"},"workspace":{"delivery":"git"},"git":{"action":"commit","branch":"swag/project"}}' > "$XDG_CONFIG_HOME/swag/config.json"
cp "$fixture/prompt-config-backup" swag.json
for harness in claude pi opencode agy copilot custom; do
  cat > "$fixture/bin/$harness" <<'HARNESS'
#!/bin/sh
if [ "${0##*/}" = agy ]; then
  case "$*" in *--help*)
    if [ "${SWIFT_AGENT_TEST_AGY_OLD:-0}" = 1 ]; then echo '--print'; else echo '--mode accept-edits --dangerously-skip-permissions --output-format --print'; fi
    exit 0;;
  esac
fi
case "$*" in *--help*) echo '--print --permission-mode --mode accept-edits --no-session --dangerously-skip-permissions --approve --auto --silent --allow-tool --yolo --prompt --output-format'; exit 0;; esac
case "${0##*/}" in
  claude)
    if [ "${SWIFT_AGENT_TEST_YOLO:-0}" = 1 ]; then
      [ "$1 $2" = '--print --dangerously-skip-permissions' ] && shift 2 || exit 2
    else
      [ "$1 $2 $3" = '--print --permission-mode acceptEdits' ] && shift 3 || exit 2
    fi;;
  pi)
    [ "$1 $2" = '--print --no-session' ] && shift 2 || exit 2
    if [ "${SWIFT_AGENT_TEST_YOLO:-0}" = 1 ]; then [ "$1" = --approve ] && shift || exit 2; fi;;
  opencode)
    [ "$1" = run ] && shift || exit 2
    if [ "${SWIFT_AGENT_TEST_YOLO:-0}" = 1 ]; then [ "$1" = --auto ] && shift || exit 2; fi;;
  agy)
    if [ "${SWIFT_AGENT_TEST_YOLO:-0}" = 1 ]; then
      [ "$1 $2 $3 $4" = '--dangerously-skip-permissions --output-format stream-json --print' ] && shift 4 || exit 2
    else
      [ "$1 $2 $3 $4 $5" = '--mode accept-edits --output-format stream-json --print' ] && shift 5 || exit 2
    fi;;
  copilot)
    [ "$1" = --silent ] || exit 2
    if [ "${SWIFT_AGENT_TEST_YOLO:-0}" = 1 ]; then
      [ "$2 $3" = '--yolo --prompt' ] && shift 3 || exit 2
    else
      [ "$2 $3 $4" = '--allow-tool write --prompt' ] && shift 4 || exit 2
    fi;;
  custom) [ "$(cd "$1" && pwd -P)" = "$(pwd -P)" ] && shift || exit 2;;
esac
[ "$#" = 1 ] || exit 2
case "$1" in *FIXTURE_MISSION*) exit 0;; *) exit 2;; esac
HARNESS
  chmod +x "$fixture/bin/$harness"
  printf '%s\n' '{"executor":"codex","tools":{"custom":["custom","{cwd}","{prompt}"]},"verification":["test -s value.txt"]}' > swag.json
  "$agent" run --harness "$harness" > "$fixture/$harness.out"
  grep -q 'no_candidate on' "$fixture/$harness.out"
  if [ "$harness" != custom ]; then
    SWIFT_AGENT_TEST_YOLO=1 "$agent" run --harness "$harness" --yolo > "$fixture/$harness-yolo.out"
    grep -q 'YOLO mode enabled' "$fixture/$harness-yolo.out"
    grep -q 'no_candidate on' "$fixture/$harness-yolo.out"
  else
    if "$agent" run --harness custom --yolo > "$fixture/custom-yolo" 2>&1; then exit 1; fi
    grep -q 'only supports built-in harnesses' "$fixture/custom-yolo"
  fi
done
if SWIFT_AGENT_TEST_AGY_OLD=1 "$agent" run --harness agy --yolo > "$fixture/old-agy" 2>&1; then exit 1; fi
grep -q 'Install a compatible agy CLI' "$fixture/old-agy"
"$agent" harness > "$fixture/harnesses"
if "$agent" harnesses > "$fixture/removed-harnesses" 2>&1; then exit 1; fi
grep -q 'Unknown command: harnesses' "$fixture/removed-harnesses"
grep -q 'agy: available' "$fixture/harnesses"
grep -q 'copilot: available' "$fixture/harnesses"
SWIFT_AGENT_TEST_YOLO=1 "$agent" run --harness codex --yolo > "$fixture/codex-yolo"
grep -q 'no_candidate on' "$fixture/codex-yolo"
"$agent" history > "$fixture/history"
grep -q committed "$fixture/history"
[ "$("$agent" history --limit 1 | wc -l | tr -d ' ')" = 1 ]
"$agent" config > "$fixture/config"
"$agent" schedule add --at 00:00 --duration 4h --mission documentation --count 3 > "$fixture/schedule"
"$agent" schedule list > "$fixture/schedules"
grep -q 'daily 00:00 for 4h' "$fixture/schedules"
schedule_id=$(awk '{print $1}' "$fixture/schedules")
grep -q -- "--mission 'documentation'" "$XDG_DATA_HOME/swag/schedules/$schedule_id.sh"
grep -q -- "--count '3'" "$XDG_DATA_HOME/swag/schedules/$schedule_id.sh"
"$agent" schedule remove "$schedule_id" > "$fixture/removed"
"$agent" schedule add --at 01:00 --duration 2h --flow audit > "$fixture/schedule-flow"
"$agent" schedule list > "$fixture/schedules-flow"
flow_schedule_id=$(awk '{print $1}' "$fixture/schedules-flow")
grep -q -- "--flow 'audit'" "$XDG_DATA_HOME/swag/schedules/$flow_schedule_id.sh"
if "$agent" schedule add --at 01:00 --duration 2h --mission documentation --flow audit > "$fixture/schedule-conflict" 2>&1; then exit 1; fi
grep -q 'Choose only one of --mission or --flow' "$fixture/schedule-conflict"
"$agent" schedule remove "$flow_schedule_id" > "$fixture/removed-flow"
"$agent" schedule list > "$fixture/schedules"
[ ! -s "$fixture/schedules" ]
"$agent" doctor --check > "$fixture/doctor-check"
grep -q '\[verification\] test -s value.txt: exit 0' "$fixture/doctor-check"
(cd nested && "$agent" doctor --check) > "$fixture/doctor-check-nested"
grep -q '\[verification\] test -s value.txt: exit 0' "$fixture/doctor-check-nested"
if "$agent" run --until 25:00 > "$fixture/invalid" 2>&1; then exit 1; fi
if "$agent" stop > "$fixture/stop" 2>&1; then exit 1; fi
printf '%s\n' '{"baseline":[],"verification":[]}' > swag.json
"$agent" run --branch swag/skipped > "$fixture/skipped" 2> "$fixture/skipped-progress"
grep -q 'Baseline skipped' "$fixture/skipped-progress"
grep -q 'Verification skipped' "$fixture/skipped-progress"
grep -q 'Commit: swag/skipped (' "$fixture/skipped"
"$agent" doctor > "$fixture/skipped-doctor" 2> "$fixture/skipped-doctor-stderr"
if grep -q 'No verification configured' "$fixture/skipped-progress" "$fixture/skipped-doctor-stderr"; then exit 1; fi
grep -q 'Baseline: skipped. Verification: skipped' "$fixture/skipped-doctor"
grep -q 'Harnesses: codex, claude, agy.' "$fixture/skipped-doctor"
grep -q 'Workspace (Git) and mission OK' "$fixture/skipped-doctor"
grep -q 'Completed 1 iteration(s): 1 change(s), 0 failure(s).' "$fixture/skipped"
# The CLI flag overrides both phases without changing configuration.
printf '%s\n' '{"baseline":["false"],"verification":["false"]}' > swag.json
cp swag.json "$fixture/skip-config"
"$agent" run --skip-checks --branch swag/skip-both > "$fixture/skip-both" 2> "$fixture/skip-both-progress"
grep -q 'Commit: swag/skip-both (' "$fixture/skip-both"
grep -q 'Baseline skipped' "$fixture/skip-both-progress"
grep -q 'Verification skipped' "$fixture/skip-both-progress"
cmp swag.json "$fixture/skip-config"
printf '%s\n' '{}' > swag.json
"$agent" run --skip-checks --branch swag/no-verification > "$fixture/no-verification" 2> "$fixture/no-verification-progress"
grep -q 'Commit: swag/no-verification (' "$fixture/no-verification"
if grep -q 'No verification configured' "$fixture/no-verification-progress"; then exit 1; fi
"$agent" run --branch swag/default-checks > "$fixture/default-checks" 2> "$fixture/default-checks-progress"
grep -q 'Commit: swag/default-checks (' "$fixture/default-checks"
grep -q 'Baseline skipped' "$fixture/default-checks-progress"
grep -q 'Verification skipped' "$fixture/default-checks-progress"
[ "$(grep -c 'Warning: No verification configured' "$fixture/default-checks-progress")" = 1 ]
"$agent" doctor > "$fixture/doctor-no-checks" 2> "$fixture/doctor-no-checks-stderr"
grep -q 'Verification: skipped' "$fixture/doctor-no-checks"
grep -q 'Warning: No verification configured' "$fixture/doctor-no-checks-stderr"
# Null also means unset, whereas an explicit empty array suppresses the warning.
printf '%s\n' '{"verification":null}' > swag.json
"$agent" doctor > "$fixture/doctor-null" 2> "$fixture/doctor-null-stderr"
grep -q 'Warning: No verification configured' "$fixture/doctor-null-stderr"
# Swift packages resolve automatic verification without an unset-checks warning.
printf '%s\n' 'Fixture manifest for detection only' > Package.swift
"$agent" doctor > "$fixture/doctor-swift" 2> "$fixture/doctor-swift-stderr"
grep -q 'Verification: swift test (automatic)' "$fixture/doctor-swift"
if grep -q 'No verification configured' "$fixture/doctor-swift-stderr"; then exit 1; fi
(cd nested && "$agent" doctor) > "$fixture/doctor-swift-nested" 2> "$fixture/doctor-swift-nested-stderr"
grep -q 'Verification: swift test (automatic)' "$fixture/doctor-swift-nested"
if grep -q 'No verification configured' "$fixture/doctor-swift-nested-stderr"; then exit 1; fi
(cd nested && "$agent" doctor --format json) > "$fixture/doctor-swift-nested-json"
grep -q '"swift test"' "$fixture/doctor-swift-nested-json"
printf '%s\n' '{"verification":[]}' > swag.json
"$agent" doctor > "$fixture/doctor-swift-skipped" 2> "$fixture/doctor-swift-skipped-stderr"
grep -q 'Verification: skipped' "$fixture/doctor-swift-skipped"
if grep -q 'No verification configured' "$fixture/doctor-swift-skipped-stderr"; then exit 1; fi
unlink Package.swift
printf '%s\n' '{}' > swag.json
# A window expiring during setup is a normal stop, not a cancellation (exit 130).
"$agent" run --duration 0.000000001s > "$fixture/expired-window"
grep -q 'Execution window ended before an iteration started.' "$fixture/expired-window"

# Every value option rejects a missing value, and boolean switches take no value.
for option in --mode --action --delivery --mission --completion --stage --ollama-model --ollama-host --instructions --identity --branch --base --count --harness --duration --until --unknown; do
  if "$agent" run "$option" > "$fixture/incomplete" 2>&1; then exit 1; fi
  grep -q 'Unknown or incomplete option' "$fixture/incomplete"
done
for count in 0 -1 nope 1.5; do
  if "$agent" run --count "$count" > "$fixture/bad-count" 2>&1; then exit 1; fi
  grep -q 'positive integer' "$fixture/bad-count"
done
if "$agent" run --mission ' ' > "$fixture/blank-prompt" 2>&1; then exit 1; fi
grep -q 'nonempty name or path' "$fixture/blank-prompt"
if "$agent" run --duration 1m --until 23:59 > "$fixture/two-windows" 2>&1; then exit 1; fi
grep -q 'only one execution window' "$fixture/two-windows"
if "$agent" run --until 23:59 --duration 1m > "$fixture/two-windows" 2>&1; then exit 1; fi
grep -q 'only one execution window' "$fixture/two-windows"
# CLI count, branch, base, identity, and harness override configured values without persisting.
printf '%s\n' '{"workspace":{"delivery":"git"},"git":{"action":"push","branch":"swag/global","base":"missing-global-ref","identity":"Global Fixture <global@example.invalid>"},"mission":{"prompt":"../default-mission.md"},"limits":{"maxIterations":5},"executor":"pi","instructions":"GLOBAL_GUIDANCE","baseline":["false"],"verification":["false"]}' > "$XDG_CONFIG_HOME/swag/config.json"
printf '%s\n' '{"workspace":{"delivery":"local"},"git":{"branch":"swag/configured","base":"missing-configured-ref","identity":"Config Fixture <config@example.invalid>"},"limits":{"maxIterations":3},"executor":"claude","instructions":"REPO_GUIDANCE","baseline":[],"verification":[]}' > swag.json
"$agent" config > "$fixture/layered-config"
grep -q '"maxIterations" : 3' "$fixture/layered-config"
grep -q '"executor" : "claude"' "$fixture/layered-config"
grep -q 'Config Fixture' "$fixture/layered-config"
if grep -Eq 'GLOBAL_GUIDANCE|missing-global-ref|Global Fixture|swag/global|"false"' "$fixture/layered-config"; then exit 1; fi
export SWIFT_AGENT_TEST_PROMPT="$fixture/layered-prompt"
cp swag.json "$fixture/precedence-config"
"$agent" run --delivery git --action commit --count 1 --branch swag/cli --base main --identity git --harness codex > "$fixture/precedence-run"
grep -q 'Commit: swag/cli (' "$fixture/precedence-run"
[ "$(grep -c 'Commit: swag/cli (' "$fixture/precedence-run")" = 1 ]
[ "$(git show -s --format='%an <%ae>|%cn <%ce>' swag/cli)" = 'Fixture User <fixture@example.invalid>|Fixture User <fixture@example.invalid>' ]
[ -z "$(git branch --list swag/configured)" ]
grep -q REPO_GUIDANCE "$SWIFT_AGENT_TEST_PROMPT"
if grep -q GLOBAL_GUIDANCE "$SWIFT_AGENT_TEST_PROMPT"; then exit 1; fi
unset SWIFT_AGENT_TEST_PROMPT
cmp swag.json "$fixture/precedence-config"
# Ollama CLI options are validated even with a command harness; never contact a server.
if "$agent" run --ollama-model ' ' > "$fixture/model" 2>&1; then exit 1; fi
grep -q 'Invalid Ollama settings' "$fixture/model"
if "$agent" run --ollama-host file:///tmp/model > "$fixture/host" 2>&1; then exit 1; fi
grep -q 'Invalid Ollama settings' "$fixture/host"
# `--` stops option parsing and rejects trailing positional arguments cleanly.
if "$agent" run -- --stray > "$fixture/double-dash" 2>&1; then exit 1; fi
grep -q "Unexpected positional argument after '--': --stray" "$fixture/double-dash"
# `swag logs` prints the latest transcript, supports unique ID prefixes, --tail, and --checks.
"$agent" logs > "$fixture/logs-latest"
grep -q 'Correct the value fixture' "$fixture/logs-latest"
latest_id=$("$agent" status --format json | sed -n 's/.*"id" : "\([^"]*\)".*/\1/p' | head -n 1)
[ -n "$latest_id" ]
prefix_id=$(printf '%s' "$latest_id" | cut -c1-8)
"$agent" logs "$prefix_id" --tail 1 > "$fixture/logs-tail"
[ "$(wc -l < "$fixture/logs-tail" | tr -d ' ')" = 1 ]
"$agent" logs "$prefix_id" --checks > "$fixture/logs-checks"
grep -q 'No checks recorded for iteration' "$fixture/logs-checks"
# `swag squash` atomically squashes a topic branch onto main (deterministic by default) with --identity and --format json.
git checkout -- value.txt
"$agent" squash --branch swag/cli --into main --identity "Squash CLI <squash-cli@example.invalid>" --format json > "$fixture/squash-json"
grep -q '"sourceBranch" : "swag/cli"' "$fixture/squash-json"
grep -q '"targetBranch" : "main"' "$fixture/squash-json"
[ "$(git show -s --format='%an <%ae>|%cn <%ce>' main)" = 'Squash CLI <squash-cli@example.invalid>|Squash CLI <squash-cli@example.invalid>' ]
# `swag squash --identity git` overrides configured `git.identity` in swag.json, and invalid values fail cleanly.
git checkout -q -b swag/cli-id-git main
printf 'squash-git-id\n' > squash-git-id.txt
git add squash-git-id.txt
git commit -qm 'Add squash-git-id'
git checkout -q main
if "$agent" squash --branch swag/cli-id-git --into main --identity "Invalid Identity" > "$fixture/squash-bad-id" 2>&1; then exit 1; fi
grep -q "Commit identity must be 'git' or 'Name <email>'" "$fixture/squash-bad-id"
"$agent" squash --branch swag/cli-id-git --into main --identity git > "$fixture/squash-git-id-out"
[ "$(git show -s --format='%an <%ae>|%cn <%ce>' main)" = 'Fixture User <fixture@example.invalid>|Fixture User <fixture@example.invalid>' ]
# `swag flow` lists bundled flows, exports JSON definitions, and `swag run --flow` executes them.
"$agent" flow list --format json > "$fixture/flow-list"
grep -q '"name" : "audit"' "$fixture/flow-list"
grep -q '"name" : "plan-and-build"' "$fixture/flow-list"
"$agent" flow audit > "$fixture/flow-audit.json" 2> "$fixture/flow-audit-meta"
grep -q '"onComplete" : "squash"' "$fixture/flow-audit.json"
grep -q 'Flow: audit \[bundled\]' "$fixture/flow-audit-meta"
if "$agent" run --mission audit --flow audit > "$fixture/conflict" 2>&1; then exit 1; fi
grep -q 'Choose either --mission or --flow, not both' "$fixture/conflict"
# `swag run --flow` executes multi-stage flows end to end, squashes onto base, and updates `flow status`.
cat > "$fixture/bin/flow-harness" <<'FLOWHARNESS'
#!/bin/sh
case "$1" in
  *FLOW_STAGE_ONE*)
    printf 'stage1\n' > stage1.txt
    printf 'Add stage1 output\n\nSWIFT_AGENT_MISSION_COMPLETE\n'
    ;;
  *FLOW_STAGE_TWO*)
    [ -f stage1.txt ] || { echo 'Missing stage1.txt in stage 2' >&2; exit 2; }
    printf 'stage2\n' > stage2.txt
    printf 'Add stage2 output\n\nSWIFT_AGENT_MISSION_COMPLETE\n'
    ;;
  *)
    printf 'Squash smoke flow changes\n\n- Combined stage1 and stage2 outputs\n'
    ;;
esac
FLOWHARNESS
chmod +x "$fixture/bin/flow-harness"
mkdir -p flows
cat > flows/smoke-flow.json <<'FLOWJSON'
{
  "name": "smoke-flow",
  "summary": "Two-stage smoke flow with squash delivery",
  "delivery": "git",
  "onComplete": "squash",
  "deleteBranchOnSquash": true,
  "stages": [
    {
      "name": "stage-one",
      "prompt": "FLOW_STAGE_ONE: write stage1.txt and finish.",
      "completion": "stage1.txt exists",
      "maxIterations": 1
    },
    {
      "name": "stage-two",
      "prompt": "FLOW_STAGE_TWO: verify stage1.txt, write stage2.txt, and finish.",
      "completion": "stage2.txt exists",
      "maxIterations": 1
    }
  ]
}
FLOWJSON
printf '%s\n' '{"executor":"flow-harness","tools":{"flow-harness":["flow-harness","{prompt}"]},"baseline":[],"verification":["test -s value.txt"]}' > swag.json
"$agent" flow list --format json > "$fixture/flow-list-custom"
grep -q '"name" : "smoke-flow"' "$fixture/flow-list-custom"
"$agent" run --flow smoke-flow --branch swag/flow-smoke --base main --harness flow-harness > "$fixture/flow-run" 2> "$fixture/flow-progress"
grep -q 'Flow smoke-flow completed: 2/2 stage(s) completed, 2 iteration(s).' "$fixture/flow-run"
grep -q 'Squashed swag/flow-smoke into main' "$fixture/flow-run"
[ "$(git show main:stage1.txt)" = stage1 ]
[ "$(git show main:stage2.txt)" = stage2 ]
[ -z "$(git branch --list swag/flow-smoke)" ]
"$agent" flow status > "$fixture/flow-status-text"
grep -q 'Flow: smoke-flow (completed)' "$fixture/flow-status-text"
grep -q '\[completed\] stage-one' "$fixture/flow-status-text"
grep -q '\[completed\] stage-two' "$fixture/flow-status-text"
"$agent" flow status --format json > "$fixture/flow-status-json"
grep -q '"flowName" : "smoke-flow"' "$fixture/flow-status-json"
grep -q '"status" : "completed"' "$fixture/flow-status-json"
# `swag completion` generates zsh, bash, and fish scripts (including dynamic mission/flow helpers) and rejects unknown shells.
"$agent" completion zsh > "$fixture/completion-zsh"
grep -q '^#compdef swag$' "$fixture/completion-zsh"
grep -q "'clean:" "$fixture/completion-zsh"
grep -q -- '--sandbox' "$fixture/completion-zsh"
grep -q -- "'-C'" "$fixture/completion-zsh"
grep -q -- "'-m'" "$fixture/completion-zsh"
grep -q '_swag_missions' "$fixture/completion-zsh"
grep -q '_swag_flows' "$fixture/completion-zsh"
if command -v zsh >/dev/null 2>&1; then
  zsh -n "$fixture/completion-zsh"
fi
"$agent" completion bash > "$fixture/completion-bash"
grep -q 'complete -F _swag_completions swag' "$fixture/completion-bash"
grep -q 'completion' "$fixture/completion-bash"
grep -q -- '-m' "$fixture/completion-bash"
grep -q '_swag_missions' "$fixture/completion-bash"
grep -q '_swag_flows' "$fixture/completion-bash"
bash -n "$fixture/completion-bash"
PATH="$(dirname "$agent"):$PATH" bash -ec '
  . "'"$fixture/completion-bash"'"
  COMP_WORDS=(swag run --flow "")
  COMP_CWORD=3
  _swag_completions
  printf "%s\n" "${COMPREPLY[*]}"
' > "$fixture/completion-dynamic-flow"
grep -q 'smoke-flow' "$fixture/completion-dynamic-flow"
"$agent" completion fish > "$fixture/completion-fish"
grep -q "complete -c swag -n '__fish_use_subcommand' -a 'clean'" "$fixture/completion-fish"
grep -q -- "-s m -l 'message'" "$fixture/completion-fish"
grep -q '__swag_missions' "$fixture/completion-fish"
grep -q '__swag_flows' "$fixture/completion-fish"
if "$agent" completion tcsh > "$fixture/completion-invalid" 2>&1; then exit 1; fi
grep -q 'Use completion <zsh|bash|fish>' "$fixture/completion-invalid"
# `swag clean` previews (--dry-run) and removes abandoned worktrees and staging artifacts.
repo_state=$(find "$XDG_DATA_HOME/swag/repositories" -name flow.json -exec dirname {} \; | head -n 1)
[ -n "$repo_state" ]
git worktree add -q --detach "$repo_state/worktree-abandoned" HEAD
mkdir -p "$repo_state/review-abandoned"
printf 'stale\n' > "$repo_state/review-abandoned/note.txt"
printf 'stale\n' > "$repo_state/patch-abandoned.diff"
"$agent" clean --dry-run > "$fixture/clean-dry"
grep -q 'Would remove worktree: .*worktree-abandoned' "$fixture/clean-dry"
grep -q 'Would remove artifact: .*review-abandoned' "$fixture/clean-dry"
grep -q 'Would remove artifact: .*patch-abandoned.diff' "$fixture/clean-dry"
grep -q 'Would remove 1 worktree(s) and 2 staging artifact(s).' "$fixture/clean-dry"
[ -d "$repo_state/worktree-abandoned" ]
[ -d "$repo_state/review-abandoned" ]
[ -f "$repo_state/patch-abandoned.diff" ]
"$agent" clean --dry-run --format json > "$fixture/clean-dry-json"
grep -q '"dryRun" : true' "$fixture/clean-dry-json"
grep -q 'worktree-abandoned' "$fixture/clean-dry-json"
"$agent" clean --format json > "$fixture/clean-run-json"
grep -q '"dryRun" : false' "$fixture/clean-run-json"
grep -q 'worktree-abandoned' "$fixture/clean-run-json"
grep -q 'review-abandoned' "$fixture/clean-run-json"
[ ! -e "$repo_state/worktree-abandoned" ]
[ ! -e "$repo_state/review-abandoned" ]
[ ! -e "$repo_state/patch-abandoned.diff" ]
if git worktree list | grep -q 'worktree-abandoned'; then exit 1; fi
"$agent" clean > "$fixture/clean-empty"
grep -q 'Workspace state is clean; no abandoned worktrees or artifacts found.' "$fixture/clean-empty"
if "$agent" clean --unknown > "$fixture/clean-invalid" 2>&1; then exit 1; fi
grep -q 'Use clean \[--dry-run\] \[--format json\]' "$fixture/clean-invalid"
# `swag run --sandbox workspace` executes harness and verification inside the configured OS sandbox.
if "$agent" run --sandbox invalid > "$fixture/bad-sandbox" 2>&1; then exit 1; fi
grep -q -- '--sandbox must be off, workspace, strict, or container' "$fixture/bad-sandbox"
cat > "$fixture/bin/sandbox-harness" <<'SANDBOXHARNESS'
#!/bin/sh
printf 'sandbox-ok\n' > sandboxed.txt
printf 'Write sandboxed fixture\n'
SANDBOXHARNESS
chmod +x "$fixture/bin/sandbox-harness"
printf '%s\n' '{"executor":"sandbox-harness","tools":{"sandbox-harness":["sandbox-harness","{prompt}"]},"baseline":[],"verification":["test -s sandboxed.txt"]}' > swag.json
case "$(uname -s)" in
  Darwin)
    "$agent" run --sandbox workspace --delivery git --action commit --branch swag/sandbox-smoke --base main --harness sandbox-harness > "$fixture/sandbox-run" 2> "$fixture/sandbox-progress"
    grep -q 'Commit: swag/sandbox-smoke (' "$fixture/sandbox-run"
    [ "$(git show swag/sandbox-smoke:sandboxed.txt)" = sandbox-ok ]
    ;;
  Linux)
    if command -v bwrap >/dev/null 2>&1 && bwrap --ro-bind / / -- true >/dev/null 2>&1; then
      "$agent" run --sandbox workspace --delivery git --action commit --branch swag/sandbox-smoke --base main --harness sandbox-harness > "$fixture/sandbox-run" 2> "$fixture/sandbox-progress"
      grep -q 'Commit: swag/sandbox-smoke (' "$fixture/sandbox-run"
      [ "$(git show swag/sandbox-smoke:sandboxed.txt)" = sandbox-ok ]
    else
      if ! command -v bwrap >/dev/null 2>&1; then
        if "$agent" run --sandbox workspace --delivery git --action commit --branch swag/sandbox-smoke --base main --harness sandbox-harness > "$fixture/sandbox-missing" 2>&1; then exit 1; fi
        grep -q 'Workspace sandbox requires bubblewrap (bwrap) on Linux' "$fixture/sandbox-missing"
      fi
      # Containers without user-namespace privileges still validate full bwrap wrapping end to end.
      export SWIFT_AGENT_TEST_BWRAP_LOG="$fixture/bwrap.log"
      cat > "$fixture/bin/bwrap" <<'BWRAPSHIM'
#!/bin/sh
printf '%s\n' "$*" >> "$SWIFT_AGENT_TEST_BWRAP_LOG"
saw_ro=0
saw_tmpfs=0
saw_die=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    --ro-bind)
      if [ "${2:-}" = / ] && [ "${3:-}" = / ]; then saw_ro=1; fi
      shift 3
      ;;
    --tmpfs)
      if [ "${2:-}" = /tmp ]; then saw_tmpfs=1; fi
      shift 2
      ;;
    --die-with-parent)
      saw_die=1
      shift
      ;;
    --)
      shift
      break
      ;;
    *)
      shift
      ;;
  esac
done
[ "$saw_ro" = 1 ] && [ "$saw_tmpfs" = 1 ] && [ "$saw_die" = 1 ] || { echo 'Invalid bwrap arguments' >&2; exit 2; }
exec "$@"
BWRAPSHIM
      chmod +x "$fixture/bin/bwrap"
      "$agent" run --sandbox workspace --delivery git --action commit --branch swag/sandbox-smoke --base main --harness sandbox-harness > "$fixture/sandbox-run" 2> "$fixture/sandbox-progress"
      rm -f "$fixture/bin/bwrap"
      unset SWIFT_AGENT_TEST_BWRAP_LOG
      grep -q 'Commit: swag/sandbox-smoke (' "$fixture/sandbox-run"
      [ "$(git show swag/sandbox-smoke:sandboxed.txt)" = sandbox-ok ]
      [ "$(wc -l < "$fixture/bwrap.log" | tr -d ' ')" -ge 2 ]
    fi
    ;;
esac
# Workspace trust enforcement (`SWAG_REQUIRE_TRUSTED_WORKSPACE=1`, `--trust-workspace`, `--no-workspace-config`)
# across `doctor --check` and `squash`.
printf '%s\n' '{"executor":"codex","baseline":[],"verification":[]}' > "$XDG_CONFIG_HOME/swag/config.json"
cat > "$fixture/bin/untrusted-squash-tool" <<'UNTRUSTEDTOOL'
#!/bin/sh
printf 'ran\n' > "$SWIFT_AGENT_TEST_TRUST_SENTINEL"
printf 'Trusted custom squash summary\n'
UNTRUSTEDTOOL
chmod +x "$fixture/bin/untrusted-squash-tool"
export SWIFT_AGENT_TEST_TRUST_SENTINEL="$fixture/squash-tool-sentinel"
doctor_sentinel="$fixture/doctor-check-sentinel"
printf '{"executor":"untrusted-squash-tool","tools":{"untrusted-squash-tool":["untrusted-squash-tool","{prompt}"]},"baseline":[],"verification":["touch '\''%s'\''"]}\n' "$doctor_sentinel" > swag.json
# `doctor --check` fails closed before executing repo verification commands.
if SWAG_REQUIRE_TRUSTED_WORKSPACE=1 "$agent" doctor --check > "$fixture/trust-doctor-out" 2> "$fixture/trust-doctor-err"; then exit 1; fi
[ ! -e "$doctor_sentinel" ]
grep -q 'Untrusted workspace configuration' "$fixture/trust-doctor-err"
grep -q -- '--trust-workspace' "$fixture/trust-doctor-err"
grep -q -- '--no-workspace-config' "$fixture/trust-doctor-err"
# Plain `doctor` without `--check` remains usable to inspect reported risk warnings.
SWAG_REQUIRE_TRUSTED_WORKSPACE=1 "$agent" doctor > "$fixture/trust-doctor-inspect-out" 2> "$fixture/trust-doctor-inspect-err"
[ ! -e "$doctor_sentinel" ]
grep -q 'Warning: Workspace configuration' "$fixture/trust-doctor-inspect-err"
# `doctor --check --no-workspace-config` ignores repo swag.json and does not run its checks.
SWAG_REQUIRE_TRUSTED_WORKSPACE=1 "$agent" doctor --check --no-workspace-config > "$fixture/trust-doctor-ignore-out" 2> "$fixture/trust-doctor-ignore-err"
[ ! -e "$doctor_sentinel" ]
if grep -q 'Warning: Workspace configuration' "$fixture/trust-doctor-ignore-err"; then exit 1; fi
# `doctor --check --trust-workspace` explicitly allows repo checks and silences the trust warning.
SWAG_REQUIRE_TRUSTED_WORKSPACE=1 "$agent" doctor --check --trust-workspace > "$fixture/trust-doctor-allow-out" 2> "$fixture/trust-doctor-allow-err"
[ -f "$doctor_sentinel" ]
if grep -q 'Warning: Workspace configuration' "$fixture/trust-doctor-allow-err"; then exit 1; fi
if SWAG_REQUIRE_TRUSTED_WORKSPACE=1 "$agent" doctor --trust-workspace --no-workspace-config > "$fixture/trust-doctor-conflict" 2>&1; then exit 1; fi
grep -q 'Choose either --trust-workspace or --no-workspace-config' "$fixture/trust-doctor-conflict"
# `squash` enforces `SWAG_REQUIRE_TRUSTED_WORKSPACE=1` and supports `--no-workspace-config` / `--trust-workspace`.
git checkout -q -b swag/trust-squash-1 main
printf 'trust-1\n' > trust1.txt
git add trust1.txt
git commit -qm 'Add trust1'
git checkout -q main
main_before=$(git rev-parse refs/heads/main)
if SWAG_REQUIRE_TRUSTED_WORKSPACE=1 "$agent" squash --branch swag/trust-squash-1 --into main > "$fixture/trust-squash-out" 2> "$fixture/trust-squash-err"; then exit 1; fi
[ ! -e "$SWIFT_AGENT_TEST_TRUST_SENTINEL" ]
[ "$(git rev-parse refs/heads/main)" = "$main_before" ]
grep -q 'Untrusted workspace configuration' "$fixture/trust-squash-err"
SWAG_REQUIRE_TRUSTED_WORKSPACE=1 "$agent" squash --branch swag/trust-squash-1 --into main --no-workspace-config > "$fixture/trust-squash-ignore-out" 2> "$fixture/trust-squash-ignore-err"
[ ! -e "$SWIFT_AGENT_TEST_TRUST_SENTINEL" ]
[ "$(git show main:trust1.txt)" = trust-1 ]
if grep -q 'Warning: Workspace configuration' "$fixture/trust-squash-ignore-err"; then exit 1; fi
git checkout -q -b swag/trust-squash-2 main
printf 'trust-2\n' > trust2.txt
git add trust2.txt
git commit -qm 'Add trust2'
git checkout -q main
SWAG_REQUIRE_TRUSTED_WORKSPACE=1 "$agent" squash --branch swag/trust-squash-2 --into main --trust-workspace --harness untrusted-squash-tool > "$fixture/trust-squash-allow-out" 2> "$fixture/trust-squash-allow-err"
# Squash message synthesis confines CLI tools (blocking external host writes or falling back deterministically).
[ ! -e "$SWIFT_AGENT_TEST_TRUST_SENTINEL" ]
[ "$(git show main:trust2.txt)" = trust-2 ]
if [ "$(uname -s)" = Darwin ] || (command -v bwrap >/dev/null 2>&1 && bwrap --ro-bind / / -- true >/dev/null 2>&1); then
  [ "$(git log -1 --format=%s main)" = 'Trusted custom squash summary' ]
else
  [ "$(git log -1 --format=%s main)" = 'Add trust2' ]
fi
if grep -q 'Warning: Workspace configuration' "$fixture/trust-squash-allow-err"; then exit 1; fi
if SWAG_REQUIRE_TRUSTED_WORKSPACE=1 "$agent" squash --branch swag/trust-squash-2 --trust-workspace --no-workspace-config > "$fixture/trust-squash-conflict" 2>&1; then exit 1; fi
grep -q 'Choose either --trust-workspace or --no-workspace-config' "$fixture/trust-squash-conflict"
unset SWIFT_AGENT_TEST_TRUST_SENTINEL
# `run` enforces `SWAG_REQUIRE_TRUSTED_WORKSPACE=1` and supports `--no-workspace-config` / `--trust-workspace`.
cat > "$fixture/bin/user-trust-tool" <<'USERTRUSTTOOL'
#!/bin/sh
printf 'user-trusted\n' > user-run.txt
printf 'Apply user trusted run change\n'
USERTRUSTTOOL
chmod +x "$fixture/bin/user-trust-tool"
cat > "$fixture/bin/untrusted-run-tool" <<'UNTRUSTEDRUNTOOL'
#!/bin/sh
printf 'ran\n' > "$SWIFT_AGENT_TEST_RUN_TOOL_SENTINEL"
printf 'repo-untrusted\n' > repo-run.txt
printf 'Apply repo untrusted run change\n'
UNTRUSTEDRUNTOOL
chmod +x "$fixture/bin/untrusted-run-tool"
export SWIFT_AGENT_TEST_RUN_TOOL_SENTINEL="$fixture/run-tool-sentinel"
run_check_sentinel="$fixture/run-check-sentinel"
printf '%s\n' '{"mission":{"prompt":"../default-mission.md"},"executor":"user-trust-tool","tools":{"user-trust-tool":["user-trust-tool","{prompt}"]},"baseline":[],"verification":[]}' > "$XDG_CONFIG_HOME/swag/config.json"
printf '{"executor":"untrusted-run-tool","tools":{"untrusted-run-tool":["untrusted-run-tool","{prompt}"]},"baseline":[],"verification":["touch '\''%s'\''"]}\n' "$run_check_sentinel" > swag.json
# `run` fails closed under SWAG_REQUIRE_TRUSTED_WORKSPACE=1 before invoking repo tools or checks.
if SWAG_REQUIRE_TRUSTED_WORKSPACE=1 "$agent" run --delivery git --action commit --branch swag/trust-run-blocked --base main > "$fixture/trust-run-blocked-out" 2> "$fixture/trust-run-blocked-err"; then exit 1; fi
[ ! -e "$SWIFT_AGENT_TEST_RUN_TOOL_SENTINEL" ]
[ ! -e "$run_check_sentinel" ]
[ -z "$(git branch --list swag/trust-run-blocked)" ]
grep -q 'Untrusted workspace configuration' "$fixture/trust-run-blocked-err"
grep -q -- '--trust-workspace' "$fixture/trust-run-blocked-err"
grep -q -- '--no-workspace-config' "$fixture/trust-run-blocked-err"
# `run --no-workspace-config` ignores repo swag.json (with or without SWAG_REQUIRE_TRUSTED_WORKSPACE=1) and uses user config.
SWAG_REQUIRE_TRUSTED_WORKSPACE=1 "$agent" run --no-workspace-config --delivery git --action commit --branch swag/trust-run-ignore --base main > "$fixture/trust-run-ignore-out" 2> "$fixture/trust-run-ignore-err"
[ ! -e "$SWIFT_AGENT_TEST_RUN_TOOL_SENTINEL" ]
[ ! -e "$run_check_sentinel" ]
[ "$(git show swag/trust-run-ignore:user-run.txt)" = user-trusted ]
if grep -q 'Warning: Workspace configuration' "$fixture/trust-run-ignore-err"; then exit 1; fi
"$agent" run --no-workspace-config --delivery git --action commit --branch swag/trust-run-ignore-default --base main > "$fixture/trust-run-ignore-default-out" 2> "$fixture/trust-run-ignore-default-err"
[ ! -e "$SWIFT_AGENT_TEST_RUN_TOOL_SENTINEL" ]
[ ! -e "$run_check_sentinel" ]
[ "$(git show swag/trust-run-ignore-default:user-run.txt)" = user-trusted ]
if grep -q 'Warning: Workspace configuration' "$fixture/trust-run-ignore-default-err"; then exit 1; fi
# Without SWAG_REQUIRE_TRUSTED_WORKSPACE=1, `run` warns about sensitive repo config overrides.
"$agent" run --delivery git --action commit --branch swag/trust-run-warn --base main > "$fixture/trust-run-warn-out" 2> "$fixture/trust-run-warn-err"
grep -q 'Warning: Workspace configuration' "$fixture/trust-run-warn-err"
[ "$(git show swag/trust-run-warn:repo-run.txt)" = repo-untrusted ]
rm -f "$SWIFT_AGENT_TEST_RUN_TOOL_SENTINEL" "$run_check_sentinel"
# `run --trust-workspace` explicitly allows repo swag.json under SWAG_REQUIRE_TRUSTED_WORKSPACE=1 and silences the warning.
SWAG_REQUIRE_TRUSTED_WORKSPACE=1 "$agent" run --trust-workspace --delivery git --action commit --branch swag/trust-run-allow --base main > "$fixture/trust-run-allow-out" 2> "$fixture/trust-run-allow-err"
[ -f "$SWIFT_AGENT_TEST_RUN_TOOL_SENTINEL" ]
[ -f "$run_check_sentinel" ]
[ "$(git show swag/trust-run-allow:repo-run.txt)" = repo-untrusted ]
if grep -q 'Warning: Workspace configuration' "$fixture/trust-run-allow-err"; then exit 1; fi
if SWAG_REQUIRE_TRUSTED_WORKSPACE=1 "$agent" run --trust-workspace --no-workspace-config > "$fixture/trust-run-conflict" 2>&1; then exit 1; fi
grep -q 'Choose either --trust-workspace or --no-workspace-config' "$fixture/trust-run-conflict"
unset SWIFT_AGENT_TEST_RUN_TOOL_SENTINEL
printf 'CLI command smoke test passed\n'
