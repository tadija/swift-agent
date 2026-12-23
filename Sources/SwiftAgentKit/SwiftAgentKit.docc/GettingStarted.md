# Getting Started with SwiftAgentKit

Run bounded workspace automation from Swift or package a standalone agent executable.

## Embedding the Engine

Create an ``AgentDefinition`` describing your product identity and defaults, build a
``Configuration`` (or load layered user and workspace settings via
``Configuration/load(workspace:agent:userDirectory:includeWorkspaceConfig:requireTrustedWorkspaceConfig:)``), and launch an asynchronous
session with ``Runner/start(_:harnesses:reviewer:onOutput:)``:

```swift
import Foundation
import SwiftAgentKit

let workspaceURL = URL(fileURLWithPath: "/path/to/repo")
let agent = AgentDefinition(
    name: "Docs Agent",
    executableName: "docs-agent",
    mission: "Improve one concrete documentation gap per iteration.",
    delivery: .git,
    gitBranch: "docs-agent/improvements"
)

var config = try Configuration.load(workspace: Workspace(at: workspaceURL), agent: agent)
config.limits.maxIterations = 3
config.workspace.sandbox = .workspace

let runner = Runner(agent: agent)
let session = runner.start(RunRequest(directory: workspaceURL, configuration: config))

Task {
    for await event in session.events {
        print("\(event.type.rawValue) [\(event.phase ?? "-")]")
    }
}

let result = try await session.result.value
print("Stopped: \(result.stopReason.rawValue), records: \(result.records.count)")
```

Call ``RunSession/cancel()`` from another task to cooperatively cancel running
subprocesses and native HTTP turns immediately. For multi-stage flows, launch a
``FlowSession`` with ``Runner/startFlow(_:harnesses:reviewer:onStageStart:onOutput:)``
and cancel it cooperatively via ``FlowSession/cancel()``.

## Packaging a Standalone Product

Add `SwiftAgentKit` and the `AgentProductPlugin` build-tool plugin to an executable
target containing `agent.json`, optional `prompt.md`, and optional `Templates/`
overrides. At build time, `AgentProductPlugin` compiles metadata, mission text,
build identity, and validated templates directly into the binary with zero runtime
resource dependencies.
