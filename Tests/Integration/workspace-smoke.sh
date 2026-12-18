#!/bin/sh
set -eu
agent=${1:?usage: workspace-smoke.sh /absolute/path/to/swag}
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT HUP INT TERM
export XDG_CONFIG_HOME="$fixture/config"
export XDG_DATA_HOME="$fixture/data"
mkdir -p "$fixture/project" "$fixture/bin"
cat > "$fixture/bin/worker" <<'HARNESS'
#!/bin/sh
if [ -d input ] && [ -d output ]; then
    mkdir -p output/nested
    printf '\000\377' >> output/nested/artifact.bin
    printf scratch > scratch.txt
else
    printf changed > result.txt
fi
printf 'Produce workspace deliverables\n'
HARNESS
cat > "$fixture/bin/gh" <<'GH'
#!/bin/sh
case "$1 $2" in
  'auth status') exit 0 ;;
  'pr list') printf '[]\n' ;;
  'pr create') printf 'https://github.com/fixture/repo/pull/1\n' ;;
  *) exit 2 ;;
esac
GH
chmod +x "$fixture/bin/worker" "$fixture/bin/gh"
export PATH="$fixture/bin:$PATH"
cd "$fixture/project"
printf 'Produce useful artifacts\n' > mission.md
printf '%s\n' '{"executor":"worker","tools":{"worker":["worker","{prompt}"]},"mission":{"prompt":"mission.md"},"verification":[]}' > swag.json
"$agent" run --delivery local > "$fixture/standard"
grep -q 'changed on workspace' "$fixture/standard"
[ "$(cat result.txt)" = changed ]
[ ! -e .git ]
if "$agent" run --delivery git > "$fixture/invalid" 2>&1; then exit 1; fi
grep -q 'Git delivery requires' "$fixture/invalid"
# Reject an unsupported workspace/delivery combination before probing the harness.
if "$agent" run --delivery git --harness ollama > "$fixture/early-invalid" 2>&1; then exit 1; fi
grep -q 'Git delivery requires' "$fixture/early-invalid"
mkdir input
printf '\000\377\001' > input/source.bin
cp input/source.bin "$fixture/source.bin"
"$agent" run --delivery local --mode io --count 2 > "$fixture/io"
[ "$(wc -c < output/nested/artifact.bin | tr -d ' ')" = 4 ]
cmp input/source.bin "$fixture/source.bin"
[ ! -e scratch.txt ]
"$agent" status | grep -q 'Mode: io'
"$agent" history | grep -q changed
"$agent" doctor | grep -q 'ordinary directory'
git init -q -b main
git config user.name Fixture
git config user.email fixture@example.invalid
git add .
git commit -qm Initial
git init -q --bare "$fixture/remote.git"
git remote add origin "$fixture/remote.git"
for action in commit push pr; do
  "$agent" run --delivery git --action "$action" --mode io --branch "artifacts-$action" > "$fixture/$action"
  git diff --name-only main "artifacts-$action" > "$fixture/paths"
  [ "$(cat "$fixture/paths")" = output/nested/artifact.bin ]
done
grep -q 'Commit: artifacts-commit (' "$fixture/commit"
grep -q pushed "$fixture/push"
grep -q pr_opened "$fixture/pr"
"$agent" run --delivery local --mode io > "$fixture/git-local"
grep -q 'changed on main' "$fixture/git-local"
[ -z "$(git diff --cached)" ]
cmp input/source.bin "$fixture/source.bin"
[ ! -e scratch.txt ]
printf 'Workspace CLI smoke passed\n'
