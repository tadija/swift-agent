# Example mission prompts

These are the seven built-in missions. Select one with `swag run --mission NAME`
and the indicated `--mode`. To customize a prompt, copy its Markdown block into
a separate file and select it with `--prompt PATH`. This page is a collection;
select an individual prompt rather than passing the whole page to `--prompt`.

Custom prompt files do not inherit built-in completion criteria. For a finite
assignment, pass the listed criteria with `--completion-criteria` or set
`mission.completionCriteria` in `swag.json`.

## tasks

Fulfill queued Markdown assignments (tasks).

```sh
swag run --mission tasks --mode tasks
```

```markdown
# Tackle tasks
Use --mode tasks to process the configured task directory. Fulfill the active assignment,
inspect relevant workspace context, and verify its acceptance criteria. Work across attempts
as needed. Explain changes, verification, and any blockers concisely in the final response.
SwiftAgent owns queue transitions and task reports; do not edit them yourself.
```

Completion criteria: None; execution limits apply. Tasks mode uses each assignment’s acceptance criteria.

## planning

Turn an idea into actionable Markdown tasks (standard).

```sh
swag run --mission planning --mode standard
```

```markdown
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
```

Completion criteria: The supplied idea is covered by actionable, ordered Markdown assignments in the workspace tasks directory, with explicit scope, dependencies, acceptance criteria, and verification.

## documentation

Continuously improve project documentation (standard).

```sh
swag run --mission documentation --mode standard
```

```markdown
# Documentation improvement
Inspect the project and improve one useful piece of documentation per iteration.
Check claims against the implementation. Prefer clear examples, accurate setup instructions,
and repairs to misleading or missing documentation. Preserve the project's style.
```

Completion criteria: None; this mission runs until execution limits or repeated empty attempts or failures.

## code-review

Continuously review and fix concrete defects (standard).

```sh
swag run --mission code-review --mode standard
```

```markdown
# Code review
Review the implementation for concrete correctness defects. Select one well-supported issue,
fix it, and verify the behavior with an appropriate regression check. Avoid speculative rewrites.
```

Completion criteria: None; this mission runs until execution limits or repeated empty attempts or failures.

## release-notes

Produce release notes from supplied material (io).

```sh
swag run --mission release-notes --mode io
```

```markdown
# Release notes
Read all supplied input material and produce output/release-notes.md. Group user-visible
changes, explain compatibility and migration requirements, and cite source material.
Do not invent changes or versions. Record ambiguities explicitly.
```

Completion criteria: All input material is accounted for in output/release-notes.md, with user-visible changes, compatibility notes, source references, and explicit unresolved ambiguities.

## translation

Translate supplied documents using input instructions (io).

```sh
swag run --mission translation --mode io
```

```markdown
# Translation
Read input instructions to determine the target language. Translate every supplied document
into output/, preserving filenames, structure, meaning, and technical identifiers. Preserve
existing correct translations. If the target language is unspecified, report the blocker
and do not claim completion.
```

Completion criteria: Every supplied document has a complete, reviewed translation in the explicitly requested target language, preserving structure and technical identifiers.

## data-extraction

Extract structured records from supplied material (io).

```sh
swag run --mission data-extraction --mode io
```

```markdown
# Structured data extraction
Read input material and any supplied schema. Produce output/records.json and output/report.md.
Use the supplied schema, or a simple documented array of records when none is supplied.
Include source references, preserve missing values as null, and report ambiguous data rather
than inventing it. Review all inputs and validate the JSON before claiming completion.
```

Completion criteria: All input sources have been processed, output/records.json is valid JSON conforming to the supplied or documented schema, and output/report.md documents sources, missing values, and ambiguities.
