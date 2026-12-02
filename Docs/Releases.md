# Binary releases

## Install

Choose an archive from [GitHub Releases](https://github.com/tadija/swift-agent/releases):
`swift-agent-<VERSION>-<PLATFORM>.tar.gz`, where platform is `macos-arm64`,
`macos-x86_64`, `linux-arm64`, or `linux-x86_64` (`aarch64` means ARM64).
Archives contain the executable, README, and license at the root.

```sh
version=REPLACE_WITH_RELEASE_VERSION
platform=macos-arm64 # or macos-x86_64, linux-arm64, linux-x86_64
asset="swift-agent-$version-$platform.tar.gz"
base="https://github.com/tadija/swift-agent/releases/download/$version"
curl -fLO "$base/$asset"
curl -fLO "$base/$asset.sha256"
shasum -a 256 -c "$asset.sha256" # Linux: sha256sum -c "$asset.sha256"
mkdir -p unpacked "$HOME/.local/bin"
tar -xzf "$asset" -C unpacked
install -m 755 "unpacked/swift-agent" "$HOME/.local/bin/swift-agent"
export PATH="$HOME/.local/bin:$PATH"
swift-agent --version
```

Older releases may contain only source archives. Checksums detect corruption,
not authenticity. macOS executables are unsigned and not notarized.

## Runtime requirements

- macOS: deployment target 13+, tested on macOS 26 in CI; no Swift installation needed.
- Linux: Ubuntu 24.04 / glibc 2.39 or compatible newer environment. Install system
  dependencies with `sudo apt-get install libcurl4t64 libstdc++6 ca-certificates`.
  Swift and Foundation are linked statically; **no shared Swift runtime is needed**.
  Each archive is smoke-tested in plain Ubuntu without Swift. Dependency reports
  (`.dependencies.txt`) accompany releases. Alpine/musl and older glibc are unsupported.

The [Static Linux SDK](https://www.swift.org/documentation/articles/static-linux-getting-started.html)
would also remove glibc/system-library dependencies, but requires musl compatibility
changes in the shared code. These builds use `--static-swift-stdlib` instead.
Metadata and missions remain embedded; no checkout or resource bundles are needed.
Agent sessions still require Git where applicable, a configured coding harness or
Ollama, and project verification tools. PR delivery needs `gh`.

## Automation

After tests pass and release authorization is given, push an unprefixed tag matching
`Sources/swift-agent/agent.json` exactly. The shared SwiftAgent workflow builds all four
native targets using the latest Swift toolchain available to the macOS setup action and
the Swift 6.4 Linux container, extracts archives outside the checkout, checks
identity/version/help, embedded missions, basic CLI operation, and dependencies.
Full integration tests remain in the regular test workflow.

All builds must pass before archives, individual checksums, `SHA256SUMS`, and
dependency reports are uploaded to a draft release and that draft is published.
Upload failures leave an unpublished draft; existing published releases are refused.
Do not publish the release separately first. **Run workflow** tests branches or
tags using Actions artifacts only, without publishing. Intel results require CI.

`release.yml` calls the local reusable `binary-release.yml`; its generic packaging
script also supports consuming agent products.

## Updates and package managers

For direct downloads, replace the executable with a newer verified archive.
`swift-agent update` remains a source rebuild from `main`, requiring Git and Swift 6.4+;
it does not download binaries or preserve the release version/channel.
Use Homebrew/Mise to upgrade managed installations. The updater rejects known
Homebrew paths, but custom prefixes and Mise paths are not exhaustively detected.

No formula is changed here. Homebrew formulae need architecture-specific URLs and
checksums, `bin.install "swift-agent"`, the macOS minimum or Linux system dependencies,
and a `--version` test. Mise can select the same predictable asset names.
