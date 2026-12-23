# Workspace configuration

For runtime configuration (distinct from `swag init my-agent` project scaffolding), run `swag init` in the root of your checkout to generate an optional `swag.json` with every property set to its built-in default, or `swag init --preset auto|swift|rust|go|python|node` to pre-populate verification commands and cache directory skips for your stack. It refuses to overwrite an existing file and works before Git initialization. Edit the file for your project, or keep only the settings you need. Run `swag config` to inspect the effective settings.

```sh
swag init
swag init --preset auto
swag config
swag config --prompt
```

`swag config` includes the configured `instructions` string and shows an
application default branch where commit/push delivery applies it. A null `git.branch`
means the current branch, or a generated PR topic branch. `swag config --prompt`
prints the full prompt that the next iteration would send, including the mandatory execution
contract, resolved mission, configured project guidance, and recent outcomes for the configured
target branch. It does not invoke a harness. History changes after each iteration.
Overrides passed to a previous `swag run --instructions` are not saved; this preview
uses the current global and repository configuration.

Automatic settings (such as `executor`, `reviewer`, `mission.name`, `mission.prompt`, `baseline`, `verification`, `workspace.sandboxImage`, `workspace.sandboxMemory`, `workspace.sandboxCPUs`, `workspace.inventorySkips`, `git.branch`, `git.base`, `providers.ollama.model`, `providers.ollama.temperature`, `providers.openai.model`, `providers.openai.temperature`, `providers.anthropic.model`, `providers.anthropic.temperature`, `providers.gemini.model`, `providers.gemini.temperature`, `limits.maxFlowStageIterations`, `limits.maxTokens`, and `limits.maxHistoryRecords`) are written as `null`. For baseline and verification, `null` has the same automatic behavior as omitting the property; `[]` explicitly skips commands. The generated file uses built-in defaults (see [swag-defaults.json](Examples/swag-defaults.json)), independent of global settings, and its explicit values override global settings.

A minimal hand-written configuration also works (`//` and `/* ... */` comments are supported in `swag.json` and user `config.json`; see the [complete example](Examples/swag-complete.json) with every supported setting and custom `tools`):

```json
{
  "verification": ["python3 -m unittest discover -s tests"],
  "instructions": "Prioritize error handling in the importer."
}
```

