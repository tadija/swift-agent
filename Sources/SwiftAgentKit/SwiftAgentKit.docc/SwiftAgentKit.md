# ``SwiftAgentKit``

Native Swift workspace automation engine for bounded, verified agent execution.

## Overview

`SwiftAgentKit` provides the core engine, configuration model, workspace isolation,
independent verification, review pipeline, scheduling, and shared CLI used by `swag`
and specialized downstream agent products.

Use `SwiftAgentKit` to:

- Embed bounded, session-based agent runs and multi-stage flows into Swift applications via ``Runner``,
  ``RunRequest``, ``RunSession``, ``FlowRunRequest``, and ``FlowSession``.
- Integrate custom model or CLI executors through ``HarnessAdapter`` and custom
  pull/merge request forges through ``PullRequestProvider``.
- Package standalone single-binary agent products using `AgentProductPlugin`,
  ``AgentDefinition``, and ``TemplateCatalog``.

## Topics

### Essentials

- <doc:GettingStarted>
- <doc:CustomHarnessesAndForges>
- ``AgentDefinition``
- ``Runner``
- ``Workspace``

### Execution & Sessions

- ``RunRequest``
- ``RunSession``
- ``RunResult``
- ``SquashResult``
- ``Flow``
- ``FlowStage``
- ``FlowFinalAction``
- ``Flows``
- ``FlowRunRequest``
- ``FlowSession``
- ``FlowRunResult``
- ``FlowStageResult``
- ``FlowCheckpoint``
- ``FlowStageCheckpoint``
- ``RunStopReason``
- ``ExecutionEvent``
- ``ExecutionContext``
- ``Record``
- ``Check``
- ``ReviewResult``
- ``TokenUsage``

### Configuration & Missions

- ``Configuration``
- ``WorkspaceConfigRisk``
- ``MissionConfiguration``
- ``WorkspaceConfiguration``
- ``IOConfiguration``
- ``TasksConfiguration``
- ``GitConfiguration``
- ``ProvidersConfiguration``
- ``OllamaConfiguration``
- ``OpenAIConfiguration``
- ``AnthropicConfiguration``
- ``GeminiConfiguration``
- ``LimitsConfiguration``
- ``Delivery``
- ``GitAction``
- ``GitForge``
- ``ExecutionMode``
- ``SandboxMode``
- ``Missions``
- ``Mission``
- ``TemplateCatalog``

### Harnesses, Forges & Processes

- ``HarnessAdapter``
- ``Harnesses``
- ``PullRequestProvider``
- ``CommandRunner``
- ``CommandResult``
- ``AgentError``

### Operations, Products & CLI

- ``Scheduler``
- ``LocalSchedule``
- ``ScheduleStatus``
- ``ExecutionWindow``
- ``WorkspaceDiagnostics``
- ``DiagnosticCheckResult``
- ``CleanupReport``
- ``SourceUpdateConfiguration``
- ``SourceUpdater``
- ``AgentProject``
- ``AgentCLI``
- ``CLIHelp``
