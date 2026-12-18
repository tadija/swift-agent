#!/bin/sh
set -eu
agent=${1:?usage: missions-smoke.sh /absolute/path/to/swag}
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT HUP INT TERM
export XDG_CONFIG_HOME="$fixture/config"
export XDG_DATA_HOME="$fixture/data"
mkdir -p "$fixture/project/input" "$fixture/bin"
cd "$fixture/project"
printf 'name: Ada\n' > input/person.txt
export PATH="$fixture/bin:$PATH"
"$agent" mission list | grep -q data-extraction
if "$agent" missions > "$fixture/removed-command" 2>&1; then exit 1; fi
grep -q 'Unknown command' "$fixture/removed-command"
if "$agent" mission > "$fixture/missing-subcommand" 2>&1; then exit 1; fi
grep -q 'Use mission list or mission NAME' "$fixture/missing-subcommand"
"$agent" mission documentation | grep -q 'Documentation improvement'
cat > "$fixture/bin/extract" <<'HARNESS'
#!/bin/sh
case "$1" in *'Structured data extraction'*'Completion criteria:'*) ;; *) exit 2;; esac
grep -q 'name: Ada' input/person.txt
printf '[{"name":"Ada","source":"person.txt"}]\n' > output/records.json
printf 'Extract records\n'
HARNESS
cat > "$fixture/bin/claude" <<'HARNESS'
#!/bin/sh
if [ "$1" = --help ]; then printf '%s\n' '--print --permission-mode'; exit; fi
test -s output/records.json
printf 'Processed person.txt; extracted Ada with its source; no missing values or ambiguities.\n' > output/report.md
printf 'Review extracted records\nSWIFT_AGENT_MISSION_COMPLETE\n'
HARNESS
chmod +x "$fixture/bin/extract" "$fixture/bin/claude"
printf '%s\n' '{"mission":{"prompt":"missing-overridden.md"},"executor":["extract-tool","claude"],"tools":{"extract-tool":["extract","{prompt}"]},"baseline":[],"verification":["test -s output/records.json"]}' > swag.json
if "$agent" run --mission data-extraction --prompt missing.md > "$fixture/conflict" 2>&1; then exit 1; fi
grep -q 'Choose only one of --mission, --prompt, or --flow' "$fixture/conflict"
"$agent" run --mission data-extraction --mode io --count 5 > "$fixture/finite"
grep -q '2 iteration(s): 2 change(s), 0 failure(s)' "$fixture/finite"
grep -q 'Mission completed' "$fixture/finite"
"$agent" history > "$fixture/history"
grep -q '\[extract-tool\]' "$fixture/history"
grep -q '\[claude\]' "$fixture/history"
cat > "$fixture/bin/document" <<'HARNESS'
#!/bin/sh
case "$1" in *'Documentation improvement'*) ;; *) exit 2;; esac
printf 'Document usage\nSWIFT_AGENT_MISSION_COMPLETE\n'
HARNESS
chmod +x "$fixture/bin/document"
printf '%s\n' '{"executor":"doc-tool","tools":{"doc-tool":["document","{prompt}"]}}' > swag.json
"$agent" run --mission documentation --count 5 > "$fixture/continuous"
grep -q '2 consecutive attempts without a candidate' "$fixture/continuous"
if grep -q 'Mission completed' "$fixture/continuous"; then exit 1; fi
printf 'Mission library, rotation, finite IO, and continuous CLI smoke test passed\n'

# A CLI single-harness choice overrides a configured rotation before detection.
printf '%s\n' '{"executor":["unavailable"],"tools":{"doc-tool":["document","{prompt}"]}}' > swag.json
"$agent" run --mission documentation --harness doc-tool > "$fixture/single"
grep -q 'Harnesses: doc-tool.' "$fixture/single"

# A comma-separated CLI rotation tolerates spaces around commas.
printf '%s\n' '{"tools":{"doc-tool":["document","{prompt}"],"doc-two":["document","{prompt}"]}}' > swag.json
"$agent" run --mission documentation --harness 'doc-tool , doc-two' > "$fixture/spaced"
grep -q 'Harnesses: doc-tool, doc-two.' "$fixture/spaced"
printf '%s\n' '{"executor":["unavailable"],"tools":{"doc-tool":["document","{prompt}"]}}' > swag.json

# Explicit criteria turn this unchanged continuous assignment into finite completion.
"$agent" run --mission documentation --harness doc-tool --count 5 --completion-criteria 'The documentation was reviewed' > "$fixture/completion"
grep -q 'Mission completed' "$fixture/completion"
grep -q '1 iteration(s): 0 change(s), 0 failure(s)' "$fixture/completion"
printf 'CLI harness precedence and explicit completion smoke checks passed\n'
