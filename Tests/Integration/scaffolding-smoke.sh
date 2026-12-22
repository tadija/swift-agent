#!/bin/sh
set -eu
source_directory=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT HUP INT TERM
if [ -n "${1:-}" ]; then
    swag="$1"
else
    swift build --package-path "$source_directory" --product swag
    bin=$(swift build --package-path "$source_directory" --show-bin-path)
    swag="$bin/swag"
fi
"$swag" init my-agent --directory "$fixture/my-agent"
# Replace only the dependency for pre-release verification; normal output stays remote.
swift - "$fixture/my-agent/Package.swift" "$source_directory" <<'SWIFT'
import Foundation
let manifest = URL(fileURLWithPath: CommandLine.arguments[1])
let source = try String(contentsOf: manifest, encoding: .utf8)
let pattern = #"\.package\(url: "https://github.com/tadija/swift-agent.git", \.upToNextMinor\(from: "[^"]+"\)\)"#
let expression = try NSRegularExpression(pattern: pattern)
let range = NSRange(source.startIndex..., in: source)
guard let match = expression.firstMatch(in: source, range: range),
      let dependency = Range(match.range, in: source) else {
    fatalError("Generated manifest must declare the remote SwiftAgent dependency")
}
let replacement = ".package(name: \"swift-agent\", path: " + String(reflecting: CommandLine.arguments[2]) + ")"
try source.replacingCharacters(in: dependency, with: replacement).write(to: manifest, atomically: true, encoding: .utf8)
SWIFT
swift build --package-path "$fixture/my-agent" --product my-agent
consumer_bin=$(swift build --package-path "$fixture/my-agent" --show-bin-path)
cp "$consumer_bin/my-agent" "$fixture/agent"
rm -rf "$fixture/my-agent"
"$fixture/agent" --version | grep 'My Agent 0.1.0'
"$fixture/agent" --help > "$fixture/help"
if grep -q 'init IDENTIFIER' "$fixture/help"; then exit 1; fi
if "$fixture/agent" init unwanted > "$fixture/error" 2>&1; then exit 1; fi
mkdir "$fixture/project"
cd "$fixture/project"
git init -q -b main
git -c user.name=Fixture -c user.email=fixture@example.invalid commit --allow-empty -qm Initial
"$fixture/agent" config --prompt | grep 'Improve one unclear or missing usage example'
printf 'Scaffolding smoke test passed\n'
