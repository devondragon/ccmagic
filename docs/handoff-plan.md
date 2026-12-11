# Session Handoff Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add `/ccmagic:handoff`, `bin/ccm-handoff`, and a SessionStart hook so a session can write `HANDOFF.md`, the user can `/clear`, and the next session picks it up.

**Architecture:** `bin/ccm-handoff` owns every fact with one right answer (paths, git state, exclude entry, archive, staleness) and prints JSON or the file. `skills/handoff/SKILL.md` writes the document from the live conversation and runs pickup on `resume`. `hooks/session-start-handoff.sh` turns `ccm-handoff status` into a short `additionalContext` notice that points Claude at the skill.

**Tech Stack:** bash, jq, git; tests in `tests/run.sh` (plain bash, `gh` stub); shellcheck.

**Spec:** `docs/handoff-design.md`

## Global Constraints

- File name `HANDOFF.md` at the worktree root (`git rev-parse --show-toplevel`), never in a subdirectory.
- Exclude entry `/HANDOFF.md` in `$(git rev-parse --path-format=absolute --git-common-dir)/info/exclude`, appended once, with a leading newline when the file lacks a trailing one (same logic as `bin/ccm-base-sync` lines 141-157).
- Archive directory `$(ccm_state_dir)/handoffs/`; file name `<UTC %Y%m%dT%H%M%SZ>-<branch with / replaced by ->.md`; keep the newest 20.
- A `HANDOFF.md` tracked in the index or in `HEAD` turns the feature off: `prepare` writes nothing, `status` reports `tracked: true`, the hook is silent.
- Hook matcher `startup|clear`, timeout 10. Automatic pickup only when `source` is `clear`, branch matches, and age is under 604800 seconds (7 days). Otherwise mention only.
- Hook notice under 1,500 characters; `next_step` trimmed to 300 characters; control characters stripped from every value taken from the file.
- The hook never exits non-zero and never prints anything when there is nothing to say.
- The hook and skill point Claude at the `ccmagic:handoff` skill with argument `resume`, never at the bare script.
- Skill has no `context: fork` and no `model:` key.
- Scripts must pass `shellcheck -x` at 0.9.0 and run on macOS (BSD tools) and Ubuntu (GNU tools, jq 1.7). Use `>|` for redirects in tests.
- Commit subjects follow `{type}(handoff): description`. No Co-Authored-By or attribution lines.
- Prose in docs and changelog: US English, no em or en dashes.

## Review Focus

- Detached HEAD: `prepare` and `status` report `branch: null` and do not crash; archive name uses `detached`; the hook treats a null current branch as a mismatch (mention only).
- Repository with no commits (unborn `HEAD`): `prepare` returns `head: null`, empty `recent_commits`, and still writes the exclude entry.
- Run from a subdirectory: every subcommand resolves `HANDOFF.md` at the worktree root, not `$PWD`.
- Linked worktree: the exclude entry goes to the common git dir; the archive goes to that worktree's own git dir; a handoff in one worktree is invisible to another.
- Two archives in the same second: the second gets a `-2` suffix before `.md` instead of overwriting the first.

---

### Task 1: `ccm-handoff prepare`

**Files:**
- Create: `bin/ccm-handoff`
- Modify: `tests/run.sh` (new `# ---- ccm-handoff` section before `# ---- private names`; add `handoff` to the prefix list in the `for fn in $(declare -F ...)` regex near the end)

**Interfaces:**
- Produces: `ccm-handoff prepare [--offline]` printing one JSON object with keys `path`, `tracked`, `archived_previous`, `exclude_added`, `branch`, `head`, `head_subject`, `base_branch`, `status` (array), `status_truncated`, `diff_stat`, `recent_commits` (array of `"<short sha> <subject>"`), `ticket_id`, `tracker_hint`, `pr` (`{number, url, state}` or null), `created_at`. Exit 3 with `{"error":"not a git repository"}` outside git; exit 4 on an unknown flag or subcommand.
- Produces (internal, reused by Tasks 2 and 3): shell functions in `bin/ccm-handoff`: `handoff_path` (absolute path), `handoff_tracked` (exit 0 when tracked), `archive_file SRC` (moves SRC into the archive, prints the new path, prunes to 20).