| Setting | Default or behavior |
| --- | --- |
| `executor` | `null` (automatic discovery: rotates all available harnesses from `codex`, `claude`, `agy`, or falls back to the first available among `pi`, `opencode`, `copilot`, `ollama`), a single harness name (`"codex"`), or an ordered array to rotate (`["codex", "claude"]`). Accepts built-ins (`codex`, `claude`, `pi`, `opencode`, `agy`, `copilot`, `ollama`, `openai`, `anthropic`, `gemini`) or any tool defined in `tools`. Override with `--harness NAME[,NAME...]`. |
| `reviewer` | `null` (disabled), or a single reviewer name selected independently of `executor` (built-in, provider, or `tools` entry); override with `--reviewer NAME`. |
| `instructions` | Additional project preferences for the agent. Override for one run with `--instructions "..."`. |
| `baseline` | Ordered shell commands before the harness. Defaults to the resolved `verification` commands. Set `[]` to skip baseline commands. |
| `verification` | Ordered shell commands to validate the proposed change, including any setup they need. Standard Swift workspaces default to `swift test`. Set `[]` to skip explicitly. |
| `mission.name` | Optional workspace, user, or bundled mission name (`--mission NAME`). |
| `mission.prompt` | `null` falls back to `mission.name` or an embedded mission; the generic executable requires a selected mission. A UTF-8 Markdown path replaces the mission. Override for one run with `--mission PATH`. Configured relative paths use the original repository root (including global config); CLI relative paths use the invocation directory. Explicit missing, unreadable, invalid UTF-8, or whitespace-only files fail. |
| `mission.completion` | Optional completion criteria for finite missions (`--completion TEXT`). |
| `workspace.mode` | `standard` (default) or `io`; override with `--mode`, independently of delivery and `--tasks`. |
| `workspace.delivery` | `local` by default, or an application default. `local` or `git`; override with `--delivery`. |
| `workspace.sandbox` | `off` (default), `workspace` (OS write confinement via `sandbox-exec` on macOS or `bwrap` with isolated `/tmp` on Linux across CLI harnesses, checks, and native `run_command`, plus sensitive environment variable scrubbing on checks and `run_command`), `strict` (adds credential read denylist across all wrapped subprocesses, and network denial on checks and native `run_command`; external CLI harnesses retain host environment variables and network access so they can reach their model APIs), or `container` (hardened Docker/Podman/Apple `container` isolation using `workspace.sandboxImage` with `--cap-drop=ALL`, `--security-opt=no-new-privileges`, `--read-only`, `--tmpfs /tmp`, `--pids-limit 256`, non-root `--user` on Linux, read-only linked `.git` mounts, explicit `workspace.sandboxEnv` forwarding, and `--network none` on checks and native `run_command` while CLI harnesses retain container network access); override with `--sandbox`. |
| `workspace.sandboxImage` | `null`; required when `workspace.sandbox` is `"container"`. Container image name (e.g. `"swift:6.1"`) used to run harnesses and checks. |
| `workspace.sandboxEnv` | `[]`; host environment variable names forwarded into container sandboxes via `-e NAME` (only forwarded when present in the host environment) and preserved when scrubbing sensitive variables on checks and `run_command` in OS sandboxes. |
| `workspace.sandboxWritablePaths` | `[]`; optional extra absolute or `~`-prefixed directories granted write access in `workspace` and `strict` OS sandboxes (for toolchain caches such as `~/.cache/swiftpm` or `~/.cargo`). Rejects `/`, the home root, and credential paths (including `~/.ssh`, `~/.aws`, `~/.gnupg`, `~/.git-credentials`, and macOS `~/Library/Keychains`). |
| `workspace.sandboxMemory` | `null`; optional memory limit for `container` sandboxes passed as `--memory <value>` (e.g. `"4g"`, `"512m"`). |
| `workspace.sandboxCPUs` | `null`; optional CPU limit for `container` sandboxes passed as `--cpus <value>` (positive number, e.g. `"2"` or `"1.5"`). |
| `workspace.protectedPaths` | Additional POSIX glob patterns against repository-relative paths (case-insensitive on macOS, case-sensitive on Linux). `*` can match slashes, e.g. `vendor/*`. Standard mode also applies built-in protections; IO honors explicit globs while allowing arbitrary artifacts. |
| `workspace.inventorySkips` | `null`; optional array of additional filenames or glob patterns to skip during ordinary-directory `inventory` scans (beyond `.git`, `.build`, `.swiftpm`, `node_modules`, and `DerivedData`). |
| `workspace.secretAllowlist` | `[]`; optional array of POSIX path globs (`fnmatch`) or line-level regex patterns exempted from built-in secret scanning. |
| `tasks.enabled` | `false` by default; set `true` or pass `--tasks` to process queued Markdown assignments in `tasks.dir` (orthogonal to `workspace.mode`, so `standard` and `io` both compose with tasks). |
| `tasks.dir` | `tasks`; auto-discovers a case-insensitive, optionally dot-prefixed workspace variant. Other values select an exact relative queue directory with engine-managed `wip/` and `done/`. |
| `tasks.generateReports` | `true` by default. Set `false` to disable per-task and directory report generation and skip report template loading. Existing reports are preserved. |
| `io.inputDir`, `io.outputDir` | `input` and `output`; defaults auto-discover case-insensitive, optionally dot-prefixed variants. Other values select exact paths. Nonoverlapping relative directories without traversal or symlinks. IO and task directory paths reject empty, `.`, `..`, and `.git` components, including repeated or trailing slashes. The IO harness sees conventional `input/` and `output/` regardless of overrides. |
| `git.action` | `commit` (default), `push`, `pr`, or `squash`; override with `--action`. Used by Git delivery (`squash` commits verified attempts on a topic branch and atomically squashes onto `git.base` on mission completion). |
| `git.forge` | `auto` (default), `github` (`gh`), or `gitlab` (`glab`); override with `--forge`. Used by PR/MR delivery. |
| `git.remote` | `origin` (default); Git remote name used for `push` and `pr` delivery (including `git.forge: "auto"` detection and non-`origin` `--repo` selection). |
| `git.branch` | Working branch for local/commit/push, topic branch for PRs. Defaults to the current branch (application defaults may override commit/push); PRs generate a topic branch. Override with `--branch`. |
| `git.base` | Starting revision for a new branch. In PR delivery, the target/base branch, defaulting to the branch from which the session starts. Override with `--base`. |
| `git.identity` | Author and committer for SwiftAgent commits. Default: `Swift Agent <swag@localhost>`. Set `git` to use the configured Git identity, or supply `Name <email>`. Override with `--identity`. |
| `git.includeHarness` | `true` by default; appends the active harness signature (e.g. `[codex]`, `[agy]`) to the end of generated commit subjects. Set `false` to omit it. |
| `providers.ollama.model` | `null`; required when selecting Ollama. Name of an installed model with tool support. Override with `--ollama-model`. |
| `providers.ollama.host` | `http://127.0.0.1:11434`; server base URL. Override with `--ollama-host`. |
| `providers.ollama.maxTurns` | 40 model responses per iteration (1–200). Exhaustion fails the iteration without committing. |
| `providers.ollama.contextLength` | 32768 context tokens per request (4096–1048576). Set according to model support and server memory. |
| `providers.ollama.temperature` | `null` (server default); optional sampling temperature (`0.0`–`2.0`). |
| `providers.openai.model` | `null`; required when selecting `openai`. Override with `--openai-model`. |
| `providers.openai.baseURL` | `https://api.openai.com/v1`; OpenAI-compatible base URL. Override with `--openai-host`. |
| `providers.openai.apiKeyEnv` | `OPENAI_API_KEY`; environment variable holding the API key (optional for loopback servers). Override with `--openai-key-env`. |
| `providers.openai.maxTurns` | 40 model responses per iteration (1–200). |
| `providers.openai.contextLength` | 32768 context tokens per request (4096–1048576). |
| `providers.openai.temperature` | `null` (provider default); optional sampling temperature (`0.0`–`2.0`). |
| `providers.openai.headers` | `{}`; optional map of custom HTTP headers sent with OpenAI requests (e.g. OpenRouter or gateway routing headers). |
| `providers.anthropic.model` | `null`; required when selecting `anthropic`. Override with `--anthropic-model`. |
| `providers.anthropic.baseURL` | `https://api.anthropic.com/v1`; Anthropic Messages API base URL. Override with `--anthropic-host`. |
| `providers.anthropic.apiKeyEnv` | `ANTHROPIC_API_KEY`; environment variable holding the API key (optional for loopback servers). Override with `--anthropic-key-env`. |
| `providers.anthropic.maxTurns` | 40 model responses per iteration (1–200). |
| `providers.anthropic.contextLength` | 65536 context tokens per request (4096–1048576). |
| `providers.anthropic.temperature` | `null` (provider default); optional sampling temperature (`0.0`–`1.0`). |
| `providers.anthropic.headers` | `{}`; optional map of custom HTTP headers sent with Anthropic requests. |
| `providers.gemini.model` | `null`; required when selecting `gemini`. Override with `--gemini-model`. |
| `providers.gemini.baseURL` | `https://generativelanguage.googleapis.com/v1beta`; Gemini API base URL. Override with `--gemini-host`. |
| `providers.gemini.apiKeyEnv` | `GEMINI_API_KEY`; environment variable holding the API key (optional for loopback servers). Override with `--gemini-key-env`. |
| `providers.gemini.maxTurns` | 40 model responses per iteration (1–200). |
| `providers.gemini.contextLength` | 65536 context tokens per request (4096–1048576). |
| `providers.gemini.temperature` | `null` (provider default); optional sampling temperature (`0.0`–`2.0`). |
| `providers.gemini.headers` | `{}`; optional map of custom HTTP headers sent with Gemini requests. |
| `harnessArgs` | `{}`; map of extra CLI arguments appended to built-in CLI harnesses before the prompt argument (e.g. `{"claude": ["--model", "claude-sonnet-4-5"]}`), plus the special `"reviewer"` key applied to the independent reviewer (supports `--model`/`-m` for native HTTP reviewers as well as arbitrary flags for CLI/custom reviewers). |
| `tools` | `{}`; map of named custom CLI commands (e.g. `{"my-agent": ["my-agent", "{prompt}"]}`) usable in `executor` or `reviewer`. Must include `{prompt}`, `{prompt_file}`, or `{stdin}`; use `{cwd}` for the worktree path. Arguments are passed directly without a shell; entries override built-in CLI names if matched. |
| `limits.maxIterations` | 1 attempt per invocation. Override with `--count`. |
| `limits.maxFlowStageIterations` | `null` (use each flow stage's own `maxIterations`; bundled `audit.implement` and `plan-and-build.build` default to 25). Set 1–200 (or pass `--count N` with `--flow`) to override flow stage budgets while keeping `allowIncomplete` stages capped at their configured maximum. |
| `limits.failureLimit`, `limits.saturationLimit` | 3 consecutive failures or 2 consecutive empty attempts. |
| `limits.timeoutSeconds`, `limits.maxChangedFiles` | 1800 seconds per iteration and 12 changed files. |
| `limits.maxPatchBytes` | 100000 bytes maximum Git patch size in standard mode (1000–10000000). |
| `limits.strictVerificationGuard` | `true` by default (checks patch-wide net assertion/test balance and net skip additions across the entire diff so cross-file test moves/refactors that preserve checks are allowed, while net test removals are rejected). Set `false` to disable this heuristic. |
| `limits.maxTokens` | `null`; optional cumulative session token budget (`inputTokens + outputTokens`, positive integer). Stops the session with `token_budget` once reached. |
| `limits.maxHistoryRecords` | `null`; optional automatic history and log retention limit (positive integer) applied after each iteration. |

Global defaults may be set in `$XDG_CONFIG_HOME/swag/config.json` (normally
`~/.config/swag/config.json`). Empty or relative `XDG_CONFIG_HOME` values are ignored,
as with `XDG_DATA_HOME`. Nested configuration objects merge recursively across layers so overriding a single key (such as `git.branch`, `providers.ollama.host`, or adding a tool in `tools`) preserves sibling keys from lower layers. Invalid configuration diagnostics identify the source path;
unknown settings are rejected by name at every nesting level. Precedence is CLI > repository config > user
config > application defaults > SwiftAgent defaults.

### Workspace configuration trust

Because a repository-local `swag.json` can configure shell commands (`baseline`, `verification`),
custom executables (`tools`), extra harness arguments (`harnessArgs`), provider endpoints, auth env
vars, or headers (`providers.*.baseURL`, `providers.*.apiKeyEnv`, `providers.ollama.host`,
`providers.*.headers`), sandbox or patch-guard overrides (`workspace.sandbox`,
`workspace.sandboxImage`, `workspace.sandboxWritablePaths`, `workspace.sandboxEnv`,
`workspace.secretAllowlist`, `limits.strictVerificationGuard`), or remote Git escalations
(`workspace.delivery` / `git.action` to `push` or `pr`), `swag run`,
`swag doctor`, and `swag squash` automatically inspect repository-local settings and warn on stderr (and in
`doctor --format json`) when sensitive overrides are present:

- Pass `--no-workspace-config` to `swag run`, `swag doctor`, or `swag squash` to ignore `<workspace>/swag.json` completely when operating on an untrusted repository.
- Pass `--trust-workspace` to acknowledge a reviewed workspace configuration and silence the warning.
- Set `SWAG_REQUIRE_TRUSTED_WORKSPACE=1` to fail closed on `swag run`, `swag doctor --check`, and `swag squash` whenever a repository-local config overrides sensitive settings unless `--trust-workspace` or `--no-workspace-config` is supplied.

## Delivery and branches

```json
{
  "workspace": {
    "delivery": "git"
  },
  "git": {
    "action": "commit",
    "branch": "develop"
  }
}
```

- `local`: leave verified file changes without staging or committing. Existing
  file edits are included in the isolated candidate, and the real index is untouched.
- Git action `commit`: create local commits on the selected branch, including `main` when
  explicitly selected. Existing branches continue from their own tips.
- Git action `push`: commit and push the branch to `git.remote` (default `origin`), without force.
- Git action `pr`: commit and push a topic branch to `git.remote` (default `origin`), then create or reuse its open pull/merge request.
  Supports GitHub (`gh`) and GitLab (`glab`), selected automatically from the configured `git.remote` URL or explicitly via `git.forge` / `--forge`.
  Requires the corresponding CLI to be authenticated as the desired PR/MR author; Git commit identity is separate.
- Git action `squash`: commit verified iterations on a topic branch (defaulting to a generated branch off `git.base`), then atomically squash the final tree onto `git.base` with a structured commit message when the mission completes (or run `swag squash --branch NAME --base BASE [--identity VALUE]` manually).

```sh
swag run --delivery local
swag run --branch develop --delivery git
swag run --branch develop --delivery git --action push
swag run --delivery git --action pr
swag run --branch docs/fix --base develop --delivery git --action pr
```

Without a branch override, PR delivery generates `<prefix>-change-<id>` once per
session. The prefix is the application's default branch, or its executable name, with
slashes replaced by hyphens. This avoids ref-name collisions with an existing
default branch. The starting branch is the PR base; `--base` overrides it. Explicit `git.branch` config or
`--branch` supplies the exact topic branch. A PR's head and base must differ.

Other modes select the current branch unless configured otherwise. Application
branch defaults apply to commit/push; local delivery uses the current branch unless
user/project config or CLI explicitly selects another. Detached HEAD needs an
explicit branch. A local target without a checkout gets a retained worktree;
its path appears in output and history. Subsequent runs on that branch reuse it.

Commit/push can advance a checked-out branch through a fast-forward, preserving
unrelated staged/unstaged edits and refusing overlapping changes. They never
include existing edits in the generated commit. Local delivery detects concurrent
working-file changes before applying its verified patch. Rejected candidates do
not overwrite the destination checkout.

Push/PR failures keep the local commit and stop the session. Retry with the same
branch and delivery; publication can finish even when the harness finds no new change.
For an automatically generated PR branch, copy its name from output/history.

Reference configurations:

- [Built-in defaults](Examples/swag-defaults.json): every key set to its built-in default (matches `swag init`).
- [Complete example](Examples/swag-complete.json): every key populated with realistic values, including custom `tools`.

Copy either example to `swag.json` in your workspace and trim or adapt it for your project. For tasks mode, add Markdown assignments to `tasks/`.

## Permissive harness permissions

```sh
swag run --harness claude --yolo
```

`--yolo` is a per-run CLI flag. It selects the built-in agent's supported permissive arguments:

| Harness | Arguments used in YOLO mode | Effect |
| --- | --- | --- |
| Codex | `--dangerously-bypass-approvals-and-sandbox` instead of `--ask-for-approval never` and `--sandbox workspace-write` | Disables Codex approval prompts and sandboxing. |
| Claude Code | `--dangerously-skip-permissions` instead of `--permission-mode acceptEdits` | Bypasses Claude permission checks. |
| Pi | Adds `--approve` | Trusts project-local resources for this invocation. Pi already runs tools without per-call approvals. |
| OpenCode | Adds `--auto` | Auto-approves permissions that are not explicitly denied. Explicit denials still apply. |
| Antigravity (`agy`) | `--dangerously-skip-permissions` instead of `--mode accept-edits` | Auto-approves all tool permission requests without prompting. |
| GitHub Copilot (`copilot`) | `--yolo` instead of `--allow-tool write` | Enables all tool, path, and URL permissions without prompting (runs with `--silent`). |
| Ollama | No additional effect | Shell commands are available by default. File tools retain path restrictions. |
| OpenAI | Rejected | Built-in CLI harnesses only; omit `--yolo` for `openai`. |
| Anthropic | Rejected | Built-in CLI harnesses only; omit `--yolo` for `anthropic`. |
| Gemini | Rejected | Built-in CLI harnesses only; omit `--yolo` for `gemini`. |

External CLI mappings are checked against each installed CLI's help output before execution. Older versions missing these flags are rejected. Custom tools must configure their own arguments in `tools`; combining them with `--yolo` is rejected.

This affects the agent process's execution permissions, not SwiftAgent's Git guards, verification commands, or publishing rules. Codex's sandbox is disabled with this flag; a Git worktree does not restrict filesystem or network access. Normal arguments remain the default when the flag is absent. See [Pi's security model](https://github.com/earendil-works/pi/blob/main/packages/coding-agent/docs/security.md) for the distinction between project trust and tool permissions. Other mappings were verified with the installed `codex exec --help`, `claude --help`, `opencode run --help`, and `agy --help`.

## Ollama

Ollama runs through SwiftAgent's own tool-calling agent; Codex and other agent CLIs are
not required. Use the base URL of your server, the same address whose root page
says “Ollama is running,” and an installed model that supports tools:

```sh
swag run --harness ollama --ollama-host http://192.168.1.50:11434 --ollama-model my-coding-model
```

Replace `my-coding-model` with a model installed on your server. To keep the settings:

```json
{
  "executor": "ollama",
  "providers": {
    "ollama": {
      "host": "http://192.168.1.50:11434",
      "model": "my-coding-model",
      "maxTurns": 40,
      "contextLength": 32768
    }
  },
  "verification": ["swift test"]
}
```

Use your project's verification commands. `swag doctor` checks connectivity and
model tool support via `/api/show`; SwiftAgent never pulls a model or starts an Ollama
server. An Ollama CLI installation is not needed on the SwiftAgent machine. The server
must be listening on an address reachable from that machine. See Ollama's
[network configuration](https://docs.ollama.com/faq#how-can-i-expose-ollama-on-my-network)
for server-side setup. Repository content and project guidance are sent to the
configured server, so choose an endpoint you trust.

The agent can list unignored and tracked files (respecting `.gitignore` in Git worktrees), read text in line ranges, search with literal strings, regex, case-insensitivity, and glob file patterns, write files, replace unique text matches, edit inclusive line ranges (`edit_lines`), delete files (`delete_file`), and move/rename files (`move_file`). File tools stay inside the worktree,
reject symlinks and secret paths, and enforce SwiftAgent's protected paths when writing.
File reads/writes are limited to 1 MiB, tool responses to 32 KiB, and each model
response to 16 tool calls. Chat requests stream NDJSON chunks (`/api/chat` with `stream: true`), retry transient HTTP `408`/`429`/`5xx` responses with backoff, record token usage (`inputTokens`, `outputTokens`, `turns`), and automatically compact older oversized tool outputs to stay within `providers.ollama.contextLength`.
Baseline and verification commands still run independently as configured.

Shell commands are available by default through `run_command`, so the agent can
inspect Git diffs and run builds or tests without `--yolo`. Those commands run
with the SwiftAgent process's permissions and can access paths outside the worktree;
SwiftAgent's normal Git and final diff checks still apply. `--yolo` has no additional
effect on Ollama. Runs respect cancellation,
the iteration deadline, and `providers.ollama.maxTurns`; failed or unfinished runs do not
publish partial edits. Each iteration starts a fresh conversation.

Ollama comes last in discovery order and is available for discovery only when
`providers.ollama.model` is configured and the server advertises tool support. Select
`--harness ollama` explicitly to ensure a run uses it. API requests follow the
[Ollama tool-calling protocol](https://docs.ollama.com/capabilities/tool-calling).
Use locally installed models and your server's local-only settings if you need
inference to stay on your own infrastructure; SwiftAgent does not control Ollama's cloud model routing.

## OpenAI-compatible endpoints

Select `--harness openai` to run SwiftAgent's built-in tool-calling loop against any OpenAI-compatible `/chat/completions` server (hosted APIs or local servers such as vLLM, LM Studio, or llama.cpp):

```sh
swag run --mission documentation --harness openai --openai-model gpt-4.1
swag run --mission documentation --harness openai --openai-host http://127.0.0.1:8080/v1 --openai-model local-coder
```

To persist the settings in `swag.json` or `~/.config/swag/config.json`:

```json
{
  "executor": "openai",
  "providers": {
    "openai": {
      "model": "gpt-4.1",
      "baseURL": "https://api.openai.com/v1",
      "apiKeyEnv": "OPENAI_API_KEY",
      "maxTurns": 40,
      "contextLength": 32768
    }
  },
  "verification": ["swift test"]
}
```

The API key is read from the environment variable named by `providers.openai.apiKeyEnv` (never stored in `swag.json`). Loopback endpoints (`127.0.0.1`, `localhost`, `::1`) do not require an API key. `openai` uses the same workspace tools, SSE streaming (`stream: true`), transient `408`/`429`/`5xx` retry/backoff, token usage accounting, message compaction, and turn/context bounds as Ollama, and rejects `--yolo`. `swag harness` reports `openai` availability while keeping auto-discovery opt-in.

## Anthropic Messages API

Select `--harness anthropic` to run SwiftAgent's built-in tool-calling loop directly against the Anthropic `/messages` API (or a compatible local proxy):

```sh
swag run --mission documentation --harness anthropic --anthropic-model claude-sonnet-4-5
swag run --mission documentation --harness anthropic --anthropic-host http://127.0.0.1:8080/v1 --anthropic-model claude-sonnet-4-5
```

To persist the settings in `swag.json` or `~/.config/swag/config.json`:

```json
{
  "executor": "anthropic",
  "providers": {
    "anthropic": {
      "model": "claude-sonnet-4-5",
      "baseURL": "https://api.anthropic.com/v1",
      "apiKeyEnv": "ANTHROPIC_API_KEY",
      "maxTurns": 40,
      "contextLength": 65536
    }
  },
  "verification": ["swift test"]
}
```

The API key is read from the environment variable named by `providers.anthropic.apiKeyEnv` (never stored in `swag.json`) and sent via `x-api-key` with `anthropic-version: 2023-06-01`. Loopback endpoints do not require an API key. `anthropic` shares the same workspace tools, SSE streaming (`stream: true`, live deltas with `--stream`), transient `408`/`429`/`5xx` retry/backoff, token usage accounting (including prompt-cache reads/writes), message compaction, custom `headers`, optional `temperature`, and turn/context bounds as Ollama and OpenAI, and rejects `--yolo`. `swag harness` reports `anthropic` availability while keeping auto-discovery opt-in.

## Gemini API

Select `--harness gemini` to run SwiftAgent's built-in tool-calling loop directly against the Google Gemini `streamGenerateContent` API (or a compatible local proxy):

```sh
swag run --mission documentation --harness gemini --gemini-model gemini-2.5-pro
swag run --mission documentation --harness gemini --gemini-host http://127.0.0.1:8080/v1beta --gemini-model gemini-2.5-flash
```

To persist the settings in `swag.json` or `~/.config/swag/config.json`:

```json
{
  "executor": "gemini",
  "providers": {
    "gemini": {
      "model": "gemini-2.5-pro",
      "baseURL": "https://generativelanguage.googleapis.com/v1beta",
      "apiKeyEnv": "GEMINI_API_KEY",
      "maxTurns": 40,
      "contextLength": 65536
    }
  },
  "verification": ["swift test"]
}
```

The API key is read from the environment variable named by `providers.gemini.apiKeyEnv` (never stored in `swag.json`) and sent via `x-goog-api-key`. Loopback endpoints do not require an API key. `gemini` shares the same workspace tools, SSE streaming (`?alt=sse`, live deltas with `--stream`), transient `408`/`429`/`5xx` retry/backoff, token usage accounting (including `cachedContentTokenCount`), message compaction, custom `headers`, optional `temperature`, and turn/context bounds as the other native providers, and rejects `--yolo`. `swag harness` reports `gemini` availability while keeping auto-discovery opt-in.

## Instructions from the CLI

```sh
swag run --instructions "Focus on error handling; preserve public APIs."
```

The quoted text replaces configured `instructions` for this invocation and applies to every iteration. Use `--instructions ""` to clear configured guidance for a run. No `swag.json` file is required; SwiftAgent's built-in constraints remain in effect.

## Baseline and verification

Skip both phases for one invocation without changing configuration:

```sh
swag run --skip-checks
```

`--skip-checks` takes no value and skips baseline and verification commands for
every iteration in the run, including configured commands and automatic Swift
checks. It also suppresses the warning for unconfigured verification.
To skip only one phase, configure its command array as `[]`.

Commands run in order from the worktree root, in each phase's separate checkout. Include dependency installation or other setup in each phase that needs it; baseline build artifacts are not shared with verification. Command failures are recorded; publishing requires all final verification commands to succeed. Baseline failures are retained for comparison and diagnostics.

For a Swift package, the defaults run `swift test` in both phases. To use a quick baseline and a broader final check:

```json
{
  "baseline": ["swift build"],
  "verification": ["swift test", "swift build -c release"]
}
```

For a Rust project, check compilation first, then run tests and Clippy (requires the Clippy component):

```json
{
  "baseline": ["cargo check --all-targets"],
  "verification": ["cargo test --all-targets", "cargo clippy --all-targets -- -D warnings"]
}
```

For a TypeScript project using npm and a committed `package-lock.json`, install dependencies in both checkouts. This example assumes `typecheck`, `test`, and `build` scripts in `package.json`, with `test` configured to exit after one run:

```json
{
  "baseline": ["npm ci", "npm run typecheck"],
  "verification": ["npm ci", "npm run typecheck", "npm test", "npm run build"]
}
```

Adapt commands to your project's scripts and toolchain. To run identical commands in both phases, configure only `verification`.

Skip baseline commands while keeping final verification:

```json
{
  "baseline": [],
  "verification": ["swift test"]
}
```

Use different commands for each phase by providing both arrays. Omitted `baseline` uses the resolved verification commands. Omitted `verification` uses automatic Swift detection. Otherwise, `run` and `doctor` warn and continue without project commands; configure commands or explicit `[]` to suppress the warning.

To skip both sets of project commands, set `"baseline": []` and `"verification": []`. An empty `verification` array also skips baseline commands when `baseline` is omitted. Explicit empty arrays override automatic detection. Empty strings inside either array are invalid.

Git isolation, protected-path checks, diff validation, and clean-tree integrity checks still run. The harness may run its own tests independently.

## Commit identity

```sh
swag run --identity "Documentation Agent <docs@example.com>"
swag run --identity git
swag squash --branch feature/next --identity "Documentation Agent <docs@example.com>"
swag squash --branch feature/next --identity git
```

Specialized products can declare their built-in default with `gitIdentity` in
build-time `agent.json`, mapped through `AgentDefinition(gitIdentity:)`.
Runtime repository/global configuration and `--identity` (on both `swag run` and
`swag squash`) override that default.

Both author and committer use the selected identity. It applies only when SwiftAgent creates its commit (including squashed commits created by `swag squash`); repository and global Git configuration are unchanged. `git` uses Git's configured author/committer identities and requires a usable Git identity. Inherited `GIT_*` environment variables are filtered by SwiftAgent.

To keep your Git identity for every run and squash, set `"git": {"identity": "git"}` in your repository or global SwiftAgent config. Scheduled runs use these same config files.

## Mission Markdown

The generic executable requires a mission selected by `--mission NAME|PATH`
or runtime configuration. See [missions](Missions.md) for built-in
examples and custom missions.
Specialized agents may supply an embedded mission in their `AgentDefinition`.
Precedence is CLI, repository config, global config, then the definition's mission.
A repository `null` clears a global override. Missing, unreadable, invalid UTF-8,
or blank explicit missions fail before execution. CLI paths resolve from the
invocation directory; configured paths resolve from the original repository root.
The resolved mission stays fixed for the session.

The engine composes its mandatory execution contract, the mission, additional
project instructions, and recent branch history. Overrides cannot remove Git,
protected-path, verification, or commit gates. `swag config --prompt`
previews that composition without invoking a harness.

For persistent documentation work:

```json
{
  "mission": {
    "prompt": "missions/documentation.md"
  },
  "verification": ["swift test"],
  "limits": {
    "maxIterations": 3
  }
}
```

Configure a persistent mission before scheduling; wrappers reload configuration.
Specialized executables derive their config filename, state, branches, identities,
and schedules from their definition. See [creating an agent](API.md).

## IO mode and ordinary directories

Default workspace directories accept any letter case and an optional leading dot,
for example `Input/` and `.OUTPUT/`. An existing variant is reused; absent directories
use `input/` and `output/`. Multiple matching variants are an ambiguity error.
Nondefault `io.inputDir` and `io.outputDir` values select exact paths. The harness still
sees canonical `input/` and `output/`; verification commands use the resolved workspace
paths (for example `test -s .OUTPUT/report.md`).


Set `"workspace": { "mode": "io" }` with either delivery. Input is optional; arbitrary regular
files, binary content, and nested directories are supported. Output is preserved
and refined across iterations. Harness work occurs in a disposable stage; only
output is copied into the candidate workspace. Input modification rejects the
candidate. Symlinks and special files are unsupported in IO trees. IO explicitly stages output artifacts, including files matched by Git ignores. Input need not be
tracked. Standard mode keeps existing conservative code-oriented path/diff rules;
IO permits binary artifacts and arbitrary output names.

In an ordinary directory, `local` with `standard` runs directly. No repository is
created; unsuccessful iterations may leave changes. IO stages input/output before
verification and replaces output only after acceptance. Neither ordinary-directory
path provides comprehensive rollback, conflict detection, or isolation from arbitrary
shell commands. Choose Git for stronger guarantees. Do not edit output concurrently.

Standard workspaces detect Swift packages; otherwise checks default to none.
IO uses configured commands only. Define checks appropriate to your artifacts;
a build system or test suite is not required.

IO checks run in a disposable workspace containing source material and the exact
output proposal at the configured paths, including ignored/untracked input. They
must leave that workspace unchanged; other repository content is not copied there.
Git cannot represent empty directories. Git checkout publication also retains its
normal protections against overlapping user edits or untracked files; commit or
move conflicting files, or choose another branch, before retrying.

## Reusable missions, rotation, and completion

`mission.name` selects a discovered workspace/user mission or a compiled-in Markdown mission. `swag mission list` lists
effective names and origins; `swag mission NAME` prints the Markdown.
Discovery is filesystem-only; see [personal missions](Missions.md#personal-mission-discovery). Set `mode` explicitly: boy-scout, documentation, and
code-review use standard; release-notes, translation, and data-extraction use io.
Library missions do not silently change execution limits, mode, or delivery.

Mission text precedence is configured `mission.prompt` > `mission.name` > embedded definition
mission. Configuration layers remain product defaults < global < workspace < CLI.
`--mission NAME` clears a configured prompt; `--mission PATH` replaces the named
mission including its built-in completion criteria.
`--completion TEXT` overrides runtime `mission.completion`, which explicitly
overrides built-in criteria and can accompany custom or embedded missions.
AgentDefinition also accepts optional completion criteria.
Custom prompts should supply criteria appropriate to their own assignment.

`executor` accepts a single harness name (`"codex"`) or an ordered array (`["codex", "claude"]`)
for rotation. Every selected adapter is validated and detected before execution.
`--harness codex` selects one executor and `--harness codex,claude` sets an ordered rotation.
Empty collections and unknown/unavailable adapters fail.
Duplicate names are permitted and represent repeated slots. Provider (`providers`) and custom tool (`tools`) settings
remain shared configuration; this is not per-harness model routing.

Rotation starts at slot zero for each new session and advances once per attempted
iteration, including failures and no-candidate results. There are no hidden retries.
New invocations, including recovery after interruption or a publication retry, restart
at slot zero. Each iteration reads previously accepted output/branch results. Existing
ordinary standard workspace failure semantics still apply: failed edits may remain.

Finite criteria appear in runtime context. A harness claims completion by ending its
final response with the exact standalone line `SWIFT_AGENT_MISSION_COMPLETE`.
Only missions with criteria honor this marker. Claims pass the same checks and result
acceptance as other iterations, including unchanged completion (no empty commit).
Successful publication precedes `completed`; commit and PR provenance remain in history.
`completed` is successful and stops the session, independently of saturation or limits.
Criteria are natural-language instructions, not a semantic proof: configure verification
commands to mechanically check deliverables. `--skip-checks` retains its existing meaning.

To run a bounded IO assignment with rotation and artifact checks, set `"workspace": { "mode": "io" }`, put source material and any schema in `input/`, configure `"baseline": []` and output `verification` commands, then run `swag run`. Existing failure, saturation, count, timeout, and scheduling bounds still apply
before an objective is fulfilled. To run a custom finite assignment, use
`swag run --mission assignment.md --mode io --completion "Every input document has a reviewed output counterpart" --count 10`.


## Review, events, and tasks

See [workflows](Workflows.md) for `reviewer`, `tools`,
`--format jsonl` (a CLI output option, not runtime configuration), and
`tasks.enabled: true` / `tasks.dir`. Reviewer settings are runtime configuration;
product metadata remains concerned with identity and delivery defaults.

## Workspace, tasks, IO, and Git setting names

Runtime JSON groups workspace rules under `workspace` (`mode`, `delivery`, `sandbox`, `sandboxImage`, `sandboxEnv`, `sandboxWritablePaths`, `sandboxMemory`, `sandboxCPUs`, `protectedPaths`, `inventorySkips`, `secretAllowlist`), task queue settings under `tasks` (`enabled`, `dir`, `generateReports`), IO paths under `io` (`inputDir`, `outputDir`), and Git settings under `git` (`identity`, `remote`, `branch`, `base`, `action`, `forge`, `includeHarness`). CLI equivalents are `--mode`, `--tasks`, `--delivery`, `--sandbox`, `--identity`, `--branch`, `--base`, `--action`, and `--forge`. Configuration Swift properties mirror this structure (`config.workspace.*`, `config.tasks.*`, `config.io.*`, `config.git.*`). Build-time product metadata (`agent.json`) remains flat (`gitIdentity`, `gitBranch`, `gitAction`, `mode`, `tasks`), and history/event `branch` fields are unchanged.
