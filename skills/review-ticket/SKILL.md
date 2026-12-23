---
name: review-ticket
description: Ticket-grounded code review. Fetches the ticket from Linear, GitHub Issues, or JIRA, then runs /ccmagic:review with the ticket scope as the primary intent source. Adds an explicit Ticket-scope drift section (in-scope / out-of-scope / missing-from-ticket).
user-invocable: true
allowed-tools: Read(*), Bash(git diff:*, git log:*, git status:*, git branch:*, git show:*, git show-ref:*, git rev-parse:*, git merge-base:*, git ls-files:*, gh issue view:*, gh issue comment:*, gh pr view:*, gh pr diff:*, gh pr list:*, gh pr comment:*, gh repo view:*), Bash(${CLAUDE_PLUGIN_ROOT}/bin/ccm-context *), Bash(ccm-context *), Bash(${CLAUDE_PLUGIN_ROOT}/bin/ccm-post-review *), Bash(ccm-post-review *), Bash(${CLAUDE_PLUGIN_ROOT}/bin/ccm-ext *), Bash(ccm-ext *), Bash(${CLAUDE_PLUGIN_ROOT}/bin/ccm-spec-delta *), Bash(ccm-spec-delta *), Glob(*), Grep(*), Agent(*), Task(*), TodoWrite(*), AskUserQuestion(*), Skill(*)
argument-hint: "[TICKET-ID] [--threshold N]"
model: inherit
---

# /review-ticket — Ticket-Grounded Code Review

Runs a full code review with the **ticket as the ground truth for intent**. The reviewer sees not just the diff but the ticket's stated problem, scope, and acceptance criteria — so it can flag both code-quality issues *and* drift from what was actually asked for.

**On invocation, announce:** "I'll resolve your tracker, fetch the ticket, run the scope-drift check against acceptance criteria, then call /ccmagic:review with the ticket context attached. The final report includes a Ticket-scope drift section."

An extension can add rules to this skill at each line marked **Extension point** (`docs/extensions.md`). With no active extension, every such line is a no-op.

**This skill is read-only against the codebase.** It reports and verdicts; it never edits source, and never runs `git add`, `git commit`, `git push`, `gh pr create`, or `gh pr merge`: the frontmatter grants only read-only `git`/`gh` subcommands plus the two comment-posting ones it needs and `ccm-post-review` for the report. `/ccmagic:review` runs here **without** `--fix`, even when the findings look mechanically fixable. Applying fixes is the caller's job: interactively that's you, and under `/ccmagic:auto-ticket` it's the orchestrator's bounded fix loop, which has the work step apply the findings on a fix pass, pushes via `/ccmagic:push`, and re-invokes this skill for a delta pass. Fixing your own findings and then verifying them yourself is self-certification; the separation is what makes the re-review worth anything.

## When to use this vs `/ccmagic:review`

- Use `/ccmagic:review` when you want a code-quality review against generic best practices.
- Use `/ccmagic:review-ticket` when there's a tracker ticket driving the work and you want the review to also catch scope creep, missing acceptance criteria, or work that doesn't match what was requested.

---

## Step 0: Load project settings & resolve tracker

Same cascade as `/ccmagic:work-ticket`:

