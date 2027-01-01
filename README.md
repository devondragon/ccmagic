<img src="assets/ccmagic-sigil.svg" width="96" height="96" alt="CCMagic sigil">

# ccmagic — dev workflow skills for Claude Code

A focused set of Claude Code skills for the day-to-day dev loop: **tracker-aware ticket lifecycle** (Linear, GitHub Issues, or JIRA), **code review** (adaptive depth, multi-model, ticket-grounded), **debugging**, **design/QA**, and supporting verbs (push, pr, merge, test, validate, research).

> **v3.0.0** — ccmagic was previously a project-management plugin (40 skills for epics/features/tasks/etc.). v3 removes the planning surface in favor of focusing on dev workflow. If you need project planning, use [GSD](https://github.com/devondragon/gsd) or [Superpowers](https://github.com/anthropics/superpowers). See [CHANGELOG.md](./CHANGELOG.md) for the full rationale, what was removed, what replaced it, and the migration path. Short summary at [Migration](#migration-from-v2x) below.

## Quick Start

### Installation

```shell
# Option 1: Marketplace (recommended)
/plugin marketplace add devondragon/ccmagic
/plugin install ccmagic@ccmagic
```

```bash
# Option 2: Direct
git clone https://github.com/devondragon/ccmagic.git ~/ccmagic
claude --plugin-dir ~/ccmagic
```

```bash
# Option 3: Project-local
git clone https://github.com/devondragon/ccmagic.git .claude/plugins/ccmagic
claude --plugin-dir .claude/plugins/ccmagic
```

### First-run setup

```
/ccmagic:init           # Bootstraps conventions.md, branching.md, .claude/ccmagic.local.md
/ccmagic:map-codebase   # Brownfield projects: extracts stack/architecture/conventions
/ccmagic:doctor         # Verify the install is healthy
```

`/ccmagic:init` asks which tracker you want (Linear / GitHub / JIRA / auto) and writes the answer to `.claude/ccmagic.local.md`. See `docs/ccmagic.local.md.example` for all configuration options.

## What ships in v3

28 skills organized by purpose:

### Tracker workflow

| Skill | Purpose |
|---|---|
| `/ccmagic:work-ticket {ID}` | End-to-end: lookup → classify (Quick Fix / Complex / Debug) → branch → implement → review → PR |
| `/ccmagic:review-ticket [ID]` | Code review grounded in the ticket's stated scope and acceptance criteria. Adds explicit in-scope / out-of-scope / missing-from-ticket section |
| `/ccmagic:finish-ticket [--qa]` | Sanity-check PR → merge (or hand off when `merge_owner` names an external gate) → close ticket with summary comment |
| `/ccmagic:auto-ticket [ID]` | **Autonomous** end-to-end driver — runs work → review → pr-feedback (looped) → finish with no human in the loop, and either merges or parks the ticket for a human. See [Autonomous mode](#autonomous-mode) |

All four auto-detect the tracker (Linear MCP → GitHub CLI → Atlassian/JIRA MCP) or honor `tracker:` in `.claude/ccmagic.local.md`.

### Code review & quality

| Skill | Purpose |
|---|---|
| `/ccmagic:review [branch\|full\|PR#] [--quick\|--deep] [--fix]` | Adaptive code review — auto-routes QUICK (inline checklist) vs DEEP (4 core agents + specialists + Codex CLI + MCP + verification). Biased toward depth. Read-only: reports findings and changes nothing unless you pass `--fix`, which edits the working tree only and never commits or pushes. Follows the repository's `REVIEW.md` (read from the merge base) and tags findings on lines the change did not touch as pre-existing, which never fail the review on their own. |
| `/ccmagic:codex-review [branch\|full\|PR#]` | Multi-model cross-review: Codex + Gemini + Claude triage with dimension-focused passes |
| `/ccmagic:pr-feedback [PR#]` | Triage PR review comments, plan fixes for the valid ones |
| `/ccmagic:validate` | Pre-PR validation in parallel: lint, types, tests, build |
| `/ccmagic:test [pattern] [--coverage] [--watch] [--affected]` | Framework auto-detect, smart selection, coverage analysis, failure diagnosis |

### Git workflow

| Skill | Purpose |
|---|---|
| `/ccmagic:push` | Smart commit and push with logical grouping (validated by the conventional-commit hook) |
| `/ccmagic:pr [--draft]` | Create PR with platform detection (gh/glab) and a smart description; on a branch with an open PR, update its description for the commits pushed since it was written |
| `/ccmagic:merge [PR#]` | Safely merge an approved PR (strategy-aware: squash for feature, merge commit for release) |

### Debugging & investigation

| Skill | Purpose |
|---|---|
| `/ccmagic:debug [description] \| resume <slug>` | Systematic debugging with scientific method, parallel investigation, persistent sessions |
| `/ccmagic:analyze-impact [file or name]` | Blast radius / dependency analysis. Three parallel agents trace inbound deps, outbound deps, test coverage |
| `/ccmagic:research <topic>` | Deep iterative research with parallel exploration, source evaluation, confidence scoring |

### Codebase knowledge

| Skill | Purpose |
|---|---|
| `/ccmagic:map-codebase` | Brownfield onboarding — three parallel agents produce STACK / ARCHITECTURE / CONVENTIONS knowledge files |
| `/ccmagic:spec-baseline [--capability <name>] [--check]` | OpenSpec baseline of current behavior: proposes a capability map (you confirm it), extracts behavior with read-only agents, writes `openspec/specs/<capability>/spec.md` and the evidence file `docs/openspec-baseline.md`, checks both, and opens a PR after your review; `--check` reports citations gone stale since the baseline. Writes only under `openspec/` and the evidence file |
| `/ccmagic:propose <idea \| TICKET-ID \| document>` | Break an idea, a ticket, or a document such as a BRD into shippable increments. Reads the repository (on an OpenSpec repo, the current specs and the active changes), asks only what the code cannot answer, one question at a time, and stops for you to approve the split. With OpenSpec, writes each change folder under `openspec/changes/`, runs `openspec validate --strict` and `ccm-openspec-check` (and any checks an extension adds), then opens one PR per change after a second stop; it never merges. Without OpenSpec, drafts tickets a coding agent can build in one session and, after you confirm, creates them in Linear's Backlog with blocking relations. For a document, records which of its requirements each change or ticket covers and lists the ones nothing covers |
| `/ccmagic:spec-polish <change> [--max-rounds N]` | Review an OpenSpec change in rounds before it is planned into tickets. Each round a fresh read-only reviewer reads the change against the repository and lists every problem it finds; you accept or reject each finding and the session applies the accepted ones; `openspec validate --strict` and `ccm-openspec-check` must pass after each round. It stops after two rounds in a row with nothing accepted and commits after a final stop (an extension may add a record of the polish); it never merges. Run it on the proposal branch, before the change reaches the default branch |

### Design & visual QA (require Chrome DevTools MCP)

| Skill | Purpose |
|---|---|
| `/ccmagic:design-explore [description] [--count N]` | Generate distinct design directions, compare in browser, pick a winner before building |
| `/ccmagic:design-qa [URL] [--quick\|--deep\|--diff]` | Visual polish audit, catches AI slop, fixes issues atomically |
| `/ccmagic:browser-qa [URL] [--quick\|--exhaustive]` | Systematic real-browser QA — find bugs, fix them, verify with screenshots |

### Quick utilities

| Skill | Purpose |
|---|---|
| `/ccmagic:quick "[task]"` | Ad-hoc task without ticket overhead |

### Meta

| Skill | Purpose |
|---|---|
| `/ccmagic:init` | Bootstrap project config (conventions.md, branching.md, knowledge/, ccmagic.local.md) |
| `/ccmagic:doctor` | Diagnose setup, tracker availability, hook installation, branch convention |
| `/ccmagic:settings` | Configure tracker, QA workflow, ticket-ID regex |
| `/ccmagic:help [skill-name]` | Skill reference |
| `/ccmagic:handoff [purpose \| resume]` | Write `HANDOFF.md` so a fresh session continues the work after `/clear`, or load one with `resume` |

## Typical workflows

### Working a ticket end-to-end

```
/ccmagic:work-ticket ENG-123     # Linear/JIRA, or use 42 for a GitHub issue
/ccmagic:review-ticket           # Pre-merge: scope drift + code review
/ccmagic:finish-ticket           # Merge (or hand off to merge_owner's gate) + close ticket
```

### Working a ticket fully autonomously

```
/ccmagic:auto-ticket ENG-123     # Runs the whole cycle unattended:
                                 # work → review → pr-feedback (looped) → finish.
                                 # Merges if clean + CI green; otherwise parks the
                                 # ticket for a human with a clear note. Never hangs.
```

See [Autonomous mode](#autonomous-mode) for how it decides between merge and park.

### Quick task (no ticket)

```
/ccmagic:quick "rename FooBar to BarFoo across services"
/ccmagic:push
/ccmagic:pr
```

### Pre-PR check

```
/ccmagic:validate    # Lint, types, tests, build
/ccmagic:review      # Adaptive code review
```

### Handing off to a fresh session

Compaction replaces a long conversation with a summary written when the context is fullest, and it tends to lose the reasons behind decisions, the approaches that already failed, exact values, and which questions are still open. A handoff is the alternative: at a stopping point, have the session write those down, clear the context, and let the next session start from the document.

```
/ccmagic:handoff finish the validation and open the PR   # purpose is optional
/clear
continue                                                  # any message
```

What happens at each step:

- `/ccmagic:handoff` writes `HANDOFF.md` at the root of the current worktree from the conversation, with the branch, commit, uncommitted files, recent commits, ticket, and PR filled in by `ccm-handoff prepare`. The document has fixed sections: goal, current state, decisions and their reasons, approaches ruled out, constraints, open questions, files, verify commands, git and ticket, and one next step. It runs in the main conversation, on the session's model, because the conversation is what it records.
- The file stays out of `git status` and out of commits: the first handoff adds `/HANDOFF.md` to the clone's `.git/info/exclude`, so `git add -A` and `git commit -a` skip it (an explicit `git add -f HANDOFF.md` still adds it). The repository's `.gitignore` is not touched.
- After `/clear`, a SessionStart hook tells the new session the handoff is there. When the handoff was written on the current branch and the file was last modified less than 7 days ago, the session loads it (through `/ccmagic:handoff resume`) before acting on your first message and continues from its next step, unless your message asks for something else.
- In every other case the session only mentions the handoff in one line and loads it if your first message continues that work or asks to resume. That covers a new terminal (`claude` started fresh), a `/clear` after switching branches, a detached HEAD, and a handoff 7 days old or older. Commits made on the same branch since the handoff don't stop the automatic load; the notice says how many there are, or, after a rebase or amend, that the branch no longer contains the handoff's commit.
- Loading a handoff moves it to `.git/ccmagic/handoffs/` (per worktree; the newest 20 are kept), so a later session is not handed it again. Writing a new handoff over one that was never loaded archives the old one first.
- `/ccmagic:handoff resume` loads the handoff by hand, for a session where the hook did not run. When there is no `HANDOFF.md`, it falls back to the newest archived handoff for the current branch, without moving it, so a handoff that was loaded and then lost (another `/clear`, a crash) can be recovered.
- A repository that commits its own `HANDOFF.md` (in any letter case, such as `handoff.md`) gets no handoff: the skill says so and leaves the file alone, and the hook stays silent.
- If an earlier `HANDOFF.md` cannot be moved to the archive (for example, the archive directory is not writable), writing a new handoff stops with an error and loading one fails, and the file is left in place in both cases.

Nothing about compaction changes. `/compact` and auto-compaction work as before, and remain the fallback when a session fills up before you hand off. The design and the reasons behind these rules are in `docs/handoff-design.md`.

### Onboarding ccmagic to a brownfield project

```
/ccmagic:init             # Bootstrap config
/ccmagic:map-codebase     # Populate knowledge files
/ccmagic:doctor           # Verify setup
```

## Autonomous mode

ccmagic's ticket lifecycle can run **fully unattended** — from Claude Code on your laptop, or headless from a Linear-triggered worker (e.g. Cyrus in Docker). `/ccmagic:auto-ticket {ID}` is the orchestrator; the five lifecycle skills it calls (`work-ticket`, `review-ticket`, `pr-feedback`, `finish-ticket`, `push`) each gained an **opt-in, additive** autonomous path.

### The flow

```
auto-ticket {ID}
  → work-ticket      implement, self-review, open PR
  → review-ticket    scope-drift + code review; fix what the PR introduced (finding_policy), re-review
  → pr-feedback loop  apply fixes · reply · note follow-ups · push · validate
                      · wait for CI + bot reviews · recompute "clean"   (× up to max_feedback_passes)
                      · re-review the pushed head when the pass pushed
                      · correct the PR description for what later pushes changed
  → finish-ticket    merge gate: mergeable + CI green + no unaddressed change-requests
  → summary          follow-ups filed or listed; posted to the PR and the ticket
```

The orchestrator is the only part of the run that reads or writes the tracker: it fetches the ticket once and passes its content to every step, and it applies the state changes (In Progress, In Review, Done or the hand-off state), links the PR, and files follow-ups that the steps report in their handshakes. Every follow-up a step reports is either filed or listed in the summary with the reason it wasn't, on every outcome: a parked run files its follow-ups before it posts the parked note, as a merged run does, and every run also files the items an earlier run on the same ticket or PR left unfiled. Items are listed "to file" for a human only under the prompt-relay transport, which has no create API. Each run record entry carries the follow-up's `kind` (`pre-existing`, `out-of-scope`, `decision`, `too-large`, or `feature`, from the kind the step wrote) and `severity` (the review's, or null). When `merge_owner` names an external gate the run files no follow-up at all: each item is recorded with `ticket: null`, the reason `kept by {merge_owner}`, its key, kind, and severity, and listed under "Kept by {merge_owner}" in the summary, and the gate keeps it on its findings list and fixes it in a batch (`skills/auto-ticket/follow-up-record.md`). A filed follow-up holds one finding. A review or pr-feedback item that needs a decision is one line naming the problem, lettered options each with a reason for it and its cost, and a recommendation (`needs a decision: [Medium] src/a.ts:40 {problem}. A: {option} (for: {reason}; against: {cost}). B: {option} (for: {reason}; against: {cost}). Recommended: A. {why}`), the form an external gate can read to show the owner those options and to let its auto-decide answer (contract §11, *Decision follow-ups*). A filed one that needs a decision lists the question and options as `**q1.**`, `- A: ... (for: ...; against: ...)`, and `Recommended: X. <why>`, and goes to the tracker's decision state (Linear `Needs Decision` when the team has it); any other has a `Goal:` line, a `## Change` naming the file, a `## Out of scope` section, and a `## Acceptance criteria` list whose items check only that change: a flaky test's criterion names the test and its file instead of asking for a clean full suite that another known failure can block, and follow-ups filed together may not depend on a file another of them changes. A work step whose criterion only an out-of-scope change could meet fully meets it as far as the ticket's own change can and names the other failures in the PR body, without making the excluded change or parking.

The orchestrator never edits code. When the review returns fixable findings, or local validation fails, it sends them back to the work step's agent (`auto-work`, on opus) as a fix pass: that agent fixes systemic findings as a whole class, checks security fixes against the verifier's inputs, and leaves its changes for the push step to commit and push. Under `finding_policy: fix-now` (the default) the review sends back every defect the PR introduced, not only Critical ones, plus missing tests for code it added and doc or spec errors it introduced; a follow-up is filed only for a pre-existing problem, work outside the ticket's scope, a fix that needs an owner's decision, one too large for the PR, or a feature the ticket does not ask for, and optional suggestions are dropped with a reason in the run record. `finding_policy: limited` fixes only Critical findings and missing acceptance criteria and files the rest. Re-reviews post deltas rather than fresh full reports, and the CI wait is a bounded blocking watch (`gh pr checks --watch`), never a sleep loop. Its own writes to the PR are comments and the description: after the feedback loop, and before a park's note, it compares the commits pushed since the PR description was written with the description, and edits only the lines a commit made false or the changes it did not mention, and adds a line for other tests' failures the work step left out of scope (`skills/pr/refresh-description.md`). After an edit it waits for CI again, since the edit can restart checks; a failed edit is noted in the summary, never a park.

### Merge, or park — never guess, never stall

For solo-dev projects, **auto-merge with no human in the loop is intended**. The safety property is *not* "avoid merging" — it's that when the work is genuinely uncertain or needs a human decision, the run **parks** the ticket instead of guessing or stalling:

- it does **not** merge,
- it moves the ticket to your configured `needs_human_state` (or applies `needs_human_label` if that state doesn't exist — always the case on GitHub Issues),
- it posts a comment on the PR and the ticket saying exactly what it's waiting on, and
- it exits cleanly.

Every autonomous run ends in exactly one of three states: **merged**, **handed-off** (only when `merge_owner` is not `self`), or **parked-needs-human** (with a reason). There is no silent hang.

### Handing off to an external merge gate

A repo whose merges belong to an external gate sets `merge_owner` to that gate's name (any value other than `self`); the gate's extra rules come from an extension (`docs/extensions.md`). The run implements, reviews, and addresses feedback as usual, then `finish-ticket` runs its merge gate as a preflight and hands the open PR off instead of merging, and the orchestrator updates the ticket: on Linear/JIRA it moves the ticket to `merge_handoff_state` (default `Awaiting Merge`); on GitHub Issues, which have no custom states, it applies the `awaiting-merge` label instead and leaves the issue open; under the prompt-relay transport it reports the requested state in the handshake rather than transitioning it directly. Every run summary now ends with a fenced JSON run record that such a gate can parse. The record is at `version: 2`, which names the `repo`, the `pr`, and the PR's `head_sha` beside the `ticket`, and the review report's handshake carries a `head:` line with the commit the review read, so the gate can tie both to the PR head it would merge. A push in the PR-feedback loop (a feedback fix or a validate fix) after the last clean review moves the PR head, so the run re-reviews the pushed head before finishing, within the existing `max_feedback_passes` and `max_review_fix_passes` limits, and parks rather than finish on a stale review. `work-ticket`, `pr-feedback`, and `finish-ticket` run on their own follow the same rule (`skills/work-ticket/review-head.md`): after a push that followed the review (a fix of a finding, a fix for PR feedback, a merge of the base), they review the PR head again and confirm the report is clean and its `head:` equals `gh pr view --json headRefOid` before they finish, merge, or hand off; in autonomous mode a review they cannot bring to the PR head is `needs-human`. When the run can't read `repo` or the PR head, it writes a `version: 1` record instead, with a one-line `fallback_reason` naming the failed command and its first error line, and says so in its final message.

When `merge_owner` names an external gate, red CI that is not the PR's own is handed off too, for a gate that reruns a failed Actions job once and waits while the base branch fails the same check. When the final CI status is `failed`, the review is clean, no thread is open, and validate passed on the PR head, the run asks `ccm-ci-status` with `--attribute` about each counted failed check: a GitHub Actions job whose log this session's token cannot read, or a check the base branch's tip fails too, is not the PR's. When none is, the finish step hands off with CI red (its merge gate, run with `--red-ci-handoff`, checks the same rule again) and the run record carries `"ci": {"status": "failed", "handed_off": true, "checks": [...], "reason": "..."}`, never a failed step status. A failure the session can read and that the base does not share is still the PR's: the feedback passes go on and the run parks at the cap, as before. With `merge_owner: self` nothing changes.

A ticket, on a repository whose base branch has `openspec/specs/<capability>/spec.md`, carries its own spec delta when it changes specified behavior. After implementing, `work-ticket` decides whether a requirement or scenario no longer holds or new observable behavior went unspecified; if so it writes `openspec/changes/<ticket>-<slug>/` (a `proposal.md` and the delta specs), checks it with `ccm-spec-delta`, runs `openspec archive` and strict validation, and commits the archived result with the code, so one PR carries both. It never creates or retires a capability, and parks when an active change already names the same requirement. The PR body gets a `## OpenSpec` section, the handshake a `spec_delta:` line, and the run record a `"spec_delta"` key (`"none"` or the archive folder's path). `review-ticket` reports a missing or wrong delta as a fixable finding, and `finish-ticket` runs `ccm-spec-delta scope` before the merge or hand-off. On a repository without `openspec/specs/` nothing changes.

On such a repository, a run record for a PR that changes anything under `openspec/` always carries `spec_delta`, read from the archive folder the PR head adds against the base (`ccm-spec-delta record`), whichever run made it. A run that resumes a branch whose archive an earlier, parked attempt made still names that folder, so an external gate that reads only the record bound to the current head does not park it as `spec-mismatch` (RD-42).

### Turning it on

`/ccmagic:auto-ticket` always runs autonomously. To make the individual lifecycle skills default to autonomous when invoked directly, set config (or pass `--autonomous` per call):

```yaml
# .claude/ccmagic.local.md
autonomous: true               # default the lifecycle skills to autonomous
needs_human_state: Blocked     # where parked tickets go (falls back to the label below)
needs_human_label: needs-human # applied when the state doesn't exist / on GitHub
# merge_owner: mergebot        # hand off to the external merge gate of that name instead of merging
# merge_handoff_state: Awaiting Merge # tracker state a handed-off ticket moves to
# draft_until_finish: true    # open the PR as a draft; mark it ready only at finish
max_feedback_passes: 3         # cap on the pr-feedback loop before parking
# Other autonomous loop bounds (skill defaults shown — set only to override):
# max_review_fix_passes: 3     # ticket-review fix loop
# finding_policy: fix-now      # limited fixes only Critical findings and missing AC in the PR
# max_validate_attempts: 2     # local /ccmagic:validate fix attempts
# ci_timeout_minutes: 30       # how long to wait for CI before parking on timeout
# ci_poll_interval_seconds: 60 # interval for the gh pr checks --watch CI wait
# visual_checklist: on        # off drops unchecked visual criteria instead of listing them
```

**Config precedence:** each key resolves highest-first — an explicit arg / grounding-block value → the project file `.claude/ccmagic.local.md` → the user file `~/.claude/ccmagic.local.md` → the built-in skill default. Put personal defaults (e.g. a longer `ci_timeout_minutes`) in the user file once and override them per-repo in the project file.

The autonomous signal is checked in priority order: **`--autonomous` arg → `autonomous: true` in the orchestrator's grounding block → `autonomous:` in `ccmagic.local.md` (project, then user)**. Absent all three, every skill runs its unchanged interactive path. Each autonomous sub-skill ends with a machine-readable status handshake (`clean | fixable-findings | needs-human | done`) that the orchestrator parses to decide the next step; the shared contract lives in `skills/auto-ticket/autonomous-contract.md`.

### Per-step subagents and models

By default `auto-ticket` runs each lifecycle step in its own **forked subagent** on a best-fit **model** — strong models where judgment matters, light ones for mechanical steps — which keeps the orchestrator's context lean on long unattended runs and puts the right model on each step:

| Step | Default model |
|---|---|
| work-ticket (and its visual-fix, review-fix, and validate-fix passes) / review-ticket / visual | `opus` |
| pr-feedback / finish-ticket / validate | `sonnet` |
| push | `haiku` |

Each step always runs in its own subagent — override any step's model with `model_<step>` (e.g. `model_pr_feedback: opus`) (the agent file `agents/auto-<step>.md` is the authoritative model source).

### Visual checks with a UI harness

When a ticket's acceptance criteria ask for a screenshot or name a visible UI state, `auto-ticket` checks them against the running app if the repository has a UI harness, `.ccmagic/harness.compose.yml` (see [docs/harness.md](docs/harness.md)). After the PR opens, Step 2b runs the `auto-visual` step: `bin/ccm-harness` brings the app up for the ticket in Docker, seeds it, and takes one screenshot per criterion in a runner container, the step judges each screenshot, and unmet criteria go to a fix pass on the work step, up to three rounds before the run parks. The run summary's Visual check section lists each judgment; under the harness file's `evidence` setting (by default, on a private repository only) the screenshots are pushed to a `ccmagic-evidence/<ticket>` branch and linked from it. Without a harness, or when it cannot start, the criteria go on the summary's UAT checklist and the run continues.

### Headless runners (Cyrus)

`auto-ticket` runs unattended inside headless harnesses like [Cyrus](https://github.com/cyrusagents/cyrus), which assigns a Linear issue, spins up a container with a fresh worktree, and runs the session. Cyrus provides the hosted Linear MCP, so runs go over the **`mcp` transport by default** — the ticket lifecycle reads and writes Linear directly via `mcp__linear__*`. The **prompt-relay transport** is the automatic fallback: for the brief window at session start before Cyrus's non-blocking MCP finishes connecting, and for any harness that injects the ticket into the prompt with no tracker MCP at all.

- **Transport selection is automatic** — by whether the Linear MCP is available, zero config keys.
- **One consolidated summary** (or parked note) reaches the tracker per run; the GitHub/PR half of the cycle is unaffected — `gh` still drives the branch, PR, and merge.

See `docs/cyrus-deployment.md` for the full deployment walkthrough, prerequisites, the build-time patches, and the required prompt template.

## Configuration

ccmagic reads (and `/ccmagic:init` creates) these files in the consuming project:

| File | Purpose |
|---|---|
| `.claude/ccmagic.local.md` | Per-project tracker config (which tracker, URL base, QA workflow, etc.) |
| `context/conventions.md` | Project coding standards — read by review, codex-review, pr-feedback, push, quick |
| `context/branching.md` | Branch strategy — read by pr, merge |
| `REVIEW.md` or `.claude/REVIEW.md` | What matters when reviewing this repository: failure modes, paths to skip, a nit cap, required evidence. Read by review (and so review-ticket and auto-ticket) from the merge base of the change under review. Template: `docs/REVIEW.md.example` |
| `context/knowledge/*.md` | Architecture / stack / conventions knowledge — produced by map-codebase; read by review, codex-review, analyze-impact |

See `docs/ccmagic.local.md.example` for the full config template.

### Extensions

Another plugin can add rules to the ticket skills for one kind of repository: an external merge gate's file rules, a structured block a ticket generator writes, a CI policy kept in its own file. It declares ccmagic as a dependency, ships an `extension.json`, and registers itself when a session starts. A repository turns it on with `extensions: [name]` in `.claude/ccmagic.local.md` on its base branch; an installed extension that a repository does not name does nothing there, and a named one that is not installed is skipped without a notice, so contributors don't need it (one that is installed but broken still stops the run). A machine that must not work without the named extensions, such as an unattended runner, sets `require_extensions: true` in its user-level `~/.claude/ccmagic.local.md`; there a missing one stops work-ticket, review-ticket, and finish-ticket and parks an autonomous run. `docs/extensions.md` describes the manifest, the handler points that `ccm-ext` runs, and the named anchors where the skills read an extension's instructions.

### REVIEW.md

`CLAUDE.md` and `context/conventions.md` say how to write code in a repository; `REVIEW.md` says what matters when reviewing it. `/ccmagic:review` loads `REVIEW.md`, else `.claude/REVIEW.md`, and passes it to every reviewer and verifier. It acts on four sections: `## Failure modes` (what a bad change looks like here; a finding that is one is raised in severity), `## Skip` (globs the reviewer does not read), `## Nit cap` (at most this many Low findings, highest confidence kept), and `## Evidence` (what a finding must show). Any other section is passed through as guidance. Copy `docs/REVIEW.md.example` to start one; this repository's own is `REVIEW.md`.

The review reads the file from the merge base of the change (`git show <merge-base>:REVIEW.md`), not from the checkout. On a PR the checkout is the PR's head, so reading it there would let a PR edit `REVIEW.md` to soften its own review. A change to `REVIEW.md` takes effect for the changes reviewed after it merges, and the report says when the change under review edits it. Without a merge base (no `main`, no git) the checkout's copy is used and the report says so.

Findings on lines the change did not add or modify are tagged pre-existing. They get their own report section, never fail the review or trigger an auto-ticket fix pass on their own (auto-ticket files them as follow-ups, one per systemic group), and the report summary starts with the introduced and pre-existing counts. A pre-existing Critical security finding still blocks, since merging ships it again: the review reports FAIL, and under auto-ticket the review returns `needs-human`, which parks the run with the finding named instead of trying to fix it in the PR.

## Tracker support

| Tracker | Integration | Auto-detection signal |
|---|---|---|
| **Linear** | Linear MCP server | `mcp__*Linear*__get_issue` registered |
| **GitHub Issues** | `gh` CLI | `command -v gh && gh repo view` |
| **JIRA** | Atlassian MCP server | `mcp__*atlassian*__*` registered |

The tracker-aware skills (`work-ticket`, `finish-ticket`, `review-ticket`, `auto-ticket`) auto-detect, or honor a pinned `tracker:` in `.claude/ccmagic.local.md`. Multi-tracker projects are supported — set `tracker: auto` and let each invocation pick.

Linear is reachable over two transports: its MCP server (the default — including inside Cyrus, above), or **prompt-relay**, the automatic fallback for the session-start connect window and for headless harnesses that inject the ticket with no Linear MCP at all — see [Headless runners (Cyrus)](#headless-runners-cyrus).

## Hooks and scripts

Rules that have one right answer are enforced in code, not left to the skill text.

**Scripts** (`bin/`, on the Bash `PATH` while the plugin is enabled; skills call them by path). Each prints JSON and exits non-zero when the answer is "no":

| Script | Answers |
|---|---|
| `ccm-context` | Current branch, ticket ID parsed from it, open PR, worktree or primary checkout, base branch, and the resolved `ccmagic.local.md` config (project over user over defaults). With no project file in the checkout, the project config comes from `origin/{base}`'s copy, and `project_config` says where it was read; `--config-ref REF` reads REF's copy first |
| `ccm-ext` | Which extensions this repository uses (`list`: active, installed but not named, named but not installed), and what their handlers answer at a named point (`run POINT`), merged into one result; exits 3 when a handler fails, or when a named extension is not installed on a machine with `require_extensions: true`. See `docs/extensions.md` |
| `ccm-base-sync` | Is the branch up to date with its base, and if not, bring it there: `sync` merges `origin/{base}` into the branch (a merge, never a rebase or force push), aborting one that conflicts; a branch that already contains the base is `up-to-date` whatever the working tree holds, and uncommitted changes (`dirty`) stop only a merge that is needed, which parks the run; ccmagic's `.ccmagic-ticket.md` handoff file, when a harness hook staged it, is taken out of the index before any reset and excluded in the clone's `info/exclude`; `merge_in_progress` says a merge, or a failed undo of one, is left in the checkout, which parks the run; `begin` and `conclude` start such a merge for a conflict fix pass and commit it once resolved; `push` and `abort`. `/auto-ticket` runs `sync` before it loads config, and again when CI reports the PR conflicting |
| `ccm-ci-status` | Is CI green for this PR: `green`, `no-ci`, `failed`, `pending`, `not-registered`, `conflicting`, `unreadable`. Falls back to the Actions and commit-status APIs when a fine-grained PAT gets HTTP 403 on check runs. `--watch --wait-key K` waits with a deadline that holds across repeated calls. Checks the CI policy an extension sets lists as ignored are advisory: reported in `advisory`, never failing or holding the result. `--attribute` adds, on a `failed` result, whether each counted failure is the PR's: its Actions job log readable or not, and the same check on the base branch's tip |
| `ccm-merge-gate` | May this PR merge: open, mergeable, CI green (or no CI), no reviewer whose latest review requests changes. `can_merge` says whether the signed-in user has write access to the PR's repository. `--red-ci-handoff` (for the hand-off to an external gate only) drops a red-CI blocker when `merge_owner` is not `self` and no failure is attributable to the PR |
| `ccm-pr-threads` | A PR's review threads (grouped, with an `open` flag), reviews, and conversation comments; `--since-id H` marks reviewer comments newer than a high-water mark. A thread is handled when resolved, or when the author's last reply carries a `ccm-pr-reply` disposition marker; a `fixed` marker counts only once its commit is verified on the branch and touches the thread's file |
| `ccm-validate` | Do the project's checks pass: runs `format`, `lint`, `types`, `test`, and `build`, one command each from a `validate_<check>` config key or detected from `package.json`, `Makefile`, Gradle, Maven, `go.mod`, `Cargo.toml`, or `pyproject.toml`, and uses each command's exit code as the verdict (`pass`, `fail`, `nothing-to-run`). `--only` runs a subset and `--list` shows the commands without running them. Each check is bounded by `validate_timeout_seconds` (default 540, at most 7200). For checks longer than one 10-minute Bash call, `--start` runs them in a detached process, or `--start --attached` only prepares the run (writing its state with no result, so a `--wait` never reads an earlier run's) and `--attach RUN` then runs its worker in the foreground for a harness background task to own (a sandbox that ends a call's processes kills a detached run), and `--wait [SECONDS]` (default 480) waits for it by its heartbeat, printing the plain result when it finishes or `status: running` with exit 6 while it goes on; `/ccmagic:validate` prepares with `--start --attached` in an ordinary Bash call and runs `--attach` as a background Bash call when `validate_timeout_seconds` is above 540. A Gradle or Maven build (run through `./gradlew` or `./mvnw` when present) supplies `test` and `build` ahead of `package.json` and the `Makefile`, which still supply `format`, `lint`, and `types`. When the root `package.json` declares dependencies, a package under `dependencies` or `devDependencies` is not in `node_modules` (a bare `node_modules` directory does not count), and a check that will run goes through Node (a `package.json` script, or a command with `npm`, `npx`, `pnpm`, `yarn`, `bun`, `bunx`, or `node` as a command word), the first check is preceded by the install its lockfile calls for (`npm ci`, or `pnpm`, `yarn`, or `bun` when that tool is installed), and `--install` runs only that; with no lockfile, a missing tool, or a failed install, no check runs and the status is `environment`. Node only: no other ecosystem's dependencies are installed. A failed `test` check (not a timed-out one) runs once more before it is reported: only the failed test files, one at a time and without coverage, when the command or its `package.json` script is a plain `vitest` or `jest` call and the run's summary counts exactly the files its `FAIL` lines name, with no unhandled error, coverage threshold, or crashed worker; the whole command otherwise (Gradle, Maven, go, cargo, pytest, compound scripts). In a plain run the rerun gets only the time left of `validate_timeout_seconds`, and is skipped with under 30 seconds left. A rerun that passes reports the check `passed` with `passed_on_rerun: true`. `--ci-confirm` reports whether CI passed on `HEAD` (`ci-green`, `ci-pending` with exit 6, `ci-not-green`, or `not-applicable` when the tree is dirty or `HEAD` is not the pushed PR head), through `ccm-ci-status --watch`, and is not green when a `ci.ignore` check failed or every counted check was skipped, waiting no longer than `validate_timeout_seconds`; `/ccmagic:validate` in autonomous mode uses it when every failed check carries `ci_can_decide: true`: a `test` check that failed or timed out, or a Gradle or Maven `build` |
| `ccm-review-route` | Should `/ccmagic:review` run QUICK or DEEP for a branch range, PR, or pasted diff (`--diff-file -`): applies the Step 0.5 size, risk-path, new-type, and error-flow rules and prints the routing line. Also reports specialists gated by `context/review-stats.json` and updates that file with `--record name=N,...`; autonomous runs add `--local`, which records in the git common directory instead so the working tree stays clean |
| `ccm-review-guide` | `load`: the repository's `REVIEW.md` (or `.claude/REVIEW.md`) read from the merge base of `--base` (default `main`) and HEAD, or from the checkout without one, or `--file -` for a pasted copy, with its `## Failure modes`, `## Skip`, `## Nit cap`, and `## Evidence` sections parsed and `checkout_differs` set when the change edits it. `skip PATH...`: which paths its `## Skip` globs match. `locate LOCATION...`: whether each `file:line` finding is on a line the diff (`--range`, default `main...HEAD`, `--pr N`, or `--diff-file -`) added or modified, or is pre-existing |
| `ccm-post-review` | Posts a `/ccmagic:review-ticket` report to the PR only if it starts with the `# Ticket-Grounded Review: {TICKET-ID}` heading and ends with the fenced `status`/`head`/`reason`/`follow_ups` handshake, with `head` the checkout's full HEAD SHA; otherwise exits 1 listing the problems. Exits 3 without posting when HEAD is unreadable or the post fails |
| `ccm-external-review` | Runs the Codex and Gemini review passes in parallel under `timeout --kill-after=30 300` and reports each pass as `findings`, `empty`, `timed-out`, `auth-failed`, `usage-error` (the CLI refused its command line), `unavailable`, or `failed`, with its output file. Used by `/ccmagic:review` Step 3.5 and `/ccmagic:codex-review` |
| `ccm-doctor` | The `/ccmagic:doctor` checks (project setup, config, plugin hooks and scripts, git, branch, skills, and `ccm-validate --list`) as JSON lines `{level, area, message, fix}`; exits 1 if any line is `FAIL` |
| `ccm-openspec-version` | Is the installed OpenSpec CLI one the format rules were checked on: prints `{version, tested, status}` with status `ok`, `newer` (a later 1.x, usable with a warning), `too-old`, `unsupported`, or `missing`, and exits 0 only for `ok` and `newer`. The tested version lives in this script alone. |
| `ccm-finish-guard` | May an `/auto-ticket` run reach `finish-ticket`: reads the run's step history (the finish grounding block's `steps:` section) on stdin and passes only when the latest validate is `done`, the latest review `clean`, no work-ticket, pr-feedback, or base-sync step ran after that validate, and every base-sync entry is `done` (a base-sync `needs-human` is a park, never a verdict a run goes past); a missing or malformed history fails |
| `ccm-run-usage` | The tokens this `/auto-ticket` run has used so far, per step and model, as one line of JSON for an extension's run record key. `hooks/subagent-stop-usage.sh` totals them from the transcripts each time a step agent stops; prints `[]` when nothing was recorded for this session |
| `ccm-followup-check` | Is a follow-up ticket description in a shape the tracker's intake accepts: reads it on stdin and reports `shape` (`decision` for `**q1.**` questions with lettered `(for: ...; against: ...)` options and a `Recommended: X.` line, otherwise `change`, which needs a `Goal:` line after the opener, a `## Change` that names a file in backticks (a path, a known extension, a dot name, or a name such as `Makefile`; not a dotted symbol), a `## Out of scope` line, and a `## Acceptance criteria` list item; an acceptance criterion that asks for a whole-suite result ("full ... suite", "all unit tests" and the like, with a pass word) names a test file in backticks; with `--carried-over`, a draft in the shape before 3.31.0 passes with an `old-shape` warning, and a whole-suite criterion with no test file only warns) and the rules it breaks, including "Low-priority also" extras and a `Follow-up key:` line that is missing or not last. Used by `/auto-ticket` before it files a follow-up |
| `ccm-baseline-check` | Does an OpenSpec baseline hold up: every spec requirement and scenario has its line in `docs/openspec-baseline.md`, every `path:line` citation resolves, every cited test exists, names are unique and free of characters a ticket generator would rewrite, no em or en dash, and nothing outside `openspec/` and the evidence file changed since the merge base with the default branch; `--stale` adds each citation whose lines a commit after the baseline commit touched. Used by `/ccmagic:spec-baseline` |
| `ccm-spec-delta` | A plain ticket's spec delta: `applies` (does the base have specs), `name` (the change name from the ticket and title, free of collisions), `collision` (requirements an active change also names), `check` (the folder before the archive: only `proposal.md` and existing capabilities' delta specs, names that exist, no dash or email address), `scope` (the branch after the archive, by its file rules, plus a replay of `openspec archive` on the merge base that the main specs must match byte for byte), `reopen` (undo the archive for a fix pass), and `record` (the `spec_delta` a run record carries: the one archive folder a PR head adds against the base, whichever run made it) |
| `ccm-openspec-check` | Do the change folders a `/ccmagic:propose` run wrote meet strict OpenSpec and ccmagic's `tasks.md` format: only the new folders changed, each name is lower-case kebab-case and new (no active change or archive folder of that name), `proposal.md`, `tasks.md`, and `.openspec.yaml` exist with only known keys, `tasks.md` parses with every box empty and at most three sections, a delta for a capability with no spec has `## Purpose`, every MODIFIED, REMOVED, and RENAMED FROM name is in the current spec, and no em or en dash or written email address |
| `ccm-handoff` | The files and facts behind `/ccmagic:handoff`. `prepare`: adds `/HANDOFF.md` to `info/exclude`, archives an earlier handoff that was never loaded (exiting 1 with `{"error": ...}` and leaving it in place when the move fails), and prints the path plus the branch, commit, uncommitted files, recent commits, ticket, and PR; `tracked: true` (and nothing written) when the repository tracks its own `HANDOFF.md`, in any letter case. `status`: for the SessionStart hook, whether a handoff exists, its age (from the file's modification time), and whether its branch and commit still match, without writing anything. `pickup`: prints the handoff and moves it to `.git/ccmagic/handoffs/` (newest 20 kept); `pickup --archived` prints the newest archived handoff for the current branch and moves nothing. `pickup` prints the document rather than JSON, and exits 1 when there is none |
| `ccm-pr-reply` | Reply to a review thread with a disposition (`fixed --commit`, `declined`, `answered`, `deferred --ticket`); appends the marker, refuses an unpushed fix commit, and resolves the thread for `fixed` |

**Hooks** (`hooks/hooks.json`):

- `PreToolUse` guard (`hooks/pre-tool-use-guard.sh`). "Autonomous" means a `ccmagic:auto-*` agent or `autonomous: true`.

  | Rule | Autonomous | Interactive |
  |---|---|---|
  | `gh pr merge` while `ccm-merge-gate` fails | denied (always denied when `merge_owner` is not `self`) | allowed, unless `merge_guard: on`; then denied until the user chooses to merge anyway (`CCMAGIC_MERGE_OVERRIDE=1`) |
  | Force push (`--force`, `-f`, `--force-with-lease`, `+refspec`) | denied | denied to `main`, `master`, `develop`, `release/*`, or the default branch; allowed to other branches |
  | Staging or committing a secret-shaped file (`.env`, private keys, credential files) | denied | denied until the user confirms (`CCMAGIC_ALLOW_SENSITIVE=1`); files under `## Always Include` in `context/commit-preferences.md` pass |
  | Commit subject not in conventional-commit format | denied, with the expected format | allowed; the PostToolUse hook warns |
  | Posting a version 2 run record (`gh pr comment`, `gh pr edit`, `gh pr create`, `gh issue comment`, `gh api`) whose `spec_delta` is missing or differs from the archive folder `ccm-spec-delta record` finds on the PR head, against the PR's base tip from GitHub | denied | denied until the user confirms (`CCMAGIC_ALLOW_SPEC_DELTA=1`); in both modes the check fails open when the base, the head, or the script's answer can't be read |

- `PreToolUse` finish guard (`hooks/pre-tool-use-finish-guard.sh`, on `Agent` and `Task` calls): a call that starts the `ccmagic:auto-finish` step is denied unless `ccm-finish-guard` passes on the `steps:` section of its grounding block, so an `/auto-ticket` run whose latest validate returned `needs-human` can't merge or hand off. The denial tells the orchestrator to park. Every other call passes untouched.
- `SubagentStop` handshake check (`hooks/subagent-stop-handshake.sh`): a `ccmagic:auto-*` step agent whose final message doesn't end with a valid status handshake is sent back once to add it. The send-back message also covers the `SubagentHandback` tool: its message must carry the full report ending with the handshake. Its handshake validation lives in `hooks/lib-handshake.sh`, which `ccm-post-review` shares.
- `SubagentStop` orchestrator check (`hooks/subagent-stop-orchestrator.sh`): the forked `/auto-ticket` orchestrator is sent back once when it ran no step agent at all and still edited files, committed, pushed, opened a PR, or merged itself, and ended without a run summary or the prompt-relay final-message block. It is told to continue from Step 0, or to park when it already merged. Every other subagent passes untouched.
- `SessionStart` handoff notice (`hooks/session-start-handoff.sh`, on `startup` and `clear`): when the worktree has an untracked `HANDOFF.md`, it adds a short notice to the new session (path, age, purpose, next step, and a line when the branch differs or commits were made since) and points it at `/ccmagic:handoff resume`. After `/clear`, on the same branch, with a handoff file modified less than 7 days ago, the session loads it before acting on the first message; otherwise it only mentions it. It prints nothing when there is no handoff, and never blocks or fails a session start.
- `PostToolUse` commit-format check (`hooks/post-tool-use-commit.sh`): warns when a commit subject doesn't match the conventional-commit format in `.claude/CLAUDE.md`. It never rejects, so it's safe on repos with non-conventional history.

Tests: `tests/run.sh` (plain bash, with a `gh` stub fed recorded API output). CI runs it and shellcheck on every PR.

## Migration from v2.x

Removed skills (now better served by GSD or Superpowers):

```
add-backlog, blockers, checkpoint, complete-task, context-load, context-save,
create-features, create-spike, create-tasks, current-feature, current-task,
daily-standup, discuss-feature, handoff, plan, progress, quick-start, resume,
start-spike, start-task, status, sync, verify
```

New skills:

```
work-ticket      (multi-tracker ticket lifecycle)
review-ticket    (code review grounded in ticket scope)
finish-ticket    (sanity-check + merge + close ticket)
```

The `context/` directory shape has changed:
- **Kept:** `context/conventions.md`, `context/branching.md`, `context/knowledge/`
- **Removed:** `context/features/`, `context/tasks/`, `context/epics/`, `context/spikes/`, `context/sessions/`, `context/backlog.md`, `context/working-state.md`

Existing v2.x project directories aren't auto-migrated — they're harmless if left in place but no v3 skill reads them.

## Plugin format

```
ccmagic/
├── .claude-plugin/
│   ├── plugin.json
│   └── marketplace.json
├── skills/
│   └── <name>/SKILL.md
├── agents/
│   └── auto-*.md              # per-step wrapper agents for auto-ticket
├── bin/
│   └── ccm-*                  # deterministic helpers the skills call
├── hooks/
│   ├── hooks.json
│   ├── pre-tool-use-guard.sh
│   ├── pre-tool-use-finish-guard.sh
│   ├── lib-commit.sh
│   ├── subagent-stop-handshake.sh
│   ├── subagent-stop-orchestrator.sh
│   └── post-tool-use-commit.sh
├── tests/
│   └── run.sh                 # tests for bin/ and hooks/
├── docs/
│   └── ccmagic.local.md.example
├── .claude/
│   └── CLAUDE.md           # Conventions + dev notes
├── README.md
├── CHANGELOG.md
└── LICENSE
```

## License

Apache-2.0 — see `LICENSE`.

## Author

Devon Hillard ([@devondragon](https://github.com/devondragon))

[A Black Magic project](https://www.justblackmagic.com/projects)