- [ ] **Step 1: Write the failing tests** in `tests/run.sh`, each a function prefixed `handoff_`:
  - `handoff_prepare_fields`: run `$BIN/ccm-handoff prepare --offline` on a branch `feature/ENG-1-x` with one commit and one modified file; `check` that `path` ends in `/HANDOFF.md` and equals `$T/repo/HANDOFF.md` resolved with `pwd -P`; `tracked` is `false`; `branch` is `feature/ENG-1-x`; `ticket_id` is `ENG-1`; `status | length` is 1; `recent_commits | length` is at most 5; `created_at` matches `^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9:]{8}Z$`.
  - `handoff_prepare_exclude_once`: run `prepare` twice; `grep -cxF /HANDOFF.md .git/info/exclude` is 1; `exclude_added` is `true` then `false`.
  - `handoff_prepare_exclude_no_trailing_newline`: `printf 'foo'` into `.git/info/exclude` first; after `prepare`, the file's lines are exactly `foo` and `/HANDOFF.md`.
  - `handoff_prepare_archives_previous`: create an untracked `HANDOFF.md` with frontmatter `branch: main`; after `prepare`, `HANDOFF.md` is gone, `archived_previous` is a path under `.git/ccmagic/handoffs/` that exists and holds the old content.
  - `handoff_prepare_tracked`: commit a `HANDOFF.md`; `prepare` reports `tracked: true`, `exclude_added: false`, and `.git/info/exclude` does not contain `/HANDOFF.md`; the committed file is unchanged.
  - `handoff_prepare_detached`: `git checkout -q --detach`; `branch` is `null`, RC 0.
  - `handoff_prepare_unborn`: in a fresh `git init` with no commits, `head` is `null`, `recent_commits` is `[]`, RC 0.
  - `handoff_prepare_subdir`: run from `mkdir -p a/b && cd a/b`; `path` is the repo root's `HANDOFF.md`.
  - `handoff_prepare_worktree`: `git worktree add -q ../wt -b wt`; run `prepare` in `../wt`; exclude entry is in the main `.git/info/exclude`; `path` is under `../wt`.
  - `handoff_prepare_pr`: with `pr_open` fixtures and no `--offline`, `pr.number` is 7 and `pr.url` ends in `/pull/7`.
  - `handoff_not_git`: run in a non-git temp dir; RC 3 and `.error` is `not a git repository`.

- [ ] **Step 2: Run them to verify they fail**

Run: `bash tests/run.sh handoff_prepare`
Expected: every `handoff_prepare_*` reports `FAIL` (script missing).

- [ ] **Step 3: Implement `bin/ccm-handoff`** with the header comment, usage on `-h`, `set -euo pipefail`, sourcing `ccm-lib.sh`, and the `prepare` subcommand. Ticket, tracker hint, base branch, and PR come from one call to `"$(dirname "${BASH_SOURCE[0]}")/ccm-context"` (with `--offline` passed through); on its failure those fields are null. Archive a pre-existing untracked `HANDOFF.md` with `archive_file` before reporting. Archive names use the file's own frontmatter `branch` (via `ccm_frontmatter_json`), falling back to the current branch, then `detached`; on a name clash append `-2`, `-3`, and so on. `chmod +x`.

- [ ] **Step 4: Run the tests and shellcheck**

Run: `bash tests/run.sh handoff_prepare && bash tests/run.sh handoff_not_git && shellcheck -x bin/ccm-handoff`
Expected: all `ok`, shellcheck silent.

- [ ] **Step 5: Commit**

```bash
git add bin/ccm-handoff tests/run.sh
git commit -m "feat(handoff): add ccm-handoff prepare"
```

### Task 2: `ccm-handoff status`

**Files:**
- Modify: `bin/ccm-handoff`, `tests/run.sh`

**Interfaces:**
- Consumes: `handoff_path`, `handoff_tracked` from Task 1.
- Produces: `ccm-handoff status` printing `{exists, tracked, path, age_seconds, branch, head, purpose, current_branch, current_head, branch_matches, head_matches, commits_since, next_step}`. Recorded fields come from the file's frontmatter and are null when absent. `age_seconds` is from the file's mtime (portable across GNU and BSD). `commits_since` is `git rev-list --count <recorded>..HEAD` when the recorded head is an ancestor of `HEAD`, else null. `next_step` is the first non-empty line after a line matching `^## Next step`, stopping at the next `^## `, control characters stripped, cut to 300 characters. Makes no network call and writes nothing. When `exists` is false every other field except `path`, `tracked`, `current_branch`, `current_head` is null or false.