1. Run `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-context"`, passing `$1` as the ticket ID when the first argument is present and is not a flag (does not start with `--`):
   ```bash
   "${CLAUDE_PLUGIN_ROOT}/bin/ccm-context" {TICKET-ID}   # first argument present and not a flag
   "${CLAUDE_PLUGIN_ROOT}/bin/ccm-context"        # otherwise
   ```
   It prints JSON with the resolved `config` (project `.claude/ccmagic.local.md` over user `~/.claude/ccmagic.local.md` over built-in defaults), `ticket_id`, `ticket_source` (`arg` or `branch`), `ticket_kind`, `tracker_hint`, `gh_available`, `branch`, and `base_branch`. Read `config.tracker`, `config.ticket_url_base`, `config.ticket_id_regex`, and `config.github_repo` from it; do not re-read the config files or re-derive these fields. If its `extensions.missing` is not empty, stop and name each one: either this machine requires the repository's extensions (`require_extensions`) and that one is not installed, or it is installed and broken (`extensions.errors` says how; `docs/extensions.md`). Never mention an extension listed in `extensions.absent`: it is not installed and not needed here, so go on without it. The script is also on the Bash `PATH` as `ccm-context` while the plugin is enabled; use the bare name if the `${CLAUDE_PLUGIN_ROOT}` path doesn't resolve.

   `ccm-context` does not check an argument against the regex. If `ticket_source` is `arg` and the ID neither matches `config.ticket_id_regex` nor has `ticket_kind: integer`, `$1` was not a ticket ID: rerun `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-context"` with no argument, so it parses the branch, and use that output from here on.
