#!/bin/sh
set -eu
agent=${1:?usage: delivery-smoke.sh /absolute/path/to/swift-agent}
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT HUP INT TERM
export XDG_CONFIG_HOME="$fixture/config"
export XDG_DATA_HOME="$fixture/data"
export DELIVERY_GH_LOG="$fixture/gh.log"
export DELIVERY_PR="$fixture/pr"
export DELIVERY_VALUE=after
mkdir -p "$fixture/bin" "$fixture/project"
cat > "$fixture/bin/editor-fixture" <<'HARNESS'
#!/bin/sh
printf '%s\n' "$DELIVERY_VALUE" > value.txt
printf 'Improve the delivery fixture\n'
HARNESS
cat > "$fixture/bin/gh" <<'GH'
#!/bin/sh
printf '%s\n' "$*" >> "$DELIVERY_GH_LOG"
case "$1 $2" in
  'auth status') exit 0 ;;
  'pr list')
    if [ -f "$DELIVERY_PR" ]; then
      printf '[{"url":"https://github.com/fixture/repo/pull/1"}]\n'
    else printf '[]\n'; fi ;;
  'pr create') touch "$DELIVERY_PR"; printf 'https://github.com/fixture/repo/pull/1\n' ;;
  *) exit 2 ;;
esac
GH
chmod +x "$fixture/bin/editor-fixture" "$fixture/bin/gh"
export PATH="$fixture/bin:$PATH"
cd "$fixture/project"
git init -q -b main
git config user.name Fixture
git config user.email fixture@example.invalid
printf 'before\n' > value.txt
printf 'Improve one fixture\n' > "$fixture/mission.md"
printf '%s\n' '{"prompt":"../mission.md","harness":"custom","customCommand":["editor-fixture","{prompt}"],"verification":["test -s value.txt"]}' > swift-agent.json
git add .
git commit -qm Initial
"$agent" run > "$fixture/local"
grep -q 'changed on main' "$fixture/local"
[ "$(git rev-list --all --count)" = 1 ]
[ -z "$(git diff --cached)" ]
[ "$(cat value.txt)" = after ]
git restore value.txt
"$agent" run --mode git --git-action commit > "$fixture/commit"
grep -q 'committed on main' "$fixture/commit"
[ -z "$(git status --porcelain)" ]
export DELIVERY_VALUE=develop
"$agent" run --mode git --git-action commit --branch develop > "$fixture/develop"
grep -q 'committed on develop' "$fixture/develop"
[ "$(git show develop:value.txt)" = develop ]
[ "$(cat value.txt)" = after ]
git init -q --bare "$fixture/remote.git"
git remote add origin "$fixture/remote.git"
export DELIVERY_VALUE=pushed
"$agent" run --branch develop --mode git --git-action push > "$fixture/push"
grep -q 'pushed on develop' "$fixture/push"
[ "$(git --git-dir="$fixture/remote.git" rev-parse develop)" = "$(git rev-parse develop)" ]
[ ! -e "$DELIVERY_GH_LOG" ]
# Explicit CLI mode and branch override the repository's push/develop defaults.
cp swift-agent.json "$fixture/original-config"
sed 's/^{/{"mode":"git","gitAction":"push","branch":"develop",/' swift-agent.json > "$fixture/configured"
mv "$fixture/configured" swift-agent.json
export DELIVERY_VALUE=cli-override
before=$(git --git-dir="$fixture/remote.git" rev-parse develop)
"$agent" run --mode local --branch main > "$fixture/override"
grep -q 'changed on main' "$fixture/override"
[ "$(git --git-dir="$fixture/remote.git" rev-parse develop)" = "$before" ]
cp "$fixture/original-config" swift-agent.json
git restore value.txt
export DELIVERY_VALUE=pr
"$agent" run --mode git --git-action pr > "$fixture/pr-run"
grep -q 'pr_opened on swift-agent-change-' "$fixture/pr-run"
topic=$(sed -n 's/^pr_opened on \([^ ]*\).*/\1/p' "$fixture/pr-run")
grep -q -- "--head $topic --base main" "$DELIVERY_GH_LOG"
grep -q 'https://github.com/fixture/repo/pull/1' "$fixture/pr-run"
export DELIVERY_VALUE=updated-pr
"$agent" run --mode git --git-action pr --branch "$topic" > "$fixture/pr-update"
[ "$(grep -c '^pr create ' "$DELIVERY_GH_LOG")" = 1 ]
[ "$(git symbolic-ref --short HEAD)" = main ]
# Removed delivery modes and the push property must fail instead of being normalized.
for mode in commit push pr branch; do
    if "$agent" run --mode "$mode" > "$fixture/invalid-mode" 2>&1; then exit 1; fi
    grep -q -- '--mode must be local or git' "$fixture/invalid-mode"
done
cp swift-agent.json "$fixture/current-config"
for setting in '"push":true' '"push":false' '"mode":"commit"' '"mode":"push"' '"mode":"pr"'; do
    printf '{%s}\n' "$setting" > swift-agent.json
    if "$agent" config > "$fixture/invalid-config" 2>&1; then exit 1; fi
    grep -q 'swift-agent.json' "$fixture/invalid-config"
done
cp "$fixture/current-config" swift-agent.json
printf 'Delivery CLI smoke test passed\n'