- [ ] **Step 1: Write the failing tests**
  - `handoff_status_none`: no file; `exists` false, RC 0.
  - `handoff_status_fresh`: write a handoff with frontmatter `branch: main`, `head: <HEAD sha>`, `purpose: finish it`, and a `## Next step` section whose first line is `Run the tests`; `branch_matches` and `head_matches` true, `commits_since` 0, `next_step` is `Run the tests`, `purpose` is `finish it`, `age_seconds` under 60.
  - `handoff_status_branch_mismatch`: frontmatter `branch: other`; `branch_matches` false.
  - `handoff_status_head_moved`: record HEAD, then make two commits; `head_matches` false, `commits_since` 2.
  - `handoff_status_head_not_ancestor`: frontmatter `head` set to a commit on another branch; `commits_since` null.
  - `handoff_status_no_frontmatter`: file with only `# Notes`; `exists` true, `branch` null, `branch_matches` false, RC 0.
  - `handoff_status_old`: `touch -t 202601010000 HANDOFF.md`; `age_seconds` over 604800.
  - `handoff_status_long_next_step`: a 500-character next-step line; `next_step | length` is 300.
  - `handoff_status_tracked`: committed `HANDOFF.md`; `tracked` true.

- [ ] **Step 2: Run them to verify they fail**

Run: `bash tests/run.sh handoff_status`
Expected: `FAIL` for each (unknown subcommand, exit 4).

- [ ] **Step 3: Implement the `status` subcommand** in `bin/ccm-handoff` per the Interfaces block.

- [ ] **Step 4: Run the tests and shellcheck**

Run: `bash tests/run.sh handoff_ && shellcheck -x bin/ccm-handoff`
Expected: all `ok`.

- [ ] **Step 5: Commit**

```bash
git add bin/ccm-handoff tests/run.sh
git commit -m "feat(handoff): add ccm-handoff status"
```

### Task 3: `ccm-handoff pickup` and `pickup --archived`

**Files:**
- Modify: `bin/ccm-handoff`, `tests/run.sh`

**Interfaces:**
- Consumes: `handoff_path`, `handoff_tracked`, `archive_file` from Task 1.
- Produces: `ccm-handoff pickup` prints the untracked `HANDOFF.md` verbatim, then the line `ccm-handoff: archived to <path>`, and moves it with `archive_file`; with no untracked file it prints `ccm-handoff: no HANDOFF.md to pick up` on stderr and exits 1. `ccm-handoff pickup --archived` prints the newest archive (by file name) whose frontmatter `branch` equals the current branch, verbatim, then `ccm-handoff: from archive <path>`, and moves nothing; with none it prints `ccm-handoff: no archived handoff for this branch` on stderr and exits 1.

- [ ] **Step 1: Write the failing tests**
  - `handoff_pickup_moves`: output starts with the file's first line and ends with `ccm-handoff: archived to `; `HANDOFF.md` is gone; the archive holds the content.
  - `handoff_pickup_none`: RC 1, stderr has `no HANDOFF.md to pick up`.
  - `handoff_pickup_tracked`: committed `HANDOFF.md`; RC 1, the file is still there.
  - `handoff_pickup_prunes`: pre-create 20 archive files with names `20260101T0000NNZ-main.md`; after one pickup the directory holds 20 files and the oldest name is gone.
  - `handoff_pickup_same_second`: two pickups in the same second for the same branch (pre-create the first archive name from the current time) leave two files, one ending `-2.md`.
  - `handoff_pickup_archived`: archives for `main` (older and newer) and for `other`; on `main`, `--archived` prints the newer `main` one and moves nothing.
  - `handoff_pickup_archived_none`: only an `other` archive; RC 1, stderr has `no archived handoff for this branch`.

- [ ] **Step 2: Run them to verify they fail**

Run: `bash tests/run.sh handoff_pickup`
Expected: `FAIL` for each.

- [ ] **Step 3: Implement `pickup` and `pickup --archived`** in `bin/ccm-handoff`.

- [ ] **Step 4: Run the tests and shellcheck**

Run: `bash tests/run.sh handoff_ && shellcheck -x bin/ccm-handoff`
Expected: all `ok`.

- [ ] **Step 5: Commit**

```bash
git add bin/ccm-handoff tests/run.sh
git commit -m "feat(handoff): add ccm-handoff pickup"
```

### Task 4: SessionStart hook

**Files:**
- Create: `hooks/session-start-handoff.sh`
- Modify: `hooks/hooks.json` (add a `SessionStart` entry, matcher `startup|clear`, command `bash "${CLAUDE_PLUGIN_ROOT}/hooks/session-start-handoff.sh"`, timeout 10), `tests/run.sh`

**Interfaces:**
- Consumes: `ccm-handoff status` JSON from Task 2, called as `"$here/../bin/ccm-handoff" status` after `cd` to the input's `cwd`.
- Produces: on stdout either nothing, or `{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"<notice>"}}` built with `jq -n --arg`. Always exit 0.

