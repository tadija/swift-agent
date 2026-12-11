# Install SwiftAgent

## Homebrew

Once the corresponding release and formula are available, install precompiled binaries with the [Homebrew tap](https://github.com/tadija/homebrew-tap):

```sh
brew tap tadija/tap
brew install swift-agent
```

If Homebrew requires trust, run `brew trust --formula tadija/tap/swift-agent` and retry.
The `swift-agent` formula installs the `swag` command.
No Swift compiler is needed. Update with `brew update && brew upgrade swift-agent`.

## Download a binary

Precompiled archives are available for macOS ARM64/Intel and Linux ARM64/x86-64.
See [binary installation](Releases.md) for downloads, checksum verification,
and runtime requirements.

## Build from source

Requires Swift 6.1+ and macOS 13+ or Linux:

```sh
git clone https://github.com/tadija/swift-agent.git
./swift-agent/install.sh

"$HOME/.local/bin/swag" --version
```

The script installs to `~/.local/bin`; keep that directory on your `PATH`.
See [source installation and updates](SourceUpdates.md) for custom destinations,
installer settings, and updating an existing installation.
