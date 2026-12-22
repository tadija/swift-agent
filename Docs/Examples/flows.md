# Example flows

These are the two built-in multi-stage flows. Select one with `swag run --flow NAME`
(or export one directly with `swag flow NAME > flows/my-flow.json`). To customize a flow,
copy its JSON block into a separate `.json` file under `flows/` (workspace),
`~/.config/swag/flows/` (user), or any path passed to `swag run --flow PATH`. This page
is a collection; copy an individual JSON object rather than passing the whole page to
`--flow`.

See the [flow JSON Schema](../Schemas/flow.schema.json) for all supported fields.

## audit

Audit the project in `AUDIT.md`, execute the roadmap, refine weak points, clean up, and squash onto the base branch.

```sh
swag run --flow audit --branch feature/next --base main
```

```json
{
  "delivery": "git",
  "name": "audit",
  "onComplete": "squash",
  "stages": [
    {
      "allowIncomplete": true,
      "maxIterations": 1,
      "mission": "audit",
      "mode": "standard",
      "name": "assess"
    },
    {
      "completionCriteria": "Every roadmap item in AUDIT.md is implemented, verified, and marked [x].",
      "maxIterations": 25,
      "name": "implement",
      "prompt": "# Implement audit roadmap\nRead `AUDIT.md` in the repository root and implement its unchecked `- [ ]` roadmap items step by step.\nOn each iteration, pick the next unchecked `- [ ]` item (or tightly cohesive group), implement it cleanly with tests and docs as needed, verify everything passes, and mark completed items `- [x]` in `AUDIT.md` with brief notes.\nOnly once every roadmap item in `AUDIT.md` is checked `- [x]`, end your final response with the standalone line SWIFT_AGENT_MISSION_COMPLETE."
    },
    {
      "allowIncomplete": true,
      "completionCriteria": "All weak points in AUDIT.md have been verified as resolved and recorded under ## Refinement Pass.",
      "maxIterations": 3,
      "name": "refine",
      "prompt": "# Refinement pass and weak-point audit\nPerform a thorough refinement pass across the repository and double-check that every weak point listed in `AUDIT.md` has been resolved.\nFix any remaining rough edges, missing tests, or documentation/schema drift, and append a `## Refinement Pass` section to `AUDIT.md` with `- [x]` items confirming resolution.\nOnce all weak points are verified resolved, end your final response with the standalone line SWIFT_AGENT_MISSION_COMPLETE."
    },
    {
      "completionCriteria": "AUDIT.md has been removed from the repository root and verification passes.",
      "maxIterations": 2,
      "name": "finalize",
      "prompt": "# Confirm audit and clean up\nConfirm that formatting, tests, and documentation are clean and every weak point in `AUDIT.md` is resolved.\nRemove `AUDIT.md` from the repository root (SwiftAgent automatically archives the final copy outside Git before deletion).\nSummarize the finished work concisely and end your final response with the standalone line SWIFT_AGENT_MISSION_COMPLETE."
    }
  ],
  "summary": "Audit project in AUDIT.md, execute roadmap, refine weak points, clean up, and squash"
}
```

## plan-and-build

Turn an idea (`--instructions`) into ordered tasks in `tasks/`, execute the queue, and squash onto the base branch.

```sh
swag run --flow plan-and-build --branch feature/csv --base main --instructions "Add CSV export with tests."
```

```json
{
  "delivery": "git",
  "name": "plan-and-build",
  "onComplete": "squash",
  "stages": [
    {
      "maxIterations": 2,
      "mission": "planning",
      "mode": "standard",
      "name": "plan"
    },
    {
      "maxIterations": 25,
      "mission": "tasks",
      "mode": "tasks",
      "name": "build"
    }
  ],
  "summary": "Turn an idea (--instructions) into ordered tasks, execute the queue, and squash onto base"
}
```
