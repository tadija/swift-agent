#!/bin/sh
set -eu
source_directory=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT HUP INT TERM
mkdir "$fixture/source"
(cd "$source_directory" && tar --exclude=.build --exclude=.git -cf - .) | (cd "$fixture/source" && tar --no-same-owner -xf -)
cd "$fixture/source"
# Redirect only this disposable upstream copy to its local trusted source.
swift - "$fixture/source" <<'SWIFT'
import Foundation
let source = URL(fileURLWithPath: CommandLine.arguments[1])
let input = source.appendingPathComponent("Sources/swag/agent.json")
var product = try JSONSerialization.jsonObject(with: Data(contentsOf: input)) as! [String: Any]
product["update"] = ["repository": source.absoluteString]
try JSONSerialization.data(withJSONObject: product, options: [.prettyPrinted, .sortedKeys]).write(to: input)
SWIFT
git init -q -b main
git add .
git -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm Fixture
# The seed only needs to invoke update. The updater itself must perform the real
# release build; CI also builds and tests the packaged release CLI separately.
swift build --product swag
mkdir -p "$fixture/bin"
cp .build/debug/swag "$fixture/bin/"
before=$("$fixture/bin/swag" --version)
# This is the actual upstream entry point, generated metadata, CLI and updater.
"$fixture/bin/swag" update > "$fixture/update"
grep -q 'Installed Swift Agent .*source ' "$fixture/update"
[ "$("$fixture/bin/swag" --version)" = "$before" ]
sh Tests/Integration/generic-cli-smoke.sh "$fixture/bin/swag"
# Detailed CLI command coverage runs separately against the packaged release CLI.
printf 'Upstream source update smoke test passed\n'