2. If `config.tracker` is `auto` or unset, run the detection cascade:
   - **Ticket shape:** `tracker_hint` from `ccm-context`: `github` for an integer ID, `linear` or `jira` when a key-shaped ID meets a `ticket_url_base` pointing at that tracker, `linear-or-jira` otherwise. An integer ID settles it when `gh_available` is true: the tracker is GitHub, so skip the rest of this cascade whatever MCP servers are connected, since no Linear or JIRA ID is a bare number.
   - **MCP probe:** Linear MCP — a server available to the session (case-insensitive `mcp__*[Ll]inear*__get_issue`, incl. Cyrus's `mcp__linear__` and a still-connecting server; see contract §7); Atlassian/JIRA MCP (`mcp__*atlassian*__*` or `mcp__*Atlassian*__*`).
   - **CLI probe:** `command -v gh && gh repo view --json nameWithOwner 2>/dev/null`.
   - **Branch hint:** if still ambiguous, prefer whichever tracker `ticket_url_base` points at (`tracker_hint` already applies this to the ticket ID).
   - **Prompt-relay fallback:** if the contract §7 detection rule matches (`skills/auto-ticket/autonomous-contract.md` §7), resolve `tracker: linear` with `transport: prompt-relay` instead of stopping.
3. If none found, stop: tell the user to install a tracker integration or set `tracker:`.

Transport resolution depends on how this skill was invoked. **When invoked with a grounding block that carries a `transport:` value (orchestrated/autonomous runs — contract §2), trust that value and do not re-detect** — the orchestrator resolved transport once for the whole run, so every sub-step stays consistent. **Only when running standalone (no grounding block)** do you resolve transport yourself: whenever the tracker is `linear` — pinned in config or detected via the cascade — apply the contract §7 detection rule (`skills/auto-ticket/autonomous-contract.md` §7, including its server-availability rule and load-with-retry) to set `transport: mcp | prompt-relay`. A pinned `tracker:` skips the cascade above, never standalone transport resolution.

---

## Step 1: Detect the ticket

Use `ticket_id` from the Step 0 `ccm-context` call; do not re-parse the branch yourself.

1. If `ticket_source` is `arg`, the ID came from `$1` (checked in Step 0).
2. If `ticket_source` is `branch`, the ID was parsed from the segment after the branch prefix (`feature/ENG-123-slug` gives `ENG-123`, `bugfix/42-slug` gives `42`).
3. If `ticket_id` is null, ask:
   > "I couldn't detect a ticket from the branch (`{branch}`) or arguments. What ticket should I use?"

---

## Step 2: Fetch the ticket

### Linear

Use `mcp__*Linear*__get_issue`. Extract `title`, `description`, `state.name`, `labels`, `priority`, comments. The description may contain acceptance criteria as bullet lists, checkboxes, or "Acceptance Criteria" headers — parse them out.

**Under prompt-relay** (contract §7), **or when orchestrated** (`orchestrator:` in the grounding block, contract §8, any tracker and transport): skip the fetch and take `title`, `description`, and any acceptance criteria from the grounding block's `ticket_content:` section (contract §2). Parse acceptance criteria out of that text exactly as for an MCP fetch (bullets, checkboxes, "Acceptance Criteria" headers). Ticket *comments* are not available there: the AC sources are the ticket content only. If the `ticket_content:` section is absent, stop with the setup-error message per contract §7 `fetch_ticket` (orchestrated: emit `needs-human` per contract §8); never guess, and never spawn a helper to fetch it. The "If not found" stop text below applies only to the MCP path.

### GitHub

```bash
gh issue view {N} --repo {github_repo or auto-detected} --json title,body,state,labels,url,comments
```

Treat `body` as the description. AC may appear as `- [ ]` checkboxes or "Acceptance Criteria" sections.

### JIRA

Use the Atlassian MCP tool to fetch the issue. Extract `summary`, `description`, `status`, `issuetype`, comments. AC may be in a dedicated field, a checklist, or buried in the description.

### If not found

Stop. Tell the user the ticket ID failed and which tracker you tried.

---

## Step 3: Extract acceptance criteria

From the ticket title, description, and recent comments, extract:

- **Goal** — one-sentence summary of what the ticket is asking for.
- **Acceptance criteria** — bulleted list. If the ticket has explicit AC, use it verbatim. If not, infer 2-4 criteria from the description and present them to the user with a brief confirmation prompt:
  > "The ticket has no explicit acceptance criteria. I inferred these from the description — does this look right? {list}"
- **Out-of-scope notes** — anything explicitly called out as "not in scope" or "future work".

If the user disagrees with the inferred AC, ask them to clarify before continuing.

**Extension point `review.criteria`.** Read this section of each active extension's `review-ticket` addendum (`extensions` in the grounding block, else `extensions.active` from `ccm-context`) and follow it; with none, go on.

---

## Step 4: Run ticket-scope drift analysis

Compute the diff against the base branch:

```bash
# BASE is `base_branch` from the Step 0 ccm-context output; do not re-derive it
BASE={base_branch}

git diff --name-only $BASE...HEAD
git diff --stat $BASE...HEAD
git diff $BASE...HEAD
git rev-parse HEAD
```

Keep the full 40-character SHA that `git rev-parse HEAD` prints: it is the commit this review reads, and in autonomous mode it goes into the handshake's `head:` line (*Verdict → handshake mapping*). Run it here, with the diff, not when you write the report.

Cross-reference the diff against the AC and out-of-scope notes:

- **In-scope** — changes that map to an AC item. List each AC item and which files/changes address it.
- **Out-of-scope** — files or hunks that don't tie to any AC. Flag for justification.
- **Missing-from-ticket** — AC items with no evidence in the diff. List each unfulfilled AC.

Hold this analysis — it will be merged into the final report after `/ccmagic:review` runs.

**Systemic findings.** When any finding — drift or code-quality — is an instance of a repeatable pattern, enumerate all instances across every reference mechanism that could carry the pattern (template attributes, raw attributes, ES-module imports, CSS `@import`/`url()`, manifests, service workers, config), not just the syntax of the first hit, and tag the finding `systemic:` per the review finding schema. Any "no other instances" claim must state its search scope and the mechanisms covered, or be downgraded to "no other {mechanism} instances found".

**Extension point `review.extra-pass`.** Read this section of each active extension's `review-ticket` addendum (`extensions` in the grounding block, else `extensions.active` from `ccm-context`) and follow it; with none, go on.

**Only when the base has `openspec/specs/` and the grounding block has no `spec:` section** (a plain ticket in a repository with OpenSpec specs). A plain ticket that changes specified behavior must carry its own spec delta, archived in the same PR. Check that it does. `{base-ref}` is `origin/{base_branch}` when `git rev-parse --verify origin/{base_branch}` succeeds, else `{base_branch}`. Run `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-spec-delta" applies {base-ref}` (the bare name `ccm-spec-delta` only when the path form is not found or is denied, as for the other call here). When its `applies` is `false`, skip this pass. Run `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-spec-delta" scope {TICKET-ID} {base-ref}`, which judges the branch's committed `openspec/` files by the merge gate's plain-delta rules and replays the archive, then read the diff against the specs:

- **Missing delta** (fixable): the diff changes behavior a requirement or scenario states (a `SHALL` sentence or a scenario's `WHEN` and `THEN` that held for the base code is false for the new code, or new observable behavior inside a capability's `## Purpose`), and the PR has no archived delta for it (`spec_delta` is `none`) or the PR body says `Spec delta: none`. A fix that makes the code do what a requirement already says needs no delta, and behavior no capability covers needs none either (the PR body should say so).
- **Delta does not match the code** (fixable): an ADDED or MODIFIED requirement or scenario in the archived delta says something the new code does not do, or a REMOVED requirement still describes code that remains.
- **Main spec does not match the delta** (fixable): `scope` failed `delta-not-applied`. The fix is to reopen the delta and archive it again.
- **Delta files outside the rules** (fixable): `scope` failed any other rule except `delta-collision`; name the rule and its `detail`.
- **Collision** (`needs-human`): `scope` failed `delta-collision`. Name the active change, the capability, and the requirement: a person decides whether to wait for that change or fold the fix into it.

Each finding cites `openspec/specs/{cap}/spec.md:{line}` and the code. Exit 3 from `scope` (it could not read the branch or run the replay) is a `needs-human` finding that names its `detail`.

---

## Step 5: Invoke /ccmagic:review with ticket context

Invoke `/ccmagic:review` via the Skill tool with a grounding block prepended to the arguments. The grounding block looks like:

```
TICKET CONTEXT:
ID: {TICKET-ID}
Title: {title}
URL: {ticket_url}

Goal: {one-sentence goal}

Acceptance Criteria:
- {AC item 1}
- {AC item 2}
- ...

Out-of-scope: {anything explicitly excluded}

(The above is the source of truth for intent. The review's Step 2.5 Scope Drift Detection should treat this ticket as the primary intent source, ahead of plan files, PR description, or commit messages.)
```

Pass through any `--threshold N` argument the user provided.

`/ccmagic:review` will run its full pipeline (4 core agents + conditional specialists + Codex CLI if available + MCP fallback + triage). Wait for its report.

---

## Step 6: Produce the combined report

Prepend a dedicated **Ticket-scope drift** section to the review report:

```markdown
# Ticket-Grounded Review: {TICKET-ID}

## Ticket
- **{TICKET-ID}** — "{title}" ([link]({ticket_url}))
- **State:** {state}
- **Goal:** {one-sentence}

## Acceptance Criteria
- [ ] {AC 1} — {Addressed | Partially addressed | Missing}
- [ ] {AC 2} — {Addressed | Partially addressed | Missing}
- ...

## Ticket-Scope Drift

### In-scope (matches AC)
| File | Lines | AC item |
|------|-------|---------|
| ... | ... | ... |

### Out-of-scope (no AC match — needs justification)
| File | Lines | Concern |
|------|-------|---------|
| ... | ... | ... |

If empty: "No out-of-scope changes detected."

### Missing from ticket (AC items not covered by diff)
- {AC item N} — no evidence in the diff. Recommendation: address before merging, or update the ticket to clarify deferral.

If empty: "All AC items have corresponding changes."

---

{Full code review report from /ccmagic:review here, including its own Scope Check, Critical/High/Medium findings, etc.}
```

**A criterion that needs an out-of-scope change.** A criterion that only a change the ticket's out of scope section excludes could meet fully (a full-suite run blocked by another ticket's flaky test, for one) is not missing when the diff meets it as far as the ticket's own change can and the PR body names the other failures by test name. Never ask for the excluded change. When the PR body does not name those failures yet, say so in a note under *Missing from ticket* that does not block: it is not a finding and not a missing-AC item, since a fix pass cannot edit the PR body. Orchestrated, `/ccmagic:auto-ticket` adds the line in its Step 4g.

