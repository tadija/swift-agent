# Security model & trust boundaries

SwiftAgent is designed for bounded, verified automation with defense-in-depth guards. Understanding its trust boundaries is essential before running it on untrusted repositories.

## Reporting a vulnerability

If you discover a security vulnerability in SwiftAgent (`SwiftAgentKit`, `swag`, or `AgentProductPlugin`), please report it privately via GitHub Security Advisories ("Report a vulnerability") on the repository or contact the maintainer directly, including affected versions/commits, reproduction steps, and potential impact.

## Trust boundaries

### 1. Workspace configuration trust (`swag.json`)

Repository-local configuration files (`<workspace>/swag.json`, or `<executable>.json` for specialized products) can declare shell commands (`baseline`, `verification`), custom executables (`tools`), extra harness flags (`harnessArgs`), custom provider endpoints/headers (`providers.*.baseURL`, `providers.ollama.host`, `providers.*.headers`), or sandbox settings (`workspace.sandbox`, `workspace.sandboxWritablePaths`, `workspace.sandboxEnv`).

- **Review `<workspace>/swag.json` before running `swag` on an untrusted repository.**
- `swag run` and `swag doctor` automatically warn when a repository-local configuration overrides sensitive settings (`Configuration.workspaceConfigRisks`).
- Use `--no-workspace-config` on `swag run` to ignore `<workspace>/swag.json` completely and run solely with user defaults and CLI flags.
- Set `SWAG_REQUIRE_TRUSTED_WORKSPACE=1` in your shell environment to fail closed whenever a repository-local config overrides sensitive settings unless you explicitly pass `--trust-workspace` or `--no-workspace-config`.

### 2. Sandboxing (`workspace`, `strict`, `container`)

By default (`workspace.sandbox: "off"`), harnesses and checks run with the invoking user's OS permissions inside an isolated Git worktree (or direct directory). Enable opt-in sandboxing for stronger containment:

- `workspace`: OS write confinement (`sandbox-exec` on macOS, `bwrap` with isolated `--tmpfs /tmp` on Linux) for CLI harnesses, checks, and native `run_command`, plus sensitive environment variable scrubbing on checks and `run_command`.
- `strict`: adds a read denylist for common credential locations (`~/.ssh`, `~/.aws`, `~/.gnupg`, `~/.git-credentials`, macOS `~/Library/Keychains`, etc.) and denies network access on checks and native `run_command`. External CLI harnesses retain host environment variables and network access so they can reach their model APIs.
- `container`: runs commands inside Docker, Podman, or Apple `container` (`--cap-drop=ALL`, `--security-opt=no-new-privileges`, `--read-only`, `--tmpfs /tmp`, `--pids-limit 256`, non-root `--user` on Linux, read-only linked `.git` mounts, explicit `workspace.sandboxEnv` forwarding, and `--network none` on checks and native `run_command`).
- `workspace.sandboxWritablePaths` enforces a denylist rejecting `/`, the home root, and sensitive credential directories.

### 3. Network, Git, and patch guards

- **Authenticated HTTP providers**: `openai`, `anthropic`, and `gemini` reject plaintext `http://` for non-loopback hosts when sending API key or credential headers.
- **Git isolation**: Git invocations disable repository hooks (`-c core.hooksPath=/dev/null`), disable terminal prompts (`GIT_TERMINAL_PROMPT=0`), validate ref integrity, and publish atomically.
- **Candidate guards (`PatchGuard`)**: diffs and modified files are checked against protected paths, `.env` files, symlinks/submodules, secret patterns, `maxChangedFiles`, `maxPatchBytes`, and verification-removal heuristics.
- **Temporary files**: per-invocation private `0o700` directories and `0o600` files created with `O_CREAT | O_EXCL | O_NOFOLLOW` avoid umask and symlink races.
- **Source self-updates**: see [Source updates](SourceUpdates.md) for the trust boundary of `swag update` (including pinning a release tag or commit SHA rather than a moving branch).
