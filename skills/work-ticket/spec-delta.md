# Spec delta rules for a plain ticket

`work-ticket` reads this file only when the base has `openspec/specs/` and the grounding block has no `spec:` section: a plain ticket in a repository with OpenSpec specs. Nothing here applies to any other ticket.

`{base-ref}` is `origin/{base-branch}` after `git fetch origin {base-branch}` (its own Bash call); with no `origin` remote it is `{base-branch}`. Run each command below as its own Bash call, at the repository root, by the `${CLAUDE_PLUGIN_ROOT}/bin/` path shown (the bare name, such as `ccm-spec-delta`, only when the path form is not found or is denied).

## Spec delta

Runs after the implementation and before Step 6, and not on a fix pass (*Fix pass* below says what a fix pass does). A plain ticket that changes specified behavior carries its own spec delta, archived in the same PR as the code, so the reviewer reads both together and the specs never lag behind the default branch. Work that needs more than one PR is a planned OpenSpec change, not a plain ticket.

First run `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-spec-delta" applies {base-ref}`. When its `applies` is `false`, the base has no `openspec/specs/<cap>/spec.md`: skip the rest of this section, and the handshake carries no `spec_delta:` line.

**A branch that already carries the archive.** A run can resume a branch an earlier run worked on (a redispatch after a park, or a retry). Run `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-spec-delta" record HEAD {base-ref}`. When its `spec_delta` names a folder, the branch already adds this ticket's archive, whichever run archived it: do not write or archive a delta again. Run step 9 below, and keep its `spec_delta`, that folder, for the PR body, the handshake, and the run record. When the code you changed in this run changes specified behavior the archived delta does not cover, or step 9 fails, correct the delta as *Fix pass* below does for a delta that does not match the code. To change the `## Purpose` of a capability that already exists, edit that section of the main spec directly after the archive: `openspec archive` keeps the existing Purpose whatever the delta says, and the scope check accepts a difference confined to the Purpose section. A `delta-not-applied` whose detail says a new capability's delta has no `## Purpose` is one of these corrections: copy the spec's `## Purpose` section into the archived delta the detail names, above `## ADDED Requirements`, leave the spec as it is, commit, and run step 9 again.

**Decide whether specified behavior changed,** after the implementation and before Step 6:

1. Take the capabilities from the `applies` output. For each file the diff changes, search `openspec/specs/` (Grep) for the behavior it touches: routes, response fields, UI text and states, config keys, limits, error messages, and the ticket's own terms. Read each requirement and scenario you find.
2. It changed when a `SHALL` sentence, or a scenario's `WHEN` and `THEN`, held for the base code and is false for the new code, or when the change adds behavior that a user, an API client, an operator, or another system can observe, inside a capability's `## Purpose`, that no requirement states.
3. It did not change for a refactor, tests, docs, dependencies, the build, internal structure, performance with no stated bound, logs no requirement names, or a fix that makes the code do what a requirement already says (the spec was right, and a delta would restate it).
4. When the spec and the base code disagreed and the ticket keeps the code's behavior, write a delta: the spec was the wrong one.
5. Behavior that no capability covers gets no delta, unless the ticket asks for a spec of it (its acceptance criteria name the new capability, or ask for a baseline spec of that area). Then the delta creates the capability: `specs/{cap}/spec.md` with a `## Purpose` and only `## ADDED Requirements`, stating the behavior the code has now. Otherwise name it in the PR body ("no capability covers {area}") and add a follow-up to write a baseline spec for that area. A plain ticket never retires or renames a capability.

**When nothing changed,** run no `openspec` command. The run's `spec_delta` is `none`, and the PR body says why (Step 7).

**When it changed,** write and archive the delta:

1. Run `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-openspec-version"` and read its JSON. On `ok`, continue. On `newer`, continue and print one warning line: `OpenSpec {version} is newer than {tested}; the format rules were checked against {tested}.` On anything else, stop: `reason: openspec {version, or "missing or unreadable"}; a spec delta needs {tested} or a newer 1.x release`.
2. Run `openspec validate --all --strict --no-interactive` on the unchanged `openspec/`. A failure stops: the base already fails, so CI fails on every PR, and the fix is outside the ticket.
3. Run `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-spec-delta" name {TICKET-ID} '{title}' {base-ref}`, with the ticket title in single quotes and any `'` in it replaced by a space, and use its `name` from here on. Exit 1 (the ticket key alone breaks the change-name rule) stops with its `detail`.
4. Write `openspec/changes/{name}/`:
   - `proposal.md`: `# Proposal`, then `## Why` (the ticket identifier and one to three sentences on what changed and why), then `## What Changes` (one bullet per requirement, `- {cap}: MODIFIED "{requirement}"`, or `ADDED` for a new requirement or one of a new capability).
   - `specs/{cap}/spec.md` for each capability whose behavior changed, with any of these sections. `## MODIFIED Requirements`: copy the requirement's whole current block from `openspec/specs/{cap}/spec.md` under its exact `### Requirement:` name, then edit it, since the archive replaces the whole block and drops any scenario you leave out. `## ADDED Requirements`: each with at least one `#### Scenario:` that has a `WHEN` and a `THEN` line. `## REMOVED Requirements`: each with a `**Reason**` and a `**Migration**` line. `## RENAMED Requirements`: `- FROM: ` and `- TO: ` lines, each holding a `### Requirement:` heading in backticks.
   - Nothing else: no `tasks.md`, no `.openspec.yaml`, no `design.md`. US English, no em or en dash, no email address or other personal identifier.
5. Run `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-spec-delta" collision {name} {base-ref}`. Exit 1 means an active change at the base also names one of your requirements for the same capability, and archiving it later would overwrite this fix or fail. Stop with `reason: the spec delta changes requirement {requirement} of {capability}, which active change {change} also changes; a person decides whether to wait for that change or fold this fix into it`.
6. Run `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-spec-delta" check --worktree {name} {base-ref}`. Exit 1: its `findings` name what to correct. A `capability-new` finding means the delta creates a capability and holds something other than ADDED requirements, or none. When the ticket asks for that capability, rewrite its delta as `## Purpose` and `## ADDED Requirements` only; otherwise remove that capability's delta and handle it as in item 5 of the decision above.
7. Run `openspec archive {name} --yes`, with no other flag.
8. Run `openspec validate --all --strict --no-interactive`.
9. Run `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-spec-delta" scope --worktree {TICKET-ID} {base-ref}`. Exit 0: keep its `spec_delta` (the archive folder's path) for the PR body, the handshake, and the run record.

The base passed step 2, so a failure in steps 6 to 9 (exit 1 from a script, or a nonzero exit from `openspec`) is the delta's own. Correct it in the session: restore `openspec/` with two separate Bash calls, `git checkout -- openspec` and then `git clean -fd -- openspec`, rewrite the delta, and repeat from step 4. Make at most two corrections, then stop. On a fix pass, where the archive is already committed, the restore brings the committed archive back, so run `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-spec-delta" reopen {base-ref}` again after it and before rewriting. Any other stop (steps 1 to 3 and 5, a third failure, or exit 3 or 4 from a script: it could not read or run, or was called wrongly) restores `openspec/` the same way, opens no PR, and returns `needs-human` with the reason; when running interactively, tell the user instead. The archive folder carries the local date, as `openspec archive` writes it.

## Fix pass

A fix pass changes nothing under `openspec/` unless a listed item concerns the spec delta:

- An item saying the delta does not match the code, or that the main spec does not match the delta: run `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-spec-delta" reopen {base-ref}`. It moves the archived folder back to `openspec/changes/{name}/` and restores each capability's `spec.md` from the merge base. Edit the delta, then run steps 6 to 9 of *Spec delta*, with the same correction limit.
- An item saying a delta is missing: run the whole *Spec delta* procedure, from the version check.
- An item naming another `scope` rule (`delta-active`, `delta-folders`, and the like): run `reopen` as in the first bullet and then steps 6 to 9. When `reopen` exits 1 (the branch does not add exactly one archive folder), stop with `needs-human` naming the rule: the branch's OpenSpec files need a person.

Either way the handshake carries `spec_delta:` with the new value. Every other fix pass leaves `openspec/` alone and emits no `spec_delta:` line, and the finish step's scope check holds the branch to that.