**Only when the base has `openspec/specs/` and the grounding block has no `spec:` section** (Step 4 ran the spec delta pass). Add a `### Spec delta` section after *Missing from ticket*: the `spec_delta` value `scope` reported, then each spec-delta finding, or "The spec delta matches the code." when there is none.

**Extension point `review.report`.** Read this section of each active extension's `review-ticket` addendum (`extensions` in the grounding block, else `extensions.active` from `ccm-context`) and follow it; with none, go on.

The drift section is informational — it does not block. But it gives the user a clear pre-merge signal for whether the work matches the ticket.

In autonomous mode the posted report ends with the fenced handshake from *Verdict → handshake mapping* below, after the full code review report; see *Report posting* under Autonomous mode.

---

## Step 7: Handle drift findings

After presenting the report, if there are out-of-scope changes or missing AC items, ask the user:

> "Found {N} out-of-scope changes and {M} missing AC items.
> A) Continue addressing missing AC items now
> B) Revert out-of-scope changes
> C) Update the ticket to reflect actual scope
> D) Acknowledge and proceed (note in PR description)"

Use `AskUserQuestion`. Take the appropriate follow-up action based on the choice. For (C), help the user draft a ticket comment explaining the scope change.

---

## Autonomous mode

`/ccmagic:review-ticket` runs interactively by default. Autonomous mode is **opt-in and additive** — it changes behavior only at the human-gates below (AC confirmation and drift handling) and adds a machine-readable verdict; the review pipeline itself is unchanged. This skill still only **reports and verdicts** — it does not mutate code; the caller (or `/ccmagic:auto-ticket`) applies fixes.

