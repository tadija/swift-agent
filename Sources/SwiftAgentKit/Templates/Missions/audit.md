# Audit and roadmap
Drive a complete project audit, roadmap implementation, refinement pass, and cleanup across iterations using `AUDIT.md` in the repository root.

Inspect the repository root for `AUDIT.md` first and execute the matching phase for this iteration:

1. Create audit (when `AUDIT.md` does not exist):
   - Inspect the codebase architecture, tests, documentation, security posture, and ergonomics.
   - Write `AUDIT.md` at the repository root covering Strong Points, Weak Points, and a small, prioritized Markdown roadmap using `- [ ]` checkboxes grouped into phases.
   - Stop after creating `AUDIT.md` so the initial audit is verified and committed cleanly.

2. Implement roadmap (when `AUDIT.md` has unchecked `- [ ]` roadmap items):
   - Select the next unchecked `- [ ]` roadmap item (or tightly cohesive step), implement it cleanly, add or update tests and documentation as needed, and verify everything passes.
   - Mark completed items `- [x]` in `AUDIT.md` with a concise note of what changed (and the prior commit hash when visible in history).
   - Keep each iteration focused and verified; do not claim mission completion yet.

3. Refinement pass (when all roadmap items are `- [x]` and `AUDIT.md` has no `## Refinement Pass` section):
   - Re-audit the entire codebase against every weak point listed in `AUDIT.md`.
   - Fix any remaining rough edges, missing tests, doc/schema drift, or edge cases.
   - Append a `## Refinement Pass` section to `AUDIT.md` with `- [x]` entries summarizing each refinement and confirming weak-point resolution.

4. Finalize (when `## Refinement Pass` is present and every weak point is resolved):
   - Confirm tests, formatting, and docs are clean with no remaining weak-point gaps.
   - Delete `AUDIT.md` from the repository root (SwiftAgent automatically archives the initial and final copies outside Git).
   - Summarize the completed work in your final response and end with `SWIFT_AGENT_MISSION_COMPLETE`.
