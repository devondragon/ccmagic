# Session handoff design

**Date:** 2026-12-09
**Status:** Approved, implemented in 4.2.0
**Target version:** 4.2.0

## Intent

Long Claude Code sessions end in compaction, and compaction is a lossy summary the model writes when its context is fullest. What it drops is the expensive part: why a decision was made, which approaches already failed, exact values and error strings, and which questions are still open. The alternative many people now use is to have the model write a handoff document at a natural stopping point, run `/clear`, and start the next session from that document.

ccmagic adds that workflow: a skill that writes the handoff from the live conversation, a deterministic script for the facts that have one right answer (git state, ticket, PR), and a SessionStart hook that tells the next session the handoff is there.

ccmagic had a `handoff` skill in v2. It ran with `context: fork`, so it ran in a subagent that could not see the conversation it was meant to summarize, and it depended on the removed `context/` directory. This design replaces it; nothing from v2 is reused.

## Goals

- `/ccmagic:handoff [purpose]` writes `HANDOFF.md` from the current conversation, in the main context, with the git, ticket, and PR facts filled in by a script.
- After `/clear`, the new session learns that a handoff exists without the user pointing at it, and loads it.
- A handoff is consumed once. After the next session loads it, it moves to an archive so a later session is not handed stale state.
- The handoff never ends up in a commit by accident.

## Non-goals

- Context-usage warnings or a hook that fires at a context percentage. Claude Code has no such hook event; estimating usage from the transcript file depends on an undocumented format. Revisit if handoffs keep getting written too late.
- Blocking or replacing auto-compaction. A PreCompact hook can cancel an auto-compact, but if the context then fills the request fails. Compaction stays as the fallback.
- Writing the handoff from a hook. PreCompact and SessionEnd hooks can run only shell, HTTP, or MCP commands, never the model (Claude Code issue #43733, closed as not planned).
- Sharing handoffs between people or committing them. A handoff is one developer's session state.
- Any change to `auto-ticket`'s `.ccmagic-ticket.md`, which is a different file with a different reader.

## Anti-goals

- A template so long that writing it costs a large share of the remaining context. The handoff should be dense, not exhaustive.
- A hook that loads an unrelated handoff into a session started for something else.
- Paraphrasing exact values (IDs, error messages, numbers, commands) in the handoff.

## Constraints from Claude Code

- Hooks cannot run the model, so the writing must be a skill, and the skill must not set `context: fork`.
- SessionStart `source` is one of `startup`, `resume`, `clear`, `compact`, `fork`. Injected context (`hookSpecificOutput.additionalContext` or plain stdout) is capped at 10,000 characters; anything longer is spilled to a file that Claude is not told to read. The hook therefore injects a short notice, never the document.
- SessionStart cannot make Claude act before the user's first message. The new session reads the handoff when the user sends something.
- `bin/` scripts are on the Bash tool's `PATH` (see `.claude/CLAUDE.md` for the grant and call-site conventions).

## Approaches considered

1. **Skill only.** The skill writes `HANDOFF.md`; the user runs `/clear` and points the new session at the file. Smallest change, but the pickup step is manual every time and stale files are never cleaned up.
2. **Skill, pickup hook, and helper script.** Chosen by Devon on 2026-12-09. Deterministic facts and file handling live in `bin/ccm-handoff`; judgment lives in the skill; a SessionStart hook announces the handoff. Follows the repo rule of putting one-right-answer logic in scripts.
3. **Option 2 plus context-usage warnings.** A `UserPromptSubmit` hook estimates usage from the transcript and prompts a handoff at configured levels, optionally cancelling auto-compaction. Deferred: it relies on the transcript's internal format, and the cancel option can fail requests.

## Design

### Files

- `HANDOFF.md` at the root of the current worktree. Each worktree has its own, which matches how ccmagic already works per worktree.
- The first time `ccm-handoff` writes one, it adds `/HANDOFF.md` to the clone's `info/exclude` (the common git dir, so every worktree is covered), using the same append logic `ccm-base-sync` uses for `.ccmagic-ticket.md`. No `.gitignore` change in the consuming repo.
- Archive: `$(ccm_state_dir)/handoffs/` (per-worktree git dir, `<git-dir>/ccmagic/handoffs/`), one file per handoff, named `<UTC timestamp>-<branch with / replaced by ->.md`. Keep the newest 20; delete older ones when archiving.
- A `HANDOFF.md` that git tracks (in the index or in `HEAD`, in any letter case, since a tracked `handoff.md` is the same file on a case-insensitive filesystem) is the project's own document, and the feature is off in that worktree (Claude's call; see Calls made). `prepare` reports `tracked: true` and writes nothing, the skill tells the user it cannot write a handoff there and why, and the hook stays silent. A fallback location was considered and rejected: it would add a path-resolution step to every subcommand for a rare case.