### When autonomous mode is active

Autonomous mode is ON when the first present signal (in priority order) resolves truthy:

1. `--autonomous` in the skill arguments.
2. An `autonomous: true` line in the grounding/context block a parent skill prepends when invoking this skill.
3. `autonomous: true` in `ccmagic.local.md` frontmatter — the project file `.claude/ccmagic.local.md` first, then the user file `~/.claude/ccmagic.local.md`.

Absent all three, run the interactive path exactly as documented above. Also read `needs_human_state:` / `needs_human_label:` from config. **Orchestrated vs. standalone** works exactly as in `/ccmagic:work-ticket` → *Autonomous mode*: a parent's grounding block (#2) means the parent parks on `needs-human`; `--autonomous`/config (#1/#3) means this skill parks (route-and-stop) itself. **No tracker I/O when orchestrated:** with `orchestrator:` in the grounding block, Step 2 reads the ticket from `ticket_content:` and the skill makes no tracker writes; anything to file goes in `follow_ups:` as a short description (contract §8).

### Behavior at each human-gate

- **Step 3 (Confirm inferred AC):** do not pause. Use the inferred acceptance criteria and write them into the report verbatim, marked *(inferred)*.
- **Step 5 (Invoke /ccmagic:review):** prepend the same autonomous grounding block so the review runs without pausing.
- **Step 7 (Drift handling):** apply rules instead of asking:
  - **Out-of-scope changes** stay, but flag each one — leave the out-of-scope table populated and post a PR comment listing them — unless this pass's report is being posted as a PR comment (the *Report posting* rule below): a full report carries the out-of-scope table itself, and a delta report carries net-new out-of-scope items plus the reference to the prior report's table; either way, don't post both. Do not revert.
  - **Missing AC** → treat as *not-done*: `fixable-findings` if the caller can close it in-scope; `needs-human` if it can't.
  - A visual criterion (one that asks for a screenshot or names a visible UI state) is not missing AC when the code implements what it describes; auto-ticket's visual check or UAT checklist covers the looking. Report it as missing only when the code does not implement it.
  - **CRITICAL findings** from `/ccmagic:review` must be fixed before proceeding → return them under `fixable-findings` (the caller fixes and re-reviews). A CRITICAL finding that needs human judgment → `needs-human`.
  - **Findings below Critical** follow `finding_policy` (contract §11): the grounding block's `finding_policy:` line, else `config.finding_policy` from Step 0's `ccm-context`, default `fix-now`. Under `fix-now`, each of these is a `[fix-now]` item, at any severity: a defect on a line the change added or changed or in code it added, a missing test for code the change added, and an error in a doc or spec the change added or changed. A suggestion (style, naming, an optional refactor, an equally valid alternative, a "consider ..."), which includes every QUICK INFO item and every DEEP Low item that is not a defect, is never a `[fix-now]` item: it goes in `follow_ups:` starting with `optional:`. List each `[fix-now]` item in the report in full, as a CRITICAL finding is listed (id, severity, `file:line`, detail, suggestion, and `systemic:` and **Reproduction** when present), with `[fix-now]` at the start of its title, and return `fixable-findings`. A `[fix-now]` item goes in `follow_ups:` instead only when its fix is out of scope (`out of scope: ...`), needs an owner's decision (`needs a decision: ...`, in the decision form below), or is too large for this PR (`too large: {what makes it large}: ...`); a pre-existing finding (next bullet) starts with `pre-existing:`, and new behavior or a scope gap the ticket does not ask for, which is never a `[fix-now]` item, starts with `feature:`, so every `follow_ups:` item names its kind. Right after the kind, every item but an `optional:` one names the finding's severity in brackets (`[Critical]`, `[High]`, `[Medium]`, `[Low]`, or QUICK's `[CRITICAL]`, `[WARNING]`, `[INFO]`), for example `pre-existing: [High] src/a.ts:12 ...`; the orchestrator records it as the follow-up's `severity`. On a re-review (`review_pass:` 2 or more), a net-new finding on lines changed since the head the previous report read is a `[fix-now]` item only at Medium or above (CRITICAL or WARNING in QUICK), and `optional:` below that; a finding from an earlier report that is still not fixed keeps its status. With `last_feedback_pass: true` in the grounding block, list each `[fix-now]` item in `follow_ups:` as `too late: found on the last feedback pass: {item}` instead of for a fix, so only a CRITICAL finding or a missing-AC item makes the verdict `fixable-findings`. A `previous_findings:` line marked `declined: {kind}: {why}` is an item the fix pass declined: when the reason holds, do not list it for a fix again or repeat it in `follow_ups:`; when it does not, list it for a fix again and say why the reason does not hold. Under `limited`, findings below Critical do not change the verdict and go in `follow_ups:` as before, and each item still starts with its kind and, but for an `optional:` item, its bracketed severity, as above: a finding `fix-now` would make a `[fix-now]` item starts with `limited:` (`limited: [Medium] src/a.ts:12 ...`), a suggestion with `optional:`, and the rest with `pre-existing:`, `out of scope:`, `needs a decision:`, `too large:`, or `feature:`, so the orchestrator records the same kind and severity under either policy.
  - **Decision follow-ups** (contract §11, *Decision follow-ups*): a `needs a decision:` item, under either policy and on a re-review, is one line in this form, so the owner can choose without reading the code and an external merge gate can show it with these options, a reason for and against each, and this recommendation: `needs a decision: [{severity}] {file}:{line} {the problem, in one sentence}. A: {option} (for: {reason}; against: {cost}). B: {option} (for: {reason}; against: {cost}). Recommended: {letter}. {why, in one sentence}`. Each option names a concrete change (what changes, and where) or a concrete keep (what stays, and what that leaves open), never "make the change" or "keep the current behavior" alone; letters run from `A:` in order, at least two, with `C:` and `D:` only for real extra options and never `E:` or later; every option carries both `for:`, what choosing it gains (one plain reason with no `;` in it, since a reader splits `for:` from `against:` at the first `;`), and `against:`, what choosing it costs (code to write and keep, latency, a migration, behavior users lose, or a risk left open); `Recommended:` names one of the options with a one-sentence reason. Write no other option marker on the line: a merge gate may read any capital A to F after the start, a space, `(`, `;`, or `,` (an optional `(` between) and followed by `)` or `:` and a space as one, so outside the options write `plan B is slower`, not `plan B: slower` or `see (B) above`. Use the word "recommend" only in the `Recommended:` part, and keep the item on one line and under 1000 characters (a merge gate may keep only the first 2000), shortening the problem and the reasons first, never the letters or the `Recommended:` part.
  - **Pre-existing findings** (`pre_existing: true`, on lines this change did not add or modify) never make the verdict `fixable-findings` or `needs-human` and are never listed for a fix. Put them under `follow_ups:`, one entry per `systemic:` group (a finding without `systemic:` is its own group), naming the file, line, and issue. The exception is a pre-existing Critical security finding: it still blocks, since merging ships it again, but it is never sent for a fix. The verdict is `needs-human`, and `reason` names the finding (`pre-existing Critical security: {file}:{line} {issue}`).
- **Report posting:** if a PR exists for the branch, post the Step 6 combined report (or the delta report on re-review passes) as a PR comment. Every posted report, full or delta, begins with the `# Ticket-Grounded Review: {TICKET-ID}` heading line with no preamble before it, and in autonomous mode ends with the handshake shown under *Verdict → handshake mapping*: the same keys in the same order, the actual verdict filled into `status:`, inside a code fence, as the last thing in the comment body (an external merge gate selects the comment by that heading and reads the handshake block that ends it; a fenced block is the rendering it reads without ambiguity); with no PR (e.g. a standalone pre-PR review), skip — the report in your output is the artifact.

  Post it with `ccm-post-review`, never with `gh pr comment` directly. It reads the report on stdin, checks the heading and the fenced handshake (including that `head:` is the checkout's HEAD), and only then posts. Pass the PR number from the Step 0 `ccm-context` output (`pr.number`), or omit it to use the current branch's PR:
  ```bash
  "${CLAUDE_PLUGIN_ROOT}/bin/ccm-post-review" {PR} <<'CCM_REVIEW_EOF'
  # Ticket-Grounded Review: {TICKET-ID}
  ...
  CCM_REVIEW_EOF
  ```
  The script is also on the Bash `PATH` as `ccm-post-review` while the plugin is enabled; use the bare name if the `${CLAUDE_PLUGIN_ROOT}` path doesn't resolve. If the heredoc fails before the script runs because zsh (the default macOS shell) can't write its temp file under `/tmp` in a sandboxed Bash, run it again prefixed with `TMPPREFIX="${TMPDIR:-/tmp}/zsh"; `, which moves that file under `$TMPDIR`. Don't use the prefix by default: a session with only narrow Bash grants refuses the expansion ("Contains expansion"). Act on its exit code:
  - **0:** posted; the JSON has the comment `url`.
  - **1:** refused, nothing posted. `problems` lists what is wrong with the report's format. Fix the report and run it again; do not post it any other way.
  - **3:** the post itself failed (HEAD unreadable or not a 40-character SHA, no PR for the branch, GitHub error). Say so in your output and continue. A later delta pass then leans on the grounding block's `previous_findings:` alone (the prior-comment reference is a convenience, not a dependency).
- **Re-review passes (`review_pass:` ≥ 2 in the grounding block):** post a **delta report** instead of a full fresh one, under the same `# Ticket-Grounded Review: {TICKET-ID}` heading line and ending with the same fenced handshake: each entry in the grounding block's `previous_findings:` list verified and reported fixed / not-fixed as one-liners, net-new findings in full (schema unchanged), and a reference to the previous pass's report comment on the PR (fetch via `gh pr view --json comments` if needed) instead of repeating unchanged sections. A pre-existing finding verified unchanged is one line ("pre-existing, unchanged: `file:line` issue") and is never re-raised as new. Verdict and handshake semantics are unchanged, and the systemic-enumeration and scoped-all-clear rules apply in full on every pass. On the orchestrator's re-review after a late push (its Step 4f), `previous_findings:` may also list commits (`- {short sha} {subject}`) pushed since the last clean review: review each commit's changes as new code and report its findings in full, since no earlier pass read them.

### Verdict → handshake mapping

Emit the verdict as the last thing in the report:

```
status: clean | fixable-findings | needs-human
head: <the full 40-character SHA from Step 4's git rev-parse HEAD>
reason: <one line, when not clean>
follow_ups: [<any tickets or deferrals noted>]
```

`head:` names the commit the review read, so an external merge gate can accept the verdict only for a PR whose head is that commit (and may park any other head as `review-not-clean`). Write it on every pass, every verdict, and every transport (mcp and prompt-relay), in the posted report and in the handshake you return: all 40 lowercase hex characters, at the start of its line, with nothing after the SHA. Never a short SHA or a placeholder. `ccm-post-review` refuses a report whose `head:` is missing or is not the checkout's HEAD, and its refusal names the SHA to use.

- **clean**: no CRITICAL findings, no missing AC, and under `finding_policy: fix-now` no `[fix-now]` item left to fix; `optional:` items never count (out-of-scope items, if any, are flagged only). Pre-existing findings do not count; they go in `follow_ups:` (a pre-existing Critical security finding makes the verdict `needs-human` instead).
- **fixable-findings**: one or more introduced CRITICAL findings and/or missing-AC items that are mechanically fixable in-scope, or under `finding_policy: fix-now` at least one `[fix-now]` item (a defect the change introduced, a missing test for code it added, or a doc or spec error it introduced), even with no CRITICAL finding and no missing AC. Suggestions alone never make it `fixable-findings`. **List them** in the report so the caller can address them.
- **needs-human** — a finding or missing AC needs human judgment or can't be closed in-scope, or a pre-existing Critical security finding was found; `reason` names it. If top-level, route-and-stop (park to `needs_human_state`, or `needs_human_label` if that state doesn't exist — on GitHub create the label first if missing; comment on the PR + ticket) before emitting the handshake. **Under prompt-relay** (contract §7), that top-level park applies contract §4's *Under the prompt-relay transport* adjustments — no state move or label, parked note to the PR only, emitted (with `Requested state: {needs_human_state}`) wrapped in the §7 final-message delimiters as your final output.

**Only when the base has `openspec/specs/` and the grounding block has no `spec:` section.** A fixable spec-delta finding (Step 4) counts toward `fixable-findings` the way a missing acceptance criterion does, and a collision or an unreadable `scope` toward `needs-human`.

**Extension point `review.verdict`.** Read this section of each active extension's `review-ticket` addendum (`extensions` in the grounding block, else `extensions.active` from `ccm-context`) and follow it; with none, go on.

---

## Error handling

| Situation | Action |
|-----------|--------|
| No tracker available — unless the prompt-relay detection rule matched (contract §7) | Stop. Tell user to install one or set `tracker:` in `.claude/ccmagic.local.md`. |
| Ticket not found | Stop. Tell user clearly which tracker was tried. |
| No diff (on base branch with no changes) | Stop. Tell user there's nothing to review. |
| No AC and user can't confirm inferred AC | Ask user to provide AC explicitly, or proceed without AC checking (drift section will skip AC matrix). (Autonomous: use the inferred AC, mark them *(inferred)*.) |
| /ccmagic:review fails | Surface the error. Do not silently retry. |
| User disputes drift classification | Mark the drift item as "user-acknowledged" in the report. Do not silently drop. |
| Autonomous: CRITICAL findings or fixable missing AC | Emit `fixable-findings` with the list — the caller addresses and re-reviews. |
| Autonomous, `finding_policy: fix-now`: only defects below Critical on lines the change touched, missing tests for code it added, or doc or spec errors it introduced | Emit `fixable-findings` with each marked `[fix-now]`, not `clean` (contract §11). Suggestions alone are `optional:` follow-ups and the verdict stays `clean`. |
| Autonomous: finding/AC needs human judgment or can't be closed in-scope | Emit `needs-human`; route-and-stop if top-level, else hand the verdict to the parent. |
