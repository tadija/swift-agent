#!/bin/sh
set -eu
source_directory=$(CDPATH= cd -- "$(dirname -- "$0")/../.." && pwd)
fixture=$(mktemp -d)
trap 'rm -rf "$fixture"' EXIT HUP INT TERM
# An archive copy has no Git metadata and lets us test tool-source changes safely.
mkdir "$fixture/Tooling"
(cd "$source_directory" && tar --exclude=.build --exclude=.git -cf - .) | (cd "$fixture/Tooling" && tar --no-same-owner -xf -)
mkdir -p "$fixture/Consumer/Sources/WithMission" "$fixture/Consumer/Sources/MetadataOnly"
cat > "$fixture/Consumer/Package.swift" <<'PACKAGE'
// swift-tools-version: 6.1
import PackageDescription
let package = Package(name: "PluginConsumer", platforms: [.macOS(.v13)], dependencies: [
    .package(name: "swift-agent", path: "../Tooling")
], targets: [
    .executableTarget(name: "WithMission", exclude: ["prompt.md", "agent.json", "Templates"], plugins: [
        .plugin(name: "AgentProductPlugin", package: "swift-agent")
    ]),
    .executableTarget(name: "MetadataOnly", exclude: ["agent.json"], plugins: [
        .plugin(name: "AgentProductPlugin", package: "swift-agent")
    ])
])
PACKAGE
cat > "$fixture/Consumer/Sources/WithMission/main.swift" <<'SWIFT'
import Foundation
let text = CommandLine.arguments.contains("--template")
    ? EmbeddedTemplates.overrides["missions.documentation"] ?? "missing"
    : EmbeddedMission.prompt
FileHandle.standardOutput.write(Data(text.utf8))
SWIFT
cat > "$fixture/Consumer/Sources/WithMission/prompt.md" <<'MARKDOWN'
# Mission: café 🏕️
Preserve "quotes", \slashes, \(interpolation), {prompt}, $HOME and `literal`.

Multiline Markdown ends with a newline.
MARKDOWN
cat > "$fixture/Consumer/Sources/MetadataOnly/main.swift" <<'SWIFT'
let product = EmbeddedProduct.metadata
print(product.displayVersion)
print(product.executableName)
print(product.build ?? "unstamped")
print(product.update?.reference ?? "disabled")
SWIFT
printf '%s\n' '{"name":"Mission Fixture","version":"1.0.0","executableName":"mission-tool"}' > "$fixture/Consumer/Sources/WithMission/agent.json"
cat > "$fixture/Consumer/Sources/MetadataOnly/agent.json" <<'JSON'
{"name":"Café 🏕️ \"quotes\" \\slash","version":"1.2.3-rc.1+build.2","executableName":"fixture-tool","update":{"repository":"https://example.invalid/trusted"}}
JSON
mkdir -p "$fixture/Consumer/Sources/WithMission/Templates/Missions"
printf '%s\n' '# Product documentation — café' > "$fixture/Consumer/Sources/WithMission/Templates/Missions/documentation.md"
cd "$fixture/Consumer"
before=$(date -u +%Y%m%d%H%M%S)
swift build --product WithMission
swift build --product MetadataOnly
binary_directory=$(swift build --show-bin-path)
"$binary_directory/WithMission" > "$fixture/mission"
cmp Sources/WithMission/prompt.md "$fixture/mission"
"$binary_directory/WithMission" --template > "$fixture/template"
cmp Sources/WithMission/Templates/Missions/documentation.md "$fixture/template"
printf '%s\n' '# Changed product template' > Sources/WithMission/Templates/Missions/documentation.md
swift build --product WithMission
"$binary_directory/WithMission" --template > "$fixture/template"
cmp Sources/WithMission/Templates/Missions/documentation.md "$fixture/template"
# Fail at build time rather than embedding invalid catalog entries.
printf '%s\n' 'Unknown' > Sources/WithMission/Templates/Missions/unknown.md
if swift build --product WithMission > "$fixture/invalid-template" 2>&1; then exit 1; fi
grep -q 'Unknown template identifier: missions.unknown' "$fixture/invalid-template"
rm Sources/WithMission/Templates/Missions/unknown.md
printf '%s\n' '{{unknown}}' > Sources/WithMission/Templates/Missions/documentation.md
if swift build --product WithMission > "$fixture/invalid-template" 2>&1; then exit 1; fi
grep -q 'Unknown placeholders in missions.documentation: unknown' "$fixture/invalid-template"
printf '%s\n' '# Product documentation' > Sources/WithMission/Templates/Missions/documentation.md
swift build --product WithMission

