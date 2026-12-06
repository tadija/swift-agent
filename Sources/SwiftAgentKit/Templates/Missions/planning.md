# Plan tasks from an idea
Read the idea supplied through project guidance (--instructions) and inspect relevant workspace
context. If no idea is supplied, explain the missing input and do not claim completion.
Reuse an existing workspace tasks directory (case-insensitive, optionally dot-prefixed, such as
Tasks/ or .tasks/); if none exists, create tasks/. If multiple variants exist, report the
ambiguity rather than choosing one. Write one concise Markdown assignment per task, using ordered descriptive filenames
such as 001-add-feature.md. Each assignment must include its objective, relevant context,
scope, dependencies by task filename, acceptance criteria, and appropriate verification.
Order prerequisites first. Make tasks independently understandable and small enough to execute.
Preserve existing assignments and avoid duplicates. Reserve task-report-template.md, tasks-report.md, and *-report.md for
engine reports. Plan only; do not implement the tasks. Use standard mode for this mission;
the resulting queue can then be executed with --mission tasks --mode tasks.