The notice names the path, age in plain units (minutes, hours, or days), purpose, next step, and a mismatch line when the branch differs or the head moved (with the commit count when known). Automatic pickup wording, used only for `clear` + branch match + age under 604800: tell Claude to invoke the `ccmagic:handoff` skill with `resume` before acting on the user's first message and to continue from the next step unless the user asks for something else. Mention-only wording otherwise: mention the handoff in one line and invoke the skill with `resume` only if the user's first message continues that work or asks to resume.

- [ ] **Step 1: Write the failing tests.** Add a helper `run_session_hook SOURCE` that pipes `{"hook_event_name":"SessionStart","source":SOURCE,"cwd":$PWD}` to `${HOOK_BASH:-bash} "$HOOKS/session-start-handoff.sh"` and captures `OUT` and `RC`. Tests, prefixed `handoff_hook_`:
  - `handoff_hook_silent_no_file`: `clear`; `OUT` empty, RC 0.
  - `handoff_hook_silent_resume_compact`: fresh handoff; `resume` and `compact` both print nothing.
  - `handoff_hook_clear_auto`: fresh handoff on the current branch; `additionalContext` contains `ccmagic:handoff`, `resume`, `before acting on the user's first message`, and the next-step line; does not contain `ccm-handoff pickup`.
  - `handoff_hook_startup_mention`: same handoff, `startup`; contains `only if the user's first message continues that work`; does not contain `before acting on the user's first message`.
  - `handoff_hook_clear_branch_switch`: frontmatter `branch: other`; `clear` gives the mention-only wording and a line naming `other`.
  - `handoff_hook_clear_old`: `touch -t 202601010000`; `clear` gives the mention-only wording and an age in days.
  - `handoff_hook_head_moved`: same branch, two commits since; `clear` keeps the automatic wording and mentions `2 commits`.
  - `handoff_hook_detached`: detached HEAD; `clear` gives mention-only wording.
  - `handoff_hook_tracked_silent`: committed `HANDOFF.md`; `clear` prints nothing.
  - `handoff_hook_hostile`: frontmatter `purpose: "a \"quoted\" value"` plus an ESC byte, next-step line of 2,000 characters; `OUT` parses with `jq -e .`, `additionalContext | length` is under 1500, no byte below 0x20 other than newline.
  - `handoff_hook_not_git`: `cwd` is a non-git dir; `OUT` empty, RC 0.
  - `handoff_hooks_json_registered`: `jq` over `hooks/hooks.json` finds a `SessionStart` entry with matcher `startup|clear` whose command ends in `session-start-handoff.sh"`.

- [ ] **Step 2: Run them to verify they fail**

Run: `bash tests/run.sh handoff_hook`
Expected: `FAIL` for each.

- [ ] **Step 3: Implement `hooks/session-start-handoff.sh`** following the existing hook layout (`here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)`, `INPUT=$(cat)`, `command -v jq || exit 0`), and register it in `hooks/hooks.json`.

- [ ] **Step 4: Run the full suite and shellcheck**