"$binary_directory/MetadataOnly" > "$fixture/product"
after=$(date -u +%Y%m%d%H%M%S)
stamp=$(sed -n '3p' "$fixture/product")
[ "${#stamp}" -eq 14 ]
[ "$stamp" -ge "$before" ]
[ "$stamp" -le "$after" ]
printf '%s\n' "Café 🏕️ \"quotes\" \\slash 1.2.3-rc.1+build.2 ($stamp)" fixture-tool "$stamp" main > "$fixture/expected-product"
cmp "$fixture/expected-product" "$fixture/product"
# Stamp the consuming repository, not the tooling dependency, and refresh on
# Git-only changes without cleaning the build directory.
git init -q -b main
git add Package.swift Sources
git -c user.name=Fixture -c user.email=fixture@example.invalid commit -qm Consumer
swift build --product MetadataOnly
"$binary_directory/MetadataOnly" > "$fixture/product"
grep -Fq "($(git rev-parse --short=7 HEAD))" "$fixture/product"
git -c user.name=Fixture -c user.email=fixture@example.invalid commit --allow-empty -qm Next
swift build --product MetadataOnly
"$binary_directory/MetadataOnly" > "$fixture/product"
grep -Fq "($(git rev-parse --short=7 HEAD))" "$fixture/product"
# Incremental builds must incorporate changes to either input independently.
printf '\nChanged mission input.\n' >> Sources/WithMission/prompt.md
swift build --product WithMission
"$binary_directory/WithMission" > "$fixture/mission"
cmp Sources/WithMission/prompt.md "$fixture/mission"
sed 's/1.2.3-rc.1+build.2/2.0.0/;s/"executableName"/"build":"build.123","executableName"/' Sources/MetadataOnly/agent.json > "$fixture/metadata"
mv "$fixture/metadata" Sources/MetadataOnly/agent.json
swift build --product MetadataOnly
"$binary_directory/MetadataOnly" > "$fixture/product"
grep -Fq '2.0.0 (build.123)' "$fixture/product"
# Switching back to automatic stamping must restore the generated source.
cp Sources/MetadataOnly/agent.json "$fixture/explicit-metadata"
sed 's/"build":"build.123",//' Sources/MetadataOnly/agent.json > "$fixture/metadata"
mv "$fixture/metadata" Sources/MetadataOnly/agent.json
swift build --product MetadataOnly
"$binary_directory/MetadataOnly" > "$fixture/product"
grep -Fq "($(git rev-parse --short=7 HEAD))" "$fixture/product"
cp "$fixture/explicit-metadata" Sources/MetadataOnly/agent.json
swift build --product MetadataOnly
# Generated files must remain byte-identical across a no-op build.
mission_source=$(find .build -name EmbeddedMission.swift -print -quit)
product_source=$(find .build -name EmbeddedProduct.swift -print -quit)
cp "$mission_source" "$fixture/previous-mission.swift"
cp "$product_source" "$fixture/previous-product.swift"
swift build
cmp "$mission_source" "$fixture/previous-mission.swift"
cmp "$product_source" "$fixture/previous-product.swift"
# SwiftPM must rebuild the executable tool and rerun generation after source edits.
sed 's/Generated mission/Regenerated mission/' "$fixture/Tooling/Sources/TemplateGenerator/main.swift" > "$fixture/generator"
mv "$fixture/generator" "$fixture/Tooling/Sources/TemplateGenerator/main.swift"
sed 's/Generated product metadata/Regenerated product metadata/' "$fixture/Tooling/Sources/ProductMetadataGenerator/main.swift" > "$fixture/generator"
mv "$fixture/generator" "$fixture/Tooling/Sources/ProductMetadataGenerator/main.swift"
swift build
grep -q 'Regenerated mission' "$mission_source"
grep -q 'Regenerated product metadata' "$product_source"
# Install outside the build tree, remove all inputs, and run independently.
cp "$binary_directory/WithMission" "$fixture/mission-tool"
cp "$binary_directory/MetadataOnly" "$fixture/metadata-tool"
mv Sources/WithMission/prompt.md "$fixture/expected-mission"
mv Sources/MetadataOnly/agent.json "$fixture/saved-metadata"
(cd / && "$fixture/mission-tool") > "$fixture/mission"
(cd / && "$fixture/metadata-tool") > "$fixture/product"
cmp "$fixture/expected-mission" "$fixture/mission"
grep -Fq '2.0.0 (build.123)' "$fixture/product"
# Removing an optional mission must remove its generated API from compilation.
mv "$fixture/saved-metadata" Sources/MetadataOnly/agent.json
printf 'print(EmbeddedProduct.metadata.name)\n' > Sources/WithMission/main.swift
swift build --product WithMission
"$binary_directory/WithMission" | grep -q 'Mission Fixture'
# A stale generated mission must not remain available after removal.
printf 'print(EmbeddedMission.prompt)\n' > Sources/WithMission/main.swift
if swift build --product WithMission > "$fixture/absent-mission" 2>&1; then exit 1; fi
grep -q 'cannot find.*EmbeddedMission' "$fixture/absent-mission"
mv "$fixture/expected-mission" Sources/WithMission/prompt.md
swift build --product WithMission
# Required metadata fails clearly even when the mission is present.
for target in WithMission MetadataOnly; do
    mv "Sources/$target/agent.json" "$fixture/saved-metadata"
    if swift build --product "$target" > "$fixture/missing" 2>&1; then exit 1; fi
    grep -q 'AgentProductPlugin requires agent.json' "$fixture/missing"
    mv "$fixture/saved-metadata" "Sources/$target/agent.json"