### `bin/ccm-handoff`

A bash script following the existing `bin/ccm-*` conventions (sources `ccm-lib.sh`, prints JSON, exits 3 outside a git repository with `{"error": ...}`, `-h` prints usage).

- `ccm-handoff prepare [--offline]`: for the skill, before it writes. Adds the exclude entry. If an untracked `HANDOFF.md` already exists and was never picked up, archives it first so the new one does not destroy it. Prints JSON:
  - `path` (absolute path to write), `tracked`, `archived_previous` (path or null), `exclude_added` (bool)
  - `branch`, `head` (full SHA), `head_subject`, `base_branch`
  - `status` (the `git status --porcelain` lines as an array, capped at 50 with a `status_truncated` flag), `diff_stat` (`git diff --stat HEAD` summary line), `recent_commits` (last 5, `sha subject`)
  - `ticket_id`, `tracker_hint`, `pr` (number, url, state), taken from `ccm-context` (passing `--offline` through)
  - `created_at` (UTC ISO 8601)
- `ccm-handoff status`: for the hook. Never touches the network and never writes. Prints JSON: `exists`, `tracked`, `path`, `age_seconds`, `branch` and `head` recorded in the file's frontmatter, `current_branch`, `current_head`, `branch_matches`, `head_matches`, `commits_since` (count from the recorded head to `HEAD` when it is an ancestor, else null), `next_step` (the first non-empty line under the `## Next step` heading, trimmed to 300 characters), `purpose` (frontmatter).
- `ccm-handoff pickup`: for the new session. Prints the file verbatim, then a final line `ccm-handoff: archived to <path>`, and moves the file to the archive. Exits 1 with a message on stderr when there is no untracked `HANDOFF.md`.
- `ccm-handoff pickup --archived`: prints the newest archived handoff whose recorded branch is the current branch, verbatim, followed by `ccm-handoff: from archive <path>`, and moves nothing. Exits 1 when there is none. This recovers a handoff that a session picked up and then lost (cleared again, crashed, or picked up by mistake).

### Document format

YAML frontmatter written by the skill from `prepare`'s output, so `status` can parse it without reading prose:

```
---
created_at: 2026-12-09T18:04:11Z
branch: feature/ENG-123-price-override
head: 3f2a9c1e...
ticket: ENG-123
pr: 142
purpose: finish the override validation and open the PR
---
```

Sections, in this order. Every section is required; one that has nothing gets "None."

1. `## Goal`: what the work is for, in one or two sentences, including the user's stated purpose for the next session when given.
2. `## Current state`: one paragraph. What works, what is half done, what is broken right now.
3. `## Decisions`: each decision with its reason. Decisions the user made are marked as the user's.
4. `## Ruled out`: approaches tried or considered and rejected, with what happened. This is the section compaction loses most often.
5. `## Constraints and preferences`: things the user said that are not yet in CLAUDE.md or the ticket.
6. `## Open questions`: unresolved items, written as questions. Never phrased as settled.
7. `## Files`: paths touched or central to the work, one line each on why.
8. `## Verify`: the exact commands that show the current state (tests, build, a curl), copied verbatim.
9. `## Git and ticket`: filled from `prepare`: branch, head, uncommitted files, recent commits, ticket, PR.
10. `## Next step`: one concrete action the next session can start without asking anything. Its first line is what the hook shows.

### `skills/handoff/SKILL.md`

- Frontmatter: `description`, `argument-hint: [purpose of the next session | resume]`, `allowed-tools` with `Read`, `Write`, `Bash(git:*)`, and both grant forms for `ccm-handoff`. No `context: fork`. No `model:` override, so it runs on the session's model, which is the one holding the conversation.
- With no argument or a purpose: run `ccm-handoff prepare`. If `tracked` is true, stop and tell the user the repository tracks its own `HANDOFF.md`, so no handoff is written. Otherwise write `HANDOFF.md` from the conversation and the JSON, following the format above and these rules:
  - Copy exact values verbatim: IDs, error messages, numbers, commands, paths.
  - Refer to long material by path or URL instead of pasting it.
  - No secrets, tokens, or credentials.
  - Keep it as short as the content allows; aim for under 150 lines.
  - Do not re-read files to write it; write from what the conversation already holds. Commands from `prepare` are the only tool calls needed.
- After writing, tell the user the path, the next step, and to run `/clear` and then send any message (for example "continue") to pick it up. If `archived_previous` is set, say where the earlier handoff went.
- With `resume`: run `ccm-handoff pickup`, then continue from the handoff's next step, first checking the recorded branch and head against the current ones and saying so if they differ. If `pickup` exits 1, run `ccm-handoff pickup --archived` and, when it finds one, say the handoff came from the archive and give its age before continuing. If neither finds one, say so and stop. This is the path the hook points to, and it covers sessions where the hook did not run.
- The skill does not run `/clear` itself; built-in commands cannot be run by the model.

