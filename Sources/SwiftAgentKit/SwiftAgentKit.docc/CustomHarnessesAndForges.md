# Custom Harnesses, Forges, and Templates

Extend `SwiftAgentKit` with custom executors, pull request providers, and prompt templates.

## Implementing a Custom Harness

Conform a `Sendable` type to ``HarnessAdapter`` and pass it to
``Runner/execute(_:harnesses:reviewer:onEvent:onHarnessesSelected:onProgress:onOutput:onIteration:)``,
``Runner/start(_:harnesses:reviewer:onOutput:)``, or
``Runner/startFlow(_:harnesses:reviewer:onStageStart:onOutput:)``:

```swift
import Foundation
import SwiftAgentKit

struct MyHarness: HarnessAdapter {
    let name = "my-harness"

    func detect(in directory: URL) async throws {
        // Verify prerequisites before a session starts.
    }

    func run(prompt: String, cwd: URL, timeout: TimeInterval) async throws -> CommandResult {
        // Edit files in `cwd` (isolated worktree or workspace) and return a concise summary.
        return CommandResult(status: 0, output: "Update target files", timedOut: false)
    }
}
```

## Custom Pull/Merge Request Forges

Set ``Runner/pullRequestProvider`` to a ``PullRequestProvider`` implementation to
integrate internal or custom Git forges beyond GitHub (`gh`) and GitLab (`glab`).
The configured provider is preserved across ``Runner/execute(_:harnesses:reviewer:onEvent:onHarnessesSelected:onProgress:onOutput:onIteration:)``,
``Runner/start(_:harnesses:reviewer:onOutput:)``, and
``Runner/startFlow(_:harnesses:reviewer:onStageStart:onOutput:)``.

## Overriding Templates

Construct a ``TemplateCatalog`` with ``TemplateCatalog/init(overrides:)`` to replace
built-in Markdown documents (such as `planner.response`, `reviewer.prompt`, or
`tasks.report`) while preserving compile/init-time validation of placeholder names.