done
# Malformed inputs fail in generation and cannot overwrite prior valid output.
cp "$mission_source" "$fixture/valid-mission.swift"
cp "$product_source" "$fixture/valid-product.swift"
: > Sources/WithMission/prompt.md
if swift build --product WithMission > "$fixture/invalid" 2>&1; then exit 1; fi
grep -q 'Mission must be nonempty UTF-8 Markdown' "$fixture/invalid"
cmp "$mission_source" "$fixture/valid-mission.swift"
printf 'valid mission\n' > Sources/WithMission/prompt.md
printf '%s\n' '{"name":"Fixture","version":"invalid","executableName":"fixture"}' > Sources/MetadataOnly/agent.json
if swift build --product MetadataOnly > "$fixture/invalid" 2>&1; then exit 1; fi
grep -q 'version must be a Semantic Version' "$fixture/invalid"
cmp "$product_source" "$fixture/valid-product.swift"
# The metadata generator accepts arbitrary filenames, without the plugin/engine.
swift build --package-path "$fixture/Tooling" --product ProductMetadataGenerator
tool_directory=$(swift build --package-path "$fixture/Tooling" --show-bin-path)
printf '%s\n' '{"name":"Standalone","version":"1.0.0","executableName":"standalone"}' > "$fixture/product.json"
"$tool_directory/ProductMetadataGenerator" "$fixture/product.json" "$fixture/Standalone.swift"
grep -q 'enum EmbeddedProduct' "$fixture/Standalone.swift"
if "$tool_directory/ProductMetadataGenerator" "$fixture/missing.json" "$fixture/Standalone.swift" > "$fixture/io-error" 2>&1; then exit 1; fi
grep -q ProductMetadataGenerator "$fixture/io-error"
# Failed output writes also produce a clean diagnostic and nonzero status.
if "$tool_directory/ProductMetadataGenerator" "$fixture/product.json" /dev/null/output.swift > "$fixture/io-error" 2>&1; then exit 1; fi
grep -q ProductMetadataGenerator "$fixture/io-error"
printf 'Agent product build tool smoke test passed\n'