Run: `bash tests/run.sh && shellcheck -x bin/ccm-* hooks/*.sh tests/run.sh tests/relay-smoke.sh tests/stubs/gh evals/run.sh`
Expected: `N passed, 0 failed`, shellcheck silent. (CI's shellcheck globs already cover the new files.)

- [ ] **Step 5: Commit**

```bash
git add hooks/session-start-handoff.sh hooks/hooks.json tests/run.sh
git commit -m "feat(handoff): announce a pending handoff at session start"
```

### Task 5: `/ccmagic:handoff` skill

**Files:**
- Create: `skills/handoff/SKILL.md`
- Modify: `tests/run.sh`

**Interfaces:**
- Consumes: `ccm-handoff prepare`, `pickup`, `pickup --archived` (Tasks 1 and 3).
- Produces: the skill `ccmagic:handoff` with `argument-hint: [purpose of the next session | resume]`.

Content follows the design's "Document format" and "`skills/handoff/SKILL.md`" sections: the frontmatter keys and the ten sections in order, the writing rules (verbatim values, paths over pasted material, no secrets, under 150 lines, write from the conversation without re-reading files), the tracked-file stop, the closing message (path, next step, run `/clear` then send any message, where an archived previous handoff went), and the `resume` path with the `--archived` fallback and branch/head comparison. Script calls use `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-handoff" <sub>` with the bare-name fallback sentence used by other skills. `allowed-tools`: `Read(*), Write(*), Bash(git:*), Bash(${CLAUDE_PLUGIN_ROOT}/bin/ccm-handoff *), Bash(ccm-handoff *)`.

- [ ] **Step 1: Write the failing test** `skills_handoff_wired` (the `skills_` prefix is already in the runner): the file exists; frontmatter has no `context:` and no `model:` line; `allowed-tools` contains both `Bash(${CLAUDE_PLUGIN_ROOT}/bin/ccm-handoff *)` and `Bash(ccm-handoff *)`; body contains `pickup --archived`, `## Ruled out`, `## Next step`, and `/clear`.

- [ ] **Step 2: Run it to verify it fails**

Run: `bash tests/run.sh skills_handoff`
Expected: `FAIL`.

- [ ] **Step 3: Write `skills/handoff/SKILL.md`.**

- [ ] **Step 4: Run the test**

Run: `bash tests/run.sh skills_`
Expected: all `ok`, including `skills_no_private_names`.

- [ ] **Step 5: Commit**

```bash
git add skills/handoff/SKILL.md tests/run.sh
git commit -m "feat(handoff): add the handoff skill"
```

### Task 6: Documentation, changelog, and version

**Files:**
- Modify: `README.md`, `skills/help/SKILL.md`, `.claude/CLAUDE.md`, `CHANGELOG.md`, `.claude-plugin/plugin.json`, `.claude-plugin/marketplace.json`, `docs/handoff-design.md`

Devon asked that the behaviors be documented clearly. Each item below states behavior a user will meet, in plain words.

- [ ] **Step 1: `README.md`.**
  - Add `/ccmagic:handoff` to the skill list under "Meta" in "What ships in v3".
  - Add a "Handing off to a fresh session" subsection under "Typical workflows" covering: why (compaction loses decisions, dead ends, exact values); the three steps (`/ccmagic:handoff [purpose]`, `/clear`, send any message); where the file lives and that it is kept out of git through `info/exclude`; when the next session loads it automatically (after `/clear`, same branch, under 7 days) and when it only mentions it (new terminal, other branch, older); that pickup moves it to `.git/ccmagic/handoffs/` (20 kept) and `/ccmagic:handoff resume` recovers the newest archived one for the branch; that a repo tracking its own `HANDOFF.md` gets no handoff; that compaction is unchanged and still the fallback.
  - Add the hook to the "Hooks and scripts" hook list and a `ccm-handoff` row to the script table (`prepare`, `status`, `pickup`, `pickup --archived`, one line each on what they print).
- [ ] **Step 2: `skills/help/SKILL.md`.** Add a `/ccmagic:handoff [purpose | resume]` entry with Purpose, When to use, Example, and What it does, in the existing format.
- [ ] **Step 3: `.claude/CLAUDE.md`.** Add `handoff` to the `bin/` helper list in the structure block and `session-start-handoff.sh` to the `hooks/` listing (and SessionStart to the `hooks.json` comment).
- [ ] **Step 4: `CHANGELOG.md`.** Add `## [4.1.0] - 2026-12` above 4.0.0 with an `### Added` section, one bullet per behavior: the skill and its two modes; the document's sections; `ccm-handoff` and its subcommands; the SessionStart hook with its automatic-versus-mention rule (clear, same branch, under 7 days); archive location and the 20-file limit; the `info/exclude` entry; the tracked-file rule; that compaction behavior is unchanged. Add a `### Notes` line that this replaces the v2 `handoff` skill removed in 3.0.0, which ran in a forked subagent that could not see the conversation.
- [ ] **Step 5: Versions.** `plugin.json` and `marketplace.json` `version` to `4.1.0`; marketplace description `27 dev workflow skills` to `28 dev workflow skills`.
- [ ] **Step 6: `docs/handoff-design.md`.** Status to `Approved, implemented in 4.1.0`; change "add them to the CI invocation and the command in `.claude/CLAUDE.md`" to say the existing `bin/ccm-*` and `hooks/*.sh` globs already cover them.
- [ ] **Step 7: Check the docs.** Run: `git diff main -- README.md CHANGELOG.md skills/ docs/handoff-design.md .claude/CLAUDE.md | grep '^+' | grep -n '—\|–'` and confirm no new lines carry an em or en dash in text this task added. Run `bash tests/run.sh` and confirm `0 failed`.
- [ ] **Step 8: Commit**

```bash
git add README.md skills/help/SKILL.md .claude/CLAUDE.md CHANGELOG.md .claude-plugin/plugin.json .claude-plugin/marketplace.json docs/handoff-design.md
git commit -m "docs(handoff): document the handoff workflow and release 4.1.0"
```