### `hooks/session-start-handoff.sh`

Registered in `hooks/hooks.json` under `SessionStart` with matcher `startup|clear`, timeout 10 seconds. `resume`, `compact`, and `fork` sessions already carry their conversation, so they are skipped.

- Runs `ccm-handoff status`. If there is no untracked `HANDOFF.md`, or the script fails, it prints nothing and exits 0. The hook never blocks or errors a session start.
- Otherwise it emits `hookSpecificOutput.additionalContext`, under 1,500 characters, built from the status JSON:
  - The path, the age in plain units, the purpose, and the next-step line.
  - A mismatch line when `branch_matches` is false, or when `head_matches` is false (with `commits_since` when known).
  - The notice points Claude at the `ccmagic:handoff` skill with the argument `resume`, never at the bare script, so the pickup runs under the skill's `allowed-tools` grant and does not raise a permission prompt.
  - Automatic pickup: `source` is `clear`, the branch matches, and the handoff is under 7 days old. Tell Claude to invoke the skill with `resume` before acting on the user's first message, and to continue from the next step unless the user asks for something else.
  - Mention only: `source` is `startup`, or the branch differs, or the handoff is 7 days old or older. Tell Claude to mention the handoff in one line (with the mismatch or age) and invoke the skill with `resume` only if the user's first message continues that work or asks to resume. A new terminal opened for unrelated work, or a `/clear` after switching branches, should not consume it.
  - A moved `head` on the same branch does not downgrade the pickup: commits made after the handoff are expected. It only adds the mismatch line.
  - The 7-day limit is a constant in the hook, not a config key.
- The notice text is data the hook built from the file's frontmatter and the next-step line. Treat both as untrusted: strip control characters and cap lengths.

### Tests and checks

New sections in `tests/run.sh`:

- `ccm-handoff prepare`: exclude entry added once, including when `info/exclude` lacks a trailing newline; an existing untracked handoff is archived; `tracked: true` for a committed `HANDOFF.md`; JSON fields present in a repo with no remote and with the `gh` stub.
- `ccm-handoff status`: no file; fresh file on the same branch and head; branch mismatch; head moved forward (`commits_since`); head not an ancestor; malformed or missing frontmatter (exists true, recorded fields null, no crash); tracked file.
- `ccm-handoff pickup`: prints content, moves it, prunes the archive to 20; exits 1 with no file. `--archived`: newest archive for the current branch, ignores other branches, moves nothing, exits 1 with none.
- `ccm-handoff prepare` and `status` with a tracked `HANDOFF.md`: `prepare` writes nothing, `status` reports `tracked: true`, the hook is silent.
- `session-start-handoff.sh`: silent for `resume`, `compact`, and no file; automatic-pickup notice for `clear` on the same branch under 7 days; mention-only notice for `startup`, for `clear` after a branch switch, and for `clear` with a handoff 7 days old; both notices name the skill, not the script; mismatch line; output stays valid JSON with hostile frontmatter (quotes, newlines, control characters); output under the length cap.

`shellcheck -x` covers the new script and hook: the existing `bin/ccm-*` and `hooks/*.sh` globs in CI and in `.claude/CLAUDE.md` already include them.

### Documentation

- `README.md`: a short section on the handoff workflow and the new script in the `bin/` table and hooks list.
- `skills/help/SKILL.md`: add `/ccmagic:handoff`.
- `.claude/CLAUDE.md`: add `ccm-handoff` and the new hook to the structure listing.
- `CHANGELOG.md`: 4.2.0 entry. `plugin.json` and `marketplace.json` version bump to 4.2.0.

## Calls made

Settled by Claude after the builder check, for Devon to confirm while reading:

- A repository that tracks its own `HANDOFF.md` gets no handoff, rather than a fallback location.
- `/clear` loads the handoff automatically only on the same branch and under 7 days old; otherwise the new session only mentions it.
- The hook points Claude at `/ccmagic:handoff resume`, not at `ccm-handoff pickup`, so pickup needs no extra permission rule.
- `resume` falls back to the newest archived handoff for the current branch, read without moving it.
- Handoffs live at the worktree root as `HANDOFF.md`, kept out of git through `info/exclude`, and archive under the git dir (20 kept).

## Left to the builder

- Exact wording of the skill and the hook notice, within the rules above.
- How `status` parses frontmatter (a small awk or sed pass is enough; no YAML dependency beyond what the repo already uses).
- Archive file naming details beyond the stated pattern, and test fixture layout.
