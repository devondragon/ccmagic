---
name: auto-ticket
description: Autonomous end-to-end ticket driver. Runs the full work → review → PR-feedback → finish cycle unattended, merging when the work is clean and CI is green, or parking the ticket (needs-human) with a clear note when a decision genuinely requires a human. Detects the tracker (Linear, GitHub Issues, JIRA) and ticket from the argument or current branch.
user-invocable: true
allowed-tools: Read(*), Bash(git:*, gh:*), Bash(rm -f .ccmagic-ticket.md), Bash(${CLAUDE_PLUGIN_ROOT}/bin/ccm-context *), Bash(ccm-context *), Bash(${CLAUDE_PLUGIN_ROOT}/bin/ccm-ci-status *), Bash(ccm-ci-status *), Bash(${CLAUDE_PLUGIN_ROOT}/bin/ccm-pr-threads *), Bash(ccm-pr-threads *), Bash(${CLAUDE_PLUGIN_ROOT}/bin/ccm-spec-block *), Bash(ccm-spec-block *), Bash(${CLAUDE_PLUGIN_ROOT}/bin/ccm-spec-delta *), Bash(ccm-spec-delta *), Bash(${CLAUDE_PLUGIN_ROOT}/bin/ccm-harness *), Bash(ccm-harness *), Bash(${CLAUDE_PLUGIN_ROOT}/bin/ccm-followup-check *), Bash(ccm-followup-check *), Bash(${CLAUDE_PLUGIN_ROOT}/bin/ccm-base-sync *), Bash(ccm-base-sync *), Glob(*), Grep(*), Task(*), TodoWrite(*), Skill(*)
argument-hint: "[TICKET-ID] (detects from the current branch if omitted)"
model: sonnet
context: fork
---

# /auto-ticket — Autonomous Ticket Driver

**You are the orchestrator, never the implementer.** Your first tool call is `Read` of `${CLAUDE_SKILL_DIR}/autonomous-contract.md`, then the `ccm-base-sync` call and the `ccm-context` call, then Step 0. A trivial or one-line ticket changes nothing: it goes through every step like any other. If you are about to use Edit or Write on a repository file, or run `git commit`, `git push`, or `gh pr create` yourself, stop and go to Step 0; the `auto-work` step agent makes that change. The `hooks/subagent-stop-orchestrator.sh` hook sends back an orchestrator that did step work itself.

Drives one ticket through the entire lifecycle **unattended**: `work-ticket → review-ticket → pr-feedback (looped until clean) → finish-ticket`. It invokes each sub-skill in autonomous mode, parses the [status handshake](#the-contract) each returns, and owns the single decision every autonomous run comes down to — **merge**, or **park for a human**.

Designed for solo-dev projects where auto-merge with no human in the loop is intended. The safety property is **not** "avoid merging" — it's that when the work is genuinely uncertain or needs a human decision, the run **parks** the ticket (no merge, moved to a needs-human state, clear note) instead of guessing or stalling. Repos whose merges belong to an external gate set `merge_owner: reeve`; the run then hands off instead of merging.

**On invocation, announce:** "I'll run `{TICKET-ID}` end-to-end unattended — implement, review, address PR feedback in a loop, and either merge it or park it for you with a clear note if it needs a human decision. Nothing merges unless CI is green and the work is clean."

## Sacred Rule: Never Guess Ticket Content

**If the ticket cannot be found, stop immediately and tell the user. Do not infer, guess, or fabricate what the ticket might contain.** The ticket system is the source of truth.

## The contract

This skill and every sub-skill it calls share one contract — the autonomous signal, the grounding block, the status handshake, and the route-and-stop routine. **Read `${CLAUDE_SKILL_DIR}/autonomous-contract.md` first** and follow it exactly. Key points used throughout:

- Sub-skills are invoked in autonomous mode by prepending the **grounding block** (contract §2) to their arguments. Because the block carries `orchestrator: auto-ticket`, sub-skills return their handshake and let **this** skill park — they never park themselves.
- Every sub-skill ends with a **handshake** (contract §3): `status: clean | fixable-findings | needs-human | done`. Parse the last one. A missing handshake = treat as `needs-human`.
- **`route-and-stop`** (contract §4) is the one way this skill ends a run early. Every exit path is **merged**, **handed-off** (only with `merge_owner: reeve`), or **parked-needs-human** — never stalled.

---

## Step execution mode

`auto-ticket` runs **forked** (`context: fork`), so it executes as a subagent and can spawn a child subagent per step. Every step below always runs **forked** to its per-step agent: `run_step(step, grounding)` = spawn the step's per-step agent via the `Task` tool, passing the grounding block as the task prompt, on the step's model (see the registry), and parse the **last** handshake block from the child's returned text.

Call `Task` with `run_in_background: false` for every step, and keep every Bash call in the foreground too. This orchestrator is itself a subagent: if it ends its turn to wait for a background step, it returns to its caller before the step reports, and the run summary (Step 6) is never posted. The per-step agents follow the same rule for anything they launch.

There is no inline mode: a forked orchestrator cannot invoke a `context: fork` skill, and the steps reach forked skills (`validate` itself, and `analyze-impact` from `work-ticket`), so running steps inline in this orchestrator's own context is not achievable. (`review` also ran forked until 3.13.2; it now runs inline.) Per-step isolation and per-step models are the whole point of this skill.

**Every step below runs through `run_step`**, including the `/ccmagic:push` commit-and-push call sites and the fix passes in the Step 2b visual-fix loop, the Step 3 review-fix loop, and Step 4b validate-fix. **This skill never edits code.** Every change to the repository in a run is made by a step agent: the work itself, review fixes, and validate fixes by `auto-work` (a fix pass, contract §2), and PR-feedback fixes by `auto-feedback`. This skill parses reports, builds the grounding for each step, and counts passes. Its own writes to the PR are comments and, in Step 4g, the description.

### Per-step agent registry

| Step | Agent | Default model | Config override |
|------|-------|---------------|-----------------|
| work-ticket, and the fix passes in Steps 0b, 2b, 3, 4b, and 4c | `auto-work` | `opus` | `model_work_ticket` |
| review-ticket | `auto-review` | `opus` | `model_review_ticket` |
| visual | `auto-visual` | `opus` | `model_visual` |
| pr-feedback | `auto-feedback` | `sonnet` | `model_pr_feedback` |
| validate | `auto-validate` | `sonnet` | `model_validate` |
| finish-ticket | `auto-finish` | `sonnet` | `model_finish_ticket` |
| push | `auto-push` | `haiku` | `model_push` |

Model resolution per step: the agent's frontmatter `model:` is the authoritative default; if a `model_<step>` config value is set, pass it as the `Task` per-invocation model override (best-effort). All seven steps route through `run_step`, always forked.

A step agent may deliver its report through a `SubagentHandback` tool call, in which case that call's message is the report you receive. Parse the handshake from it the same way. If a step's report has no handshake, apply the contract §3 missing-handshake rule; do not reconstruct one from its prose.

### Tracker reads and writes belong to this skill

Step agents cannot reach tracker MCP tools, so in this run **only this skill reads or writes the tracker** (contract §8): it fetches the ticket once (Step 0) and hands the content to every step in the grounding block; every step reports the tracker changes it needs, and this skill applies them. Never ask a step agent to fetch or update the ticket, and don't let one spawn a helper for it. After every `run_step`, before acting on the verdict:

1. **Record `follow_ups`.** Append every non-empty item of the handshake's `follow_ups:` to the run's follow-up list, noting the step it came from. Nothing on that list is dropped; Step 6 accounts for each item.
2. **Apply `requested_state:`** if the handshake has one:
   - **mcp, Linear or JIRA:** transition the ticket (Linear `save_issue`, JIRA transition via the Atlassian MCP). Match the state name case-insensitively against the team's states. `In Review`: "In Review", then "Review", "Ready for Review". `Done`: "Done", then "Completed", "Closed"; if none exists, apply `needs_human_label`, leave the state, and say so in the summary. `{merge_handoff_state}`: **exact** name only; if it doesn't exist, **route-and-stop** (reason: `merge_owner is reeve but state "{merge_handoff_state}" does not exist on {team}`; nothing was merged on that path). Skip the write if the ticket is already in the target state (Linear's GitHub integration often moves it on merge).
   - **mcp, GitHub Issues:** `In Review` needs no state change. `Done`: confirm the issue closed (`Closes #N` usually does it), else `gh issue close {N}`. `{merge_handoff_state}`: `gh label create "awaiting-merge" 2>/dev/null || true`, then `gh issue edit {N} --add-label "awaiting-merge"`.
   - **prompt-relay:** keep the value; Step 6 emits it as `Requested state:`.

   A failed tracker write (other than the missing hand-off state) is not a park: say what failed in the summary and continue, as `work-ticket` did when it owned the write.

---

## Step 0: Resolve tracker, ticket, and config

0. **Sync the branch with its base**, before any config is read, so settings come from a checkout that contains the base: run `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-base-sync" sync --push` as its own Bash call (the bare name only when the path form is not found or is denied). It first undoes a merge an earlier run's conflict fix pass left in progress (`recovered: true`), then fetches the base (the PR's base branch, else the default branch) and, when the branch's history does not contain `origin/{base}`, merges it in, never rebasing; `--push` pushes the branch only when origin already has it (a resumed run with an open PR), never forced, so the merge reaches the PR even when the work step pushes nothing new. `up-to-date` and `not-applicable`: go on. `merged`: go on (a `reason` that says nothing was pushed is fine; the work step pushes the merge with the work). `conflicting`: the script aborted the merge, so the checkout is as it was; pass `--config-ref {base_ref}` to the `ccm-context` call in item 2, and run Step 0b after item 5. `in-progress` (a merge, rebase, cherry-pick, or revert this script did not start): never work on top of it; pass `--config-ref {base_ref}`, and once item 4 has fetched the ticket, **route-and-stop** with the entry `{"step": "base-sync", "status": "needs-human", "reason": "a git operation is in progress in the checkout: {the script's reason}"}`. `dirty` (the branch lacks `origin/{base}`, and uncommitted changes to tracked files kept the script from merging it; it never stashes, commits, or discards them), or `error` with `behind` above 0 (a needed merge git could not start), or `error` with `merge_in_progress: true` (an undo of a merge an earlier `begin` left failed partway, so the tree may be half merged, whatever `behind` says): the sync was needed and did not happen, or the tree cannot be trusted, so never go on; pass `--config-ref {base_ref}`, and once item 4 has fetched the ticket, **route-and-stop** with the entry `{"step": "base-sync", "status": "needs-human", "reason": "origin/{base} could not be merged into the branch: {the script's reason}"}`. `fetch-failed`, `push-failed`, or `error` with `behind` 0 and `merge_in_progress: false`: go on (unsynced, or synced and unpushed), passing `--config-ref {base_ref}` when `base_ref` is not null and the status is not `push-failed`. `up-to-date` is reported whatever the working tree holds (its `reason` then says the tree has uncommitted changes): the branch already contains the base, so nothing was skipped; go on. A `reason` that says the script took `.ccmagic-ticket.md` out of the index needs nothing: a harness hook had staged the handoff file, which item 4 still reads and deletes. `merged`, `conflicting`, and the statuses that go on other than `up-to-date` and `not-applicable` add a `done` entry to the run record's `steps` and a line under "Key autonomous decisions" (`${CLAUDE_SKILL_DIR}/base-sync.md`, *Run record entries*). A `base-sync` entry is `needs-human` only on a route-and-stop, which ends the run: never record one and go on to another step, since Reeve parks a run whose record has a `needs-human` step that no later entry of the same step resolves, and `ccm-finish-guard` refuses it. Whatever the status, `ccm-context` reads the project config from `origin/{base}` when the checkout has no `.claude/ccmagic.local.md`, and always takes `merge_owner` and `merge_handoff_state` from `origin/{base}`'s copy when it has one, so a branch cannot change who merges; `project_config` says where the rest was read.
1. **Resolve the tracker.** Before anything else in this step but item 0, run the `ccm-context` call shown in item 2: the settings and arg/branch shape this cascade starts from come from its output. Then use the exact same cascade as `/ccmagic:work-ticket` Step 0 (settings → arg/branch shape → MCP probe → CLI probe → branch hint). This runs unattended, so if the cascade is genuinely ambiguous (would otherwise prompt), pick the highest-confidence candidate and record the choice in the run summary. **Then resolve the transport once for the whole run:** default `transport: mcp`, then apply the contract §7 detection rule (server-availability + load-with-retry) *before* the none-available stop below — a Linear run with an MCP server available (even one still connecting) resolves `transport: mcp`; a headless Linear run with no MCP server at all resolves `transport: prompt-relay` instead of stopping. This single resolved value goes into the grounding block (Step 5); every sub-skill inherits it and does not re-detect. Only if **no** tracker resolves (and it isn't a prompt-relay run) do you stop and tell the user (this is a setup error, not a parkable ticket).
2. **Resolve the ticket ID and config** with one call, passing the argument when there is one:
   ```bash
   "${CLAUDE_PLUGIN_ROOT}/bin/ccm-context" {TICKET-ID}   # argument given
   "${CLAUDE_PLUGIN_ROOT}/bin/ccm-context"               # no argument: parse the current branch
   "${CLAUDE_PLUGIN_ROOT}/bin/ccm-context" --config-ref {base_ref} {TICKET-ID}   # item 0 said to
   ```
   Call it by this path, not by the bare name `ccm-context`, which is not on `PATH` in every harness; fall back to the bare name only when the path form is not found. Run it, and every other `ccm-*` call in this skill, as its own Bash call with nothing chained to it: a session with narrow Bash grants refuses a compound command as a whole when any other part of it is refused. Read `ticket_id` from its JSON: the argument (a leading `#` stripped), or the segment after the branch prefix (`feature/ENG-123-slug` gives `ENG-123`, `bugfix/42-slug` gives `42`), the same parse `/ccmagic:finish-ticket` Step 1 uses. Do not re-parse the branch yourself. If `ticket_id` is null, **exit cleanly** with a one-line message asking the caller to pass one (`/ccmagic:auto-ticket {TICKET-ID}`); this is a setup error, not a parkable ticket, so do not wait for input. The same JSON's `tracker_hint`, `gh_available`, and `config.tracker` feed item 1's cascade (settings and arg/branch shape); the MCP probe, CLI probe, and transport detection stay in item 1.
3. **Load config** from the same output's `config` object, which already applies the precedence project `.claude/ccmagic.local.md` over user `~/.claude/ccmagic.local.md` over the built-in defaults (see contract §5). An explicit arg still beats `config`. Do not re-read the config files. If `extensions.missing` in the same output is not empty, route-and-stop with the reason `extension {name} is required by the config and not installed` (`docs/extensions.md`). Keys: `needs_human_state`, `needs_human_label` (default `needs-human`), `merge_owner` (default `self`), `merge_handoff_state` (default `Awaiting Merge`), `draft_until_finish` (default `false`; put `draft_until_finish: true` in the grounding block only when it is `true`), `max_feedback_passes` (default `3`), `max_review_fix_passes` (default `3`), `finding_policy` (default `fix-now`; contract §11; write exactly `fix-now` or `limited` from `config` to the grounding block, and when `ccm-context`'s `config_normalized` has a `finding_policy`, add "finding_policy `{value as written}` read as `{value used}`" under Key autonomous decisions), `max_validate_attempts` (default `2`), `ci_timeout_minutes` (default `30`), `ci_poll_interval_seconds` (default `60`), `visual_checklist` (default `on`), plus the usual `tracker` / `ticket_url_base` / `github_repo`, and the per-step model overrides `model_work_ticket`, `model_review_ticket`, `model_pr_feedback`, `model_finish_ticket`, `model_validate`, `model_push`, `model_visual`. The model keys have no built-in default in `ccm-context`, so they appear in `config` only when set; when absent, use the registry value.
4. **Fetch the ticket** to confirm it exists (per the tracker's lookup in `work-ticket`/`review-ticket`), and keep its title, description, and acceptance criteria (a separate AC field too, if the tracker has one) exactly as written: the grounding block carries them to every step, and no step fetches the ticket again. If not found, stop (Sacred Rule). Then, on the **mcp** transport, assign the ticket to yourself and move it to In Progress, as `work-ticket` Step 2 describes for each tracker (the step agents no longer do this); if that fails, note it for the summary and continue. Under **prompt-relay** there is no MCP to fetch from, so instead confirm the ticket content (title + description) is present in the invocation arguments / grounding block, **or in a `.ccmagic-ticket.md` handoff file in the working directory**, read here in item 4 after `ccm-context` has run, never as the run's first call. The file is a fork-safe content source for harnesses (like Cyrus) that inject the ticket into a *parent* prompt the forked skill can't see. If you read it from the handoff file, delete it afterward with exactly `rm -f .ccmagic-ticket.md` as its own Bash call from the working directory, without a `cd` or other commands chained to it (the only `rm` this skill is granted, and a chained form doesn't match the grant) so it is never committed. If it's absent from all of these, stop with a setup-error message: this is the Sacred Rule made explicit, since the caller should have injected the content, so a missing body is a setup error, never a guess and never a park.
<!-- ccmagic:spec-only -->
   **Only when the fetched description has a line that is exactly `<!-- reeve:spec v1 -->`** (a ticket Reeve generated from an OpenSpec change). Every other ticket skips this paragraph, gets no `spec:` section, and runs exactly as before. Pass the description, as fetched, to the detector on stdin, as its own Bash call:
   ```bash
   "${CLAUDE_PLUGIN_ROOT}/bin/ccm-spec-block" <<'CCM_SPEC_EOF'
   {the description, verbatim}
   CCM_SPEC_EOF
   ```
   Write the description's lines and the closing `CCM_SPEC_EOF` line at the start of the line, without the indentation shown here. When its JSON `spec` is `null`, the block is not well formed (the `reason` says why) and the ticket is an ordinary ticket: continue as for any other ticket. Otherwise item 5 appends a `spec:` section (contract §2) to the grounding block, after `ticket_content:`, with `repo`, `change`, `section`, and `tasks` copied from `spec`. The checks against the checkout run in the work step (its Step 1), which parks the ticket when one fails, `section: parent` included.
<!-- /ccmagic:spec-only -->

5. **Build the grounding block** (contract §2) with the resolved values. Mint `run_id` first — a short unique id for this run (the last 6 digits of `date +%s`; skip `openssl` and other commands this skill doesn't grant); it keys the Step 6 idempotency guard. The block also carries the `transport:` line and, on every transport, the fenced `ticket_content:` section (contract §2), so every per-step agent receives the ticket body without fetching it. Prepend it to every sub-skill invocation below. `/ccmagic:auto-ticket` always drives sub-skills with `autonomous: true`, regardless of the `autonomous:` config default.

Create a TodoWrite entry per stage (work → review → feedback loop → finish → summary) so progress is visible during a long unattended run.

## Step 0b: Merge conflict with the base

Only when item 0's `sync` returned `conflicting`. Read `${CLAUDE_SKILL_DIR}/base-sync.md` and follow *Conflict at the start of the run*: it starts the merge again, runs one conflict fix pass on the work step (`fix_source: conflict`), and commits the merge, or parks with the conflicted files named. Then go to Step 1.

---

## Step 1: Work the ticket

> Each step below is executed via `run_step` (see *Step execution mode*): always forked to its per-step agent.

Run the work-ticket step via `run_step` — `/ccmagic:work-ticket {TICKET-ID}` with the grounding block prepended.

- It classifies, branches, implements, self-reviews, validates scope, and opens the PR — all without pausing (see its *Autonomous mode*).
- **Parse the handshake:**
  - `done` → the PR was created, and the handshake carries `requested_state: In Review` and the PR URL in `reason`. The move to In Review happens in the after-step routine above. On **mcp**, also link the PR to the ticket: Linear `create_attachment` with the PR URL (or a `save_comment` if attachments aren't available), GitHub `gh issue comment {N} --body "PR ready for review: {pr_url}"`, JIRA a comment via the Atlassian MCP. Continue to Step 2.
  - `needs-human` → **route-and-stop** with the sub-skill's reason (stage = `work-ticket`).

<!-- ccmagic:spec-only -->
**Only when the grounding block has a `spec:` section.** The work step's handshake carries a `tasks_done:` line (contract §3). Keep the list from the first work pass as the run's `tasks_done`; fix passes emit `tasks_done: []` and leave it unchanged. When the first pass's handshake has no such line, the run's `tasks_done` is `[]`. Step 6 writes it into the run record.
<!-- /ccmagic:spec-only -->

<!-- ccmagic:plain-delta -->
**Only when the base has `openspec/specs/` and the grounding block has no `spec:` section** (the work step decides this, and reports it with a `spec_delta:` line, contract §3). Keep the value from the last work pass that emitted one, first pass or fix pass, as the run's `spec_delta`. Step 6 replaces it with the archive folder the PR head carries, when there is one. When no pass emitted one and the PR head carries no archive folder, the run has none, and Step 6 leaves the key out of the run record.
<!-- /ccmagic:plain-delta -->

---

## Step 2: Locate the PR

Resolve the PR the run will operate on:

```bash
gh pr view --json number,url,title,baseRefName,headRefName,headRefOid --jq '{number,url,title,baseRefName,headRefName,headRefOid}'
```

Store `{PR_NUMBER}`, `{PR_URL}`, `{BASE_BRANCH}`. Keep `headRefOid` as `described_head` only when the PR was created in this run: Step 0's `ccm-context` output had `pr: null`, and the work step's `done` says it opened the PR, or `gh pr view {PR_NUMBER} --json createdAt` is later than the `date +%s` Step 0 read for `run_id`. Its description was then written for this head. Otherwise `described_head` is none, and Step 4g compares from `origin/{BASE_BRANCH}`. Add `pr:` to the grounding block for the remaining steps. If no PR exists after a `done` from `work-ticket`, that's an inconsistency → **route-and-stop** (reason: "work-ticket reported done but no PR is present").

## Step 2b: Visual check

Runs only when Step 0 listed visual criteria (contract §4); otherwise go to Step 3.

1. Run `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-harness" check {TICKET-ID}` as its own Bash call. `absent`: the criteria stay on the UAT checklist with the note `no harness`; go to Step 3. `invalid`: the note becomes `harness invalid: {rule}`; go to Step 3. Any other outcome (an `error` status, exit 4, or the script not found or denied): the note becomes `harness could not start: check {status}`; go to Step 3.
2. `ok`: run the visual step via `run_step` with the grounding block plus `visual_round: 1` and a `visual_criteria:` section (`- V1: {criterion, verbatim}`, one line each). Parse the report's `harness:`, `judged_head:`, `visual_results:`, and `evidence:` lines above its handshake. A report that is missing or unparseable, or that lacks `harness:` or `visual_results:`, is never a park (contract §3): treat it as `harness: could-not-start: visual step returned no report`, then take the harness down yourself: run `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-harness" up {TICKET-ID} --wait 60` once (any result, final, `running`, or `dead`, is fine; it only gives an `--attach` the visual step left building a chance to finish or be seen), then `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-harness" down {TICKET-ID}`, each as its own Bash call, falling back to the bare name `ccm-harness` only when the path form is not found or is denied. Put the criteria on the UAT checklist with that note, and go to Step 3. The visual keys go only to the visual step, and its `steps` entry in the run record is `visual`.
3. Decide:
   - `harness: ran` and every criterion `met`: take the criteria off the UAT checklist, keep the results for Step 6, and go to Step 3.
   - `harness: ran` with a `not-met`, or `harness: failed-in-change: ...`, and `visual_round` below 3: run a fix pass on the work step via `run_step`, as in Step 3 items 1 and 2 (including the fix-pass git check), with `fix_source: visual`, the run-wide `fix_pass` counter, and a `findings_to_fix:` section with one item per `not-met` line (`V{n}: {criterion} | {why} | {screenshot path}`, the path so the work step can Read the image) or one item `harness: {reason}` for a `failed-in-change`, so `applied_findings:` can name it by the id `harness`. Then commit and push via `/ccmagic:push` (`run_step`), and run the visual step again with `visual_round` one higher. Visual fix passes take their numbers from the run-wide `fix_pass` counter but do not count against `max_review_fix_passes`; `visual_round` (at most 3) is their bound. A fix pass or push that returns `needs-human`: **route-and-stop** (stage = `visual`).
   - `not-met` or `failed-in-change` still at `visual_round` 3: **route-and-stop** (stage = `visual`, reason: `visual criteria not met after 3 rounds: {V ids and why}`); the parked note carries the last `visual_results:` lines with their screenshot links.
   - `harness: could-not-start: ...` or `harness: timed-out`: the criteria stay on the UAT checklist with that reason as the note; go to Step 3. A harness that cannot start never blocks a merge.
4. Keep the last report's `judged_head` for Step 6.

Visual rounds and their fix passes come before the first review, so the review reads the code the screenshots came from. Step 4b validates the visual fix commits with every other push.

---

## Step 3: Ticket-grounded review

Run the review-ticket step via `run_step` — `/ccmagic:review-ticket {TICKET-ID}` with the grounding block prepended. Then act on the verdict:

- `clean` → record the handshake's `head:` as `reviewed_head`, the commit the last clean review read, and continue to Step 4.
- `needs-human` → **route-and-stop** (stage = `review-ticket`).
- `fixable-findings` → run a **bounded fix loop** (max `max_review_fix_passes` passes, default **3**). Do not edit the code yourself; the fixes run on the work step's model:
  1. **Build the fix grounding.** Copy each CRITICAL finding and each listed fixable missing-AC item from the review report into a `findings_to_fix:` section, exactly as written, and under `finding_policy: fix-now` also each item the review marked `[fix-now]` (contract §11: introduced findings below Critical on lines the PR touched or code it added, missing tests for code it added, doc or spec errors it introduced), keeping the mark (never a pre-existing finding, one on a line the PR did not touch; those reach the follow-up list through the review's `follow_ups:`, and a pre-existing Critical security finding comes back as `needs-human`, which parks the run): id, title, file and line, detail, the `systemic:` tag and its enumeration, and the **Reproduction** when there is one. A delta report (pass 2 on) lists a finding that is still not fixed as a one-liner, so for that finding copy its full text from the earlier report that first raised it; keep each report's findings in your context until the loop ends. Add `fix_pass: {n}` (1 on the first pass, incrementing) and `fix_source: review` to the grounding block (contract §2).
  2. **Apply the fixes** via `run_step` on the work step (`auto-work`) with that grounding. It follows `work-ticket`'s *Fix pass*: it fixes a `systemic:` finding as a class and re-runs the enumeration search, applies contract §9 to a security or invariant finding, and leaves its changes uncommitted. Run the **fix-pass git check** (below) around it. On `needs-human` → **route-and-stop** (stage = `review-ticket`) with its reason; for a §9 fix that still fails, the reason names the finding and the first failing input, and nothing is pushed. On `done`, read the `applied_findings:` and `commit_notes:` sections above its handshake (contract §3). If `applied_findings:` is missing or leaves out an item you sent, **route-and-stop** (reason: "fix pass {n} (review) did not report {item}"). If any `declined:` line names an item you sent without the `[fix-now]` mark (a CRITICAL finding or a missing-AC item), **route-and-stop** (reason: "fix pass {n} (review) declined {item}, which is not a [fix-now] item").
  3. **Commit and push** via `/ccmagic:push` (run this via `run_step`), appending the work step's `commit_notes:` section to the push grounding when it reported one. This is the pass's only commit and push. If push returns `needs-human`, **route-and-stop**.
  4. **Re-review.** Re-invoke the review-ticket step via `run_step`, adding `review_pass: {review_pass}` to the grounding block (the run-wide review counter below, so 2 on the run's first re-review) so the reviewer produces a delta report (contract §2), and a `previous_findings:` section that copies the fix pass's `applied_findings:` list as reported, including the invariant test named for each finding fixed under contract §9, so the fresh review subagent knows what to verify.
  5. `clean` → record its `head:` as `reviewed_head` and continue to Step 4. `fixable-findings` again and passes remain → repeat from item 1 with the new report's findings. Passes exhausted still not clean, or `needs-human` → **route-and-stop** (reason: the outstanding findings).

`fix_pass` and `review_pass` count across the whole run. `review_pass` goes up by one on every review-ticket call: the first Step 3 review is pass 1 (sent without the key), each re-review here and each 4f re-review takes the next number. When 4f sends a late-push re-review's findings back to this loop, it continues from the passes already used, so `max_review_fix_passes` bounds every review fix pass in the run, not each entry to the loop. Step 2b's visual fix passes are numbered by `fix_pass` too but do not count against it. Under `fix-now`, a re-review marks a net-new finding on lines changed since the previous report `[fix-now]` only at Medium or above, so the loop converges instead of chasing nits the fixes introduced (contract §11).

The fix-pass keys (`fix_pass:`, `fix_source:`, `findings_to_fix:`) go only to the work step's fix pass, `previous_findings:` only to the re-review, and `commit_notes:` only to the push step; leave them out of every other step's grounding block.

**Fix-pass git check.** A fix pass must change files and leave them uncommitted on the PR's branch. Before each fix pass (here, in Steps 2b and 4b, and the conflict fix pass of `base-sync.md`), record `git rev-parse HEAD`, `git branch --show-current`, and the tree state `git status --porcelain` plus `git diff HEAD | git hash-object --stdin`. After a `done`, **route-and-stop** (reason names the fix pass and what went wrong) when:
- the HEAD or the branch changed: "fix pass {n} ({fix_source}) committed or switched branch; it must leave changes uncommitted";
- the tree state is unchanged: "fix pass {n} ({fix_source}) reported done but changed no files". The exception is a review fix pass whose items all carried `[fix-now]` and whose `applied_findings:` declined every one (contract §11): skip item 3's push and go to item 4's re-review.

Under `finding_policy: limited`, only CRITICAL findings and closable missing-AC items gate here; under `fix-now`, `[fix-now]` items gate too, and a fix pass may decline one with a reason (contract §11), which the re-review checks. Out-of-scope changes are flagged in the PR (review-ticket already posts them) and do not block.

---

## Step 4: PR-feedback loop

Loop up to `max_feedback_passes` (default 3). The pass count runs across the whole run: a return from 4f through the Step 3 fix loop starts the next pass, not pass 1. **At the very start of each pass, before applying any fix and before anything is pushed, record the current highest PR review-comment id as this pass's high-water mark `H`:**

```bash
"${CLAUDE_PLUGIN_ROOT}/bin/ccm-pr-threads" {PR_NUMBER}
```

`H` is the `max_review_comment_id` field of the output.

(The `ccm-*` scripts are also on the Bash `PATH` while the plugin is enabled; if the `${CLAUDE_PLUGIN_ROOT}/bin/` path doesn't resolve, call them by bare name.)

Everything this pass pushes is measured against `H`, so bot reviews triggered *by* this pass's push are counted as new (4c). Then:

**4a. Apply feedback.** Run the pr-feedback step via `run_step` — `/ccmagic:pr-feedback {PR_NUMBER}` with the grounding block. Autonomous `pr-feedback` applies address-now fixes, replies to declined/question threads, records each defer/out-of-scope item as a short description in `follow_ups` (it files no tickets in an orchestrated run; Step 6 does), and pushes. Collect its handshake counts; its `follow_ups` go on the run's list like every step's.
  - `needs-human` (e.g. a genuine reviewer tie) → **route-and-stop** (stage = `pr-feedback`).

**4b. Validate locally before trusting CI.** Run the validate step via `run_step`: `/ccmagic:validate`. `done` → continue to 4c. Two `done` reasons record a local test failure (RV-166): `validation passed; test passed only on rerun: {files}` (the failed test files passed when `ccm-validate` ran them again), and `local tests failed, CI passed on {sha7}: {files}` (they failed again, and `ccm-validate` with `--ci-confirm` found CI green on the pushed, unchanged head). Both continue to 4c; keep the reason for Step 6, which lists it under "Key autonomous decisions" and, like every step's reason, in the run record's `steps`. Neither is a check failure, so neither gets a fix pass. A `needs-human` whose `reason` starts with `failed:` means a check failed. A `needs-human` whose `reason` starts with `environment:` means the checks could not run because the repository's Node dependencies are missing and `ccm-validate` could not install them (contract §3): **route-and-stop** (stage = `validate`) with its reason, without a fix pass. Any other `needs-human` (including "validate produced no handshake") is not a check failure either: **route-and-stop** (stage = `validate`) with its reason. A `failed:` reason is always a check failure, even when the failure looks environmental to you (a missing module, a missing binary): run the fix passes below, and park if they don't make it pass; never go on to 4c or Step 5 past it. On a check failure, fix the regressions in up to `max_validate_attempts` attempts (default **2**). Each attempt runs a fix pass on the work step via `run_step`, as in Step 3 items 1 and 2 (including the fix-pass git check), with `fix_source: validate`, `fix_pass: {attempt}`, and a `findings_to_fix:` section holding the validate step's `failures:` section as reported (contract §3); then runs the validate step again. A fix pass that returns `needs-human` → **route-and-stop** (stage = `validate`) with its reason. Once validate returns `done`, commit and push via `/ccmagic:push` (run this via `run_step`, with every attempt's `commit_notes:` lines combined into one section when they reported any); if push returns `needs-human`, **route-and-stop**. If validation still fails after the attempts → **route-and-stop** (reason: "local validation fails: {summary}"). Doing this locally keeps CI + bot-review round-trips rare.

**4c. Wait for CI and new reviews.** This pass's push(es) already happened (in 4a via `pr-feedback`, and possibly again in 4b); `H` was captured before them at the top of the pass. Now that they've landed:
  - **Wait for CI to settle** with one command, repeated only while it says so:
    ```bash
    "${CLAUDE_PLUGIN_ROOT}/bin/ccm-ci-status" {PR_NUMBER} --watch --wait-key {run_id}-pass{n}
    ```
    Run it as a single Bash call with the maximum tool timeout (600000 ms). Each call returns within ten minutes. If the output has `"call_again": true`, run the identical command again. The wait-key's deadline file bounds the total wait at `ci_timeout_minutes`, so do not count calls yourself. Act on the final `status`:
    - `green` or `no-ci` → CI is settled and green (record "no CI configured" in the run summary for `no-ci`).
    - `failed` → settled, not green. Carry `reason` and `checks` into 4d.
    - A check listed under `ci.ignore` in `.reeve/policy.yml` on the base branch is advisory: the script sets it aside, so it never decides the status, and lists it in `advisory`. Do not treat it as a failure in 4d.
    - `timeout` → **route-and-stop** (step `ci-wait`, reason: "CI did not complete within the timeout", plus the script's `reason`; a `not-registered` timeout means CI is configured but no run appeared for the head SHA).
    - `conflicting` → GitHub runs no `pull_request` workflows on a conflicting PR, so there is nothing to wait for; the conflicts need resolving first. The first time in a run, read `${CLAUDE_SKILL_DIR}/base-sync.md` and follow *Conflict at the CI wait*: it merges `origin/{BASE_BRANCH}` into the branch (with one conflict fix pass when the merge conflicts), validates, pushes, and waits for CI again; the moved head then gets the 4f re-review. A second `conflicting`, or a merge it cannot make → **route-and-stop** (step `ci-wait`, reason: "PR has merge conflicts with its base, so CI cannot run: {reason}").
    - `unreadable` → **route-and-stop** (step `ci-wait`, reason: "cannot read CI status: {reason}").

    The script handles what this step used to spell out: the fine-grained-PAT 403 fallback to the Actions and commit-status APIs, the "no checks at all" case (no workflows and no required checks means `no-ci`; otherwise it keeps waiting for a run to register), and quick transient `gh` failures. Don't re-derive CI state from `gh pr checks` output.
  - Then read the review threads against `H`:
    ```bash
    "${CLAUDE_PLUGIN_ROOT}/bin/ccm-pr-threads" {PR_NUMBER} --since-id {H}
    ```
    `new_comment_count` counts reviewer comments above `H` (for example Copilot or Claude bot reviews posted in response to this pass's push). `open_thread_count` counts threads that aren't handled. A thread is handled when it is resolved, or when its last comment is the author's `ccm-pr-reply` reply with a disposition marker (`fixed` counts only once the cited commit is verified on the branch and touches the thread's file). Autonomous `pr-feedback` replies that way, so the threads it fixed, declined, answered, or deferred don't count. A bare "will fix" reply does. Capturing `H` before the push is what lets a bot review posted in response to this push count as new rather than being mistaken for an already-handled thread. If `truncated` is true, say so in the run summary.

**4d. Recompute "clean".** The pass is **clean** when **both** hold:
  - `open_thread_count` is 0, and
  - the final `ccm-ci-status` status was `green` or `no-ci`.

  **Only with `merge_owner: reeve`: red CI that is not the PR's (RV-165).** When the final status was `failed` and `open_thread_count` is 0, run `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-ci-status" {PR_NUMBER} --attribute` and `git rev-parse HEAD`, each as its own Bash call. The pass is **clean with red CI** when all three hold: its `attribution.verdict` is `not-attributable` (each counted failed check is a GitHub Actions job whose log this session cannot read, or a check the base branch's tip fails too), its `sha` equals `git rev-parse HEAD`, and this pass's validate returned `done` with a reason that records no local test failure (neither `local tests failed, CI passed on ...` nor `... test passed only on rerun: ...`), so validate passed locally, at the first try, on the head CI failed on. A test that is flaky locally and red in CI is never handed off. Keep `attribution.reason` and the failed checks' names for Steps 5 and 6. Validate passing is required but never enough on its own, since every pass that reaches 4c has one. Any other result (`attributable`, another head, a failed call) leaves the pass not clean: the feedback passes go on and the run parks at the cap, as before. With `merge_owner: self` red CI is never clean.

**4e. Decide.**
  - **clean**, or **clean with red CI** → read the PR head with `gh pr view {PR_NUMBER} --json headRefOid --jq .headRefOid`. If it equals `reviewed_head` (nothing was pushed since the last clean review), break out of the loop and continue to Step 5. If it differs (4a or 4b pushed), go to 4f. If the read fails, **route-and-stop** (stage = `review-ticket`, reason: "cannot read the PR head to confirm the review covers it: {first error line}").
  - a `needs-human` item surfaced → **route-and-stop**.
  - **pass cap hit and still not clean** → **route-and-stop** (reason: "still not clean after {max_feedback_passes} feedback passes: {what remains}").

**4f. Re-review after a late push.** A push in 4a or 4b moves the PR head past `reviewed_head`, and a merge gate that binds the review to the head (Reeve parks any other head as `review-not-clean`, RV-1) would reject the last report. So review the pushed head before finishing. Run the review-ticket step via `run_step` with `review_pass: {review_pass}` (the run-wide counter from Step 3, one more than the last review-ticket call) and a `previous_findings:` section listing what this feedback pass pushed: each 4b fix pass's `applied_findings:` as reported, and one line per commit since the reviewed head from `git log --format='- %h %s' {reviewed_head}..HEAD`. The reviewer posts a delta report whose handshake `head:` is the commit it read. Then:
  - `clean` → read the PR head again as in 4e. If the report's `head:` equals it, record it as `reviewed_head` and continue to Step 5: CI and the review threads already settled on this head in 4c, and the review posts a comment without pushing. A missing `head:`, a different head, or a failed read → **route-and-stop** (stage = `review-ticket`, reason: "re-review after a late push read {head, or no head}, but the PR head is {sha}").
  - `needs-human` → **route-and-stop** (stage = `review-ticket`).
  - On the last feedback pass (this pass is number `max_feedback_passes`), send `last_feedback_pass: true` with this re-review: under `fix-now` it then lists `[fix-now]` items as `too late: found on the last feedback pass` follow-ups, which Step 6 files, and returns `clean` unless a CRITICAL finding or missing AC remains (contract §11). `fixable-findings` on the last feedback pass → **route-and-stop** before any fix pass (stage = `review-ticket`, reason: "late-push re-review found fixable findings on the last of {max_feedback_passes} feedback passes: {findings}"), since a fix pushed now could get no CI run or bot review. Nothing is fixed or pushed.
  - `fixable-findings` with feedback passes left → run the Step 3 fix loop (items 1 to 5) on this report, continuing its pass count, so only the fix passes left under `max_review_fix_passes` remain. With none left → **route-and-stop** (stage = `review-ticket`, reason: "late-push re-review found fixable findings and no review fix passes remain: {findings}"). When the loop ends `clean`, its fix push has had no CI run or bot review yet, so return to the top of Step 4 for the next feedback pass.

Each 4f follows a feedback pass that pushed, so a run makes at most `max_feedback_passes` late-push re-reviews, plus the fix loop's re-reviews under `max_review_fix_passes`; there is no separate limit. Whenever a limit stops the run while the PR head is ahead of `reviewed_head`, the run parks. It never finishes on a stale review.

**4g. Keep the PR description true.** Once the loop ends, before Step 5, when `described_head` is none or differs from the PR head (a push in Step 2b, 3, 4a, 4b, or 4c moved it), or a step reported other failures, read `${CLAUDE_PLUGIN_ROOT}/skills/pr/refresh-description.md` and run its check from `described_head` (from `origin/{BASE_BRANCH}` when it is none). Its other failures are the run's `follow_ups` items that start with `other failures: ` (from the work step or a fix pass, work-ticket Step 6). It lists the commits since, and when one makes a line of the description false or adds a change it does not mention (a file outside the ticket's scope, a test touched, a follow-up no longer needed), or the description names no line for an other failure, edits only those lines with `gh pr edit {PR_NUMBER} --body-file -`. This skill makes the edit, as it posts its own PR comments: a fix pass runs no `gh pr` command, and the push step never reads the description. Run it once here, however many pushes came before; a park runs it before the parked note instead (contract §4 step 5). Keep its one-line result for "Key autonomous decisions". A failed read or edit is never a park: the line says the description may be stale. An edit fires `pull_request.edited`, which can start checks again on the same head, so after an edit wait for CI once more exactly as 4c does, with the wait-key `{run_id}-desc`: `green` or `no-ci` goes on to Step 5, and so does `failed` when the pass was clean with red CI (4d) and the same checks failed; any other result is **route-and-stop** (step `ci-wait`, reason: "CI after the PR description edit: {status}: {reason}").

---

## Step 5: Finish the ticket

Only 4e (with the PR head still at `reviewed_head`) and 4f (with a clean re-review of the PR head) lead here, so the last clean review read the commit the gate will merge. Never run this step while the PR head differs from `reviewed_head`: that is a stale review, which Reeve parks as `review-not-clean`; route-and-stop instead (stage = `review-ticket`).

Run the finish-ticket step via `run_step` — `/ccmagic:finish-ticket` with the grounding block, plus a `ci_handoff: true` line when the pass was **clean with red CI** (4d), ending it with a `steps:` section (contract §2): the run record's `steps` array so far, every step invocation of this run in order with its status and reason, exactly as Step 6 will write it, as one line of JSON in a `~~~` fence. Its Step 3 sanity check is the **merge gate**: it merges only if the PR is mergeable, CI is green, and there are no unaddressed change-requests.

**Finish guard.** `ccm-finish-guard` reads that `steps:` section and refuses a run whose latest validate is not `done`, whose latest review-ticket is not `clean`, that ran work-ticket, pr-feedback, or a `base-sync` merge after its latest validate (RV-86), or that has a `base-sync` entry other than `done`. The plugin's PreToolUse hook runs it on your call that starts `auto-finish` and denies the call when it fails, and the finish agent runs it again first. A denied call names the rule: **route-and-stop** with the stage and reason the denial gives. Do not start the finish step again with a changed step list, and do not move the ticket yourself. The one exception is a denial for a missing or malformed `steps:` section (`steps-unreadable`): add the section and start the step once more.

- `done` with `reason` beginning `handed off to reeve` → the PR is open and nothing merged; the handshake carries `requested_state: {merge_handoff_state}`, which the after-step routine applies (a missing state parks the run there). Continue to Step 6 with outcome **handed-off**. With `ci_handoff: true` the finish step runs its merge gate with `--red-ci-handoff`, which reads the attribution again itself; when that refuses, it returns `needs-human` like any blocker.
- `done` otherwise → the PR merged; the handshake carries `requested_state: Done`, which the after-step routine applies. Continue to Step 6 with outcome **merged**.
- `needs-human` → the gate wasn't satisfied, or with `draft_until_finish: true` the PR could not be marked ready for review. It did **not** merge or hand off → **route-and-stop** (stage = `finish-ticket`, reason: its blockers). A reason starting `finish guard (` is the guard's refusal: route-and-stop with that reason, at stage `validate` for a validate rule and `review-ticket` for a review rule.

---

## Step 6: Post the run summary

Whatever the outcome, record it on the PR and the ticket so the unattended run leaves an audit trail.

**Follow-ups first, on every outcome.** Merged, handed off, or parked, the run files its follow-ups before it posts the summary or the parked note. A park decides only whether the PR merges, so route-and-stop runs this routine as its step 4 (contract §4), before it comments, and files exactly what a merged run would. A parked run then reaches this step only to emit its final status (contract §4 step 6): it skips the follow-up routine, since step 4 already ran it, and uses that step's results. Whenever the routine is entered again within one run, it reuses the ids this run already filed and files nothing a second time. Under `merge_owner: reeve` (Step 0's `config.merge_owner`) the run files no follow-up: read `${CLAUDE_SKILL_DIR}/follow-up-record.md` and follow *Under `merge_owner: reeve`* there in place of the filing rules below. Go through the run's follow-up list (every non-empty `follow_ups:` item from every step, including a `clean` review's optional items) and the items carried over from earlier runs (below). Before filing any item, collect what was already filed for the same work, then search for the item. Collect the Follow-ups sections and run records (`follow_ups` entries with a `ticket` id) of earlier run summaries on this PR and on this ticket; a retry after a park or a second run on the same ticket can raise the same finding again. Then search the team's open tickets for the item's follow-up key (below): Linear `list_issues` with `query`, `gh issue list --search`, or a JIRA text search in JQL. Also read the tickets related to this ticket and the ticket ids mentioned in comments on this ticket and PR: a human who filed an earlier note's item by hand made a ticket with no key line, or pasted the key the note printed. For each item decide one of:

- **file it**: on mcp, create a ticket in the same tracker and team (Linear `save_issue` in the ticket's `project` and related to `{TICKET-ID}`, `gh issue create`, or the Atlassian MCP) with a title and a description in one of the two shapes under *Follow-up descriptions* below, then list its ID. The key names the file and symbol (for example `AbuseManager.ipMatchesCIDR`) or the config key or route the item is about, one key per item. The same finding must produce the same key, so use the most specific stable identifier, never prose. Never file a follow-up as a sub-issue of another issue: no `parentId`, since a parent the run does not own (a spec change's parent, for one) can reach Done with an open child; or
- **already filed**: an earlier filed id from the collection above, an open ticket whose description holds the same `Follow-up key:` line or that plainly describes the same defect, or a ticket related to or mentioned on this ticket or PR that carries the key or clearly matches the item's one-liner. Do not file. List the item in the summary and the run record as already a ticket with that id, reason `already filed`. Comment on the existing ticket, "Also raised by run {run_id} on PR #{n} ({step}).", only when a step of this run raised the item; a carried-over item that is already a ticket gets no comment, so a rerun does not comment on old tickets again; or
- **don't file it**, with a one-line reason that starts with its kind: `already a ticket` (an ID the step named; list it as is), `duplicate of {item}` (another item in this list), `fixed later in this run: {commit or pass}` (also for a fix pass's `declined:` item that a later pass fixed after a re-review rejected the decline: `fixed later in this run: pass {n}`), `fixed since run {earlier run_id}` (a carried-over item, below), `too minor: {why}`, and under `finding_policy: fix-now` (contract §11) `optional suggestion: {why}` (a review item starting `optional:`, never filed) and `declined: not a defect: {why}` (a fix pass's `declined: not a defect:` item). These, with `already filed` and `kept by Reeve` (only under `merge_owner: reeve`), are the known don't-file reasons. Under `fix-now`, a review item starting `pre-existing:`, `out of scope:`, `needs a decision:`, `too large:`, `feature:`, or `too late:`, and a fix pass's other `declined:` items, are filed as usual; under `limited`, every review item is, as before 3.33.0.

If the search or the comment fails, that is not a park: file the item as in the first option and say in the summary that the duplicate search or the comment failed. If the create itself fails, that is not a park either: list the item as not filed with the reason `create failed: {error}`, go on with the next item, and let the run end as it would have.

**Carried over from earlier runs.** From the earlier run summaries and parked notes collected above, add to the run's follow-up list every item an earlier run left for a human to file: one listed under "To file" in its Follow-ups section or line, or a run record `follow_ups` entry with `ticket: null` whose `reason` starts with `to file` or `create failed`, or is none of the known don't-file reasons above (a run before 3.30.1 recorded a failed create's raw error as its reason). This holds for every run, a rerun that does not review again included: such a run raises no items of its own, and without this step what a parked run listed would never be filed. Keep the item's step, name the earlier run in the summary line (`from {step}, run {earlier run_id}`), and reuse the key and draft description the earlier note or record kept (the record entry's `key` and `description`, or the note's `<details>` draft), so the key matches and the description passes `ccm-followup-check` (with `--carried-over`, below, since a draft from before 3.31.0 is in the older change shape); derive them as for any other item only when the earlier run kept none. Then, in this order:

- **Drop what is already handled, with no comment.** An item a later summary lists as filed, or that the key search or the related and mentioned tickets show as filed, is `already filed` with that id. The same item carried from two earlier runs is one item, and the other copy is a duplicate.
- **Check it still holds.** Before filing a carried-over item, confirm the defect still exists at the current PR head, or at `origin/{base}` when the PR has merged: read the file and symbol its key names at that commit (`git show {sha}:{path}`) and check the item's claim against it. When the defect is gone, drop it with the reason `fixed since run {earlier run_id}`. When the check cannot settle it (the file moved, the claim is not about code), file it.
- **Under prompt-relay,** list a carried-over item "to file" again only when no note after the one that first listed it has listed it already, so an unfiled item is repeated once at most instead of on every rerun; one that was repeated is left out of the summary with nothing recorded.

**Follow-up descriptions.** A filed follow-up holds one finding: file each extra finding as its own item, or drop it with a reason as above, and never append it as "Low-priority also: ...". Every description opens with a line naming the PR and the step that raised it, and ends with exactly one line `Follow-up key: <key>`, its last line. Between them it takes one of two shapes:

- **Needs a decision** (the step could not choose between fixes, or the item ends in "needs a human decision"): write each open question as `**q1.** <question>` (then `**q2.**`, ...), each option on its own line as `- A: <option> (for: <reasons>; against: <reasons>)` (then `- B:`, ...; at least two), and one line `Recommended: X. <why>` naming one of the options. When the item gives its options and recommendation (contract §11, *Decision follow-ups*), use those: each option's cost is its `against:`, and the recommended option's `for:` is the `Recommended:` reason. Another option gets a `for:` only when the item states one; otherwise write it as `- B: <option> (against: <cost>)`. Never invent a `for:`. File it in the tracker's decision state instead of the default Backlog: Linear `Needs Decision` when the team has a state of that name (`list_issue_statuses`), a JIRA status of that name when the project's workflow has one; otherwise the default state, and the summary marks the item "needs a decision".
- **No open decision** (since 3.31.0, RV-175): the line right after the opener is `Goal: <one sentence>`, the outcome the ticket is for. Then a `## Change` section with the one chosen approach, naming the file in backticks (and the symbol) and what to do; a `## Out of scope` section with at least one line saying what the ticket does not cover (a neighboring case, a related cleanup, or `Nothing else in {file}.`); and a `## Acceptance criteria` section with at least one checkable list item (`- [ ] ...`). The opener's PR and the file `## Change` names are the ticket's context. Each criterion checks only what `## Change` changes (since 3.32.0): never something `## Out of scope` excludes, and never a whole-suite result that other known failures can block. For a flaky test the criterion names that test and its file: "`<test name>` in `<file>` passes on N consecutive runs of the full suite; failures in other tests are reported in the PR, not fixed." When the run files two or more follow-ups, check them against each other before filing: no ticket's criteria may depend on a file another of them changes. (RD-145 and RD-146 each asked for 20 clean runs of the full suite while the other's flaky test was still in it, so each session had to fix the other ticket's file.)

```text
Raised by the review step on PR #42 (ENG-123).

**q1.** Should the auth guard cover GET /api/me?
- A: Intercept GET /api/me in the guard (for: one place enforces the rule; against: one more check per page load)
- B: Reword the rule to exclude GET /api/me (for: no code change; against: the route stays unguarded)
Recommended: A. The guard already covers every other route.

Follow-up key: AuthGuard.canActivate
```

```text
Raised by the review step on PR #42 (ENG-123).
Goal: An IPv4 CIDR rule with a prefix length over 32 matches no address.

## Change

`src/net/abuse.ts`: make `AbuseManager.ipMatchesCIDR` reject a prefix length over 32 instead of matching every address.

## Out of scope

- IPv6 rules, which `AbuseManager.ipMatchesCIDR` does not parse.

## Acceptance criteria

- [ ] `ipMatchesCIDR("10.0.0.1", "10.0.0.0/33")` returns false, and a test covers it.

Follow-up key: AbuseManager.ipMatchesCIDR
```

Before filing, pass each description to the checker on stdin, as its own Bash call:

```bash
"${CLAUDE_PLUGIN_ROOT}/bin/ccm-followup-check" <<'CCM_FOLLOWUP_EOF'
{the description, verbatim}
CCM_FOLLOWUP_EOF
```

Write the description's lines and the closing `CCM_FOLLOWUP_EOF` line at the start of the line. Its `shape` is `decision` or `change`. For a carried-over item whose draft description you reuse as the earlier run kept it, add `--carried-over` (`"${CLAUDE_PLUGIN_ROOT}/bin/ccm-followup-check" --carried-over <<'CCM_FOLLOWUP_EOF'`): a draft from before 3.31.0 has no `Goal:` line and no `## Out of scope` section, and with the flag it passes with an `old-shape` warning (`old_shape: true`), so it is filed as it is and its key still matches; a draft from before 3.32.0 whose criterion asks for a whole-suite result with no file passes the same way, with a `criteria-whole-suite` warning. Never pass the flag for a description this run wrote. Exit 1: rewrite the description to clear each of its `problems`, and check again. If it still fails, file it as it is and name the remaining rules in the summary; a failed check is never a park.

<!-- ccmagic:spec-only -->
**Only when the grounding block has a `spec:` section.** Also collect the follow-ups filed on the change's other tickets (the sub-issues of the change's parent ticket) and on their PRs, since the sections and the archive ticket of one change tend to find the same defects.
<!-- /ccmagic:spec-only -->

Under prompt-relay there is no create API, so list every item (carried-over ones as above) under "to file" for a human, with the record reason `to file: no create API under prompt-relay`, its key, and its draft description in the shape above, checked with `ccm-followup-check`, so a human can paste it as it is. That is the only case an item is listed "to file": under mcp every item is filed, already filed, or not filed with a reason, whatever the outcome. Every item appears in the summary's Follow-ups section (or the parked note's Follow-ups line), and every item without a ticket shows its `Follow-up key:`; "none" is correct only when the list is empty.

````markdown
## 🤖 Autonomous run summary — {TICKET-ID}

**Outcome:** {✅ Merged into `{base}` | 🔁 Handed off to Reeve, awaiting merge{, CI red: {attribution reason}} | 🅿️ Parked — needs human}
**PR:** {pr_url}
**Run:** {run_id}
**Requested state:** {Done | merge_handoff_state | needs_human_state} *(prompt-relay only — omit under mcp)*

### What ran
- Classified as **{class}**, branched, implemented, opened the PR.
- Review: {clean first pass | N CRITICAL findings fixed and re-reviewed}{; re-reviewed after a late push in feedback pass P}.
- PR feedback: {P} pass(es) — applied {A}, declined {D}, deferred {F}.
- Finish: {merged with {squash|merge commit} | handed off to reeve{ with CI red, not attributable to this PR} | gate not satisfied}.

### Key autonomous decisions
- {classification + reasoning}
- {any minor implementation choices made instead of asking}
- {out-of-scope changes flagged, if any}
- {Step 4g's result when it edited or failed: "PR description: updated for {sha7, ...}" or "PR description may be stale{ after {sha7}}: {why}"}
- {a validate `done` that recorded a local test failure: "Local tests failed and passed on rerun: {files}" or "Local tests failed, CI passed on {sha7}: {files}"}
- {v1 fallback only: "Run record fell back to version 1: {fallback_reason}"}

### Follow-ups
- Filed: {ticket id}: {one-liner} (from {step}{, run {earlier run_id} for a carried-over item})
- Not filed: {item} (from {step}; Follow-up key: {key}): {reason}
- To file (prompt-relay only): {item} (from {step}; Follow-up key: {key})
- Kept by Reeve (`merge_owner: reeve` only): {item} ({kind}{, {severity}}; from {step}; Follow-up key: {key})
- {after each item left for a human to file (to file, or create failed): its draft description in a `<details><summary>Draft</summary>` block, ending in its `Follow-up key:` line}
- {or "none" when no step reported a follow-up}

### Visual check
- {V1}: {met | not met}: {why} ([screenshot]({url}))
- {or "not run: {no visual criteria | no harness | harness invalid: {rule} | harness could not start: {reason} | timed out}"}
Judged head: {judged_head}

### UAT checklist
- [ ] {visual criterion, verbatim} ({why it is here: no harness | harness invalid: {rule} | harness could not start: {reason} | timed out | changed after the visual check})
- {or "none"}

### If parked
**Waiting on:** {the reason}. Nothing was merged. Resolve it, then re-run `/ccmagic:auto-ticket {TICKET-ID}`.

### Run record
```json
{"ccmagic": {"version": 2, "run_id": "{run_id}", "ticket": "{TICKET-ID}", "repo": "{owner/name}", "pr": {pr_number or null}, "head_sha": {"<PR head SHA>" or null}, "outcome": "{merged | handed-off | parked}", "classification": "{class}", "merge_owner": "{self | reeve}", "review_passes": {n}, "feedback_passes": {n}, "ci_attempts": {n}, "findings": {"critical": {n}, "high": {n}}, "steps": [{"step": "base-sync", "status": "done", "reason": "merged origin/main at {sha7} into {branch} ({n} commits behind)"}, {"step": "work-ticket", "status": "done"}, {"step": "review-ticket", "status": "clean"}, {"step": "validate", "status": "needs-human", "reason": "{one line}"}, {"step": "validate", "status": "done"}, {"step": "finish-ticket", "status": "done", "reason": "handed off to reeve; PR #12 awaiting merge"}], "follow_ups": [{"item": "{short description}", "step": "review-ticket", "ticket": "{id or null}", "reason": "{why not filed, or null}", "key": "{follow-up key}", "kind": "{kind or null}", "severity": "{severity or null}"}]}}
```
````

**UAT checklist.** In Step 0, after fetching the ticket, list its visual criteria (contract §4): each acceptance criterion that asks for a screenshot or names a visible UI state, copied verbatim. On a tests ticket (a `reeve:acceptance` block) take them only from the block's own "Acceptance criteria", never from its "Criteria to test" (contract §10). Until a check runs them, each goes on the UAT checklist with the note `no harness`. With `visual_checklist: off`, the section reads "none" and the criteria are dropped. The checklist is part of the summary, so it reaches the PR and the ticket wherever the summary does, the parked note included.

**Head drift.** Only when the visual step's last report was `harness: ran` (otherwise `judged_head` is `none`), compare its `judged_head` with the PR head read for the run record: `git diff --name-only {judged_head} {head_sha}`. If any changed path is outside tests and docs (a test or doc path has a segment `test`, `tests`, `__tests__`, or `spec`, or a file name containing `.test.`, `.spec.`, or `_test.`, or lies under `docs/`, or ends in `.md`), say so under Visual check (`the PR head is now {sha}; {n} files changed since the check`) and put every visual criterion on the UAT checklist with the note `changed after the visual check`. The check is not run again.

`steps` lists every sub-skill invocation of this run in order, one entry each, with the handshake `status` it returned; include `reason` whenever the sub-skill emitted one. Repeated review passes are separate entries, and each fix pass is a `work-ticket` entry whose `reason` starts with `fix pass {n} ({fix_source})`. Two kinds of entry come from this skill itself, in the order they happened: a `base-sync` entry, status `done`, for each merge of the base (`${CLAUDE_SKILL_DIR}/base-sync.md`), and, on a park this skill decided, the one needs-human entry contract §4 names (for example `{"step": "ci-wait", "status": "needs-human", "reason": "PR has merge conflicts with its base, so CI cannot run: ..."}`), so the record always names the step and reason that parked the run. `review_passes` is the total number of review-ticket calls in the run, 4f re-reviews included: the final `review_pass`, or 1 when there was no re-review. `follow_ups` has one entry per item on the run's follow-up list, carried-over items included (empty array when there were none; under `merge_owner: reeve` only real findings, as `${CLAUDE_SKILL_DIR}/follow-up-record.md` says), on every outcome, a park included: `ticket` is the filed ID (or the existing ticket's ID for "already filed") or null, `reason` says why it wasn't filed (null when filed), and `key` is the item's follow-up key. An entry left for a human to file (reason `to file` or `create failed`) also carries `description`, its draft description as one JSON string, after `key`, so a later run files it unchanged. Every entry also carries `kind` (`pre-existing`, `out-of-scope`, `decision`, `too-large`, `feature`, or null for a dropped `optional:` or `not a defect` item) and `severity` (`critical`, `high`, `medium`, `low`, or null), after `key`, mapped from the item as `${CLAUDE_SKILL_DIR}/follow-up-record.md` says, on every run. `key`, `description`, `kind`, and `severity` are additive like the rest of `follow_ups`. The block is emitted on every outcome and under every transport. It is the machine-readable record an external gate reads, so its keys are fixed and must not be renamed; `follow_ups` was added in 3.13.0 as an additive key, and readers that don't know it ignore it.

<!-- ccmagic:spec-only -->
**Only when the grounding block has a `spec:` section.** The record carries one more key, `openspec`, as the last key inside `ccmagic`, right after `follow_ups`. On a spec ticket the record is the template above with that key added:

```json
{"ccmagic": {"version": 2, "run_id": "{run_id}", "ticket": "{TICKET-ID}", "repo": "{owner/name}", "pr": {pr_number or null}, "head_sha": {"<PR head SHA>" or null}, "outcome": "{merged | handed-off | parked}", "classification": "{class}", "merge_owner": "{self | reeve}", "review_passes": {n}, "feedback_passes": {n}, "ci_attempts": {n}, "findings": {"critical": {n}, "high": {n}}, "steps": [{"step": "base-sync", "status": "done", "reason": "merged origin/main at {sha7} into {branch} ({n} commits behind)"}, {"step": "work-ticket", "status": "done"}, {"step": "review-ticket", "status": "clean"}, {"step": "validate", "status": "needs-human", "reason": "{one line}"}, {"step": "validate", "status": "done"}, {"step": "finish-ticket", "status": "done", "reason": "handed off to reeve; PR #12 awaiting merge"}], "follow_ups": [{"item": "{short description}", "step": "review-ticket", "ticket": "{id or null}", "reason": "{why not filed, or null}", "key": "{follow-up key}", "kind": "{kind or null}", "severity": "{severity or null}"}], "openspec": {"change": "{spec.change}", "section": {spec.section: a number, or "archive"}, "tasks_done": [{"task id", ...}]}}}
```

`change` is the `spec:` section's `change`, and `section` its `section`: a JSON number for a section, the string `"archive"` for the archive ticket. `tasks_done` is the run's `tasks_done` from Step 1 as JSON strings, `[]` when the work step reported none or emitted no `tasks_done:` line, and always `[]` for the archive. The record stays `"version": 2`; a version 1 fallback record carries the key in the same place. The key is additive like `follow_ups`, and readers that don't know it ignore it. The parked note's record (contract §4) carries the same key. A parent ticket (`section: parent`, which the work step parks before any work) gets no `openspec` key: its record is the ordinary template, since Reeve accepts only a number or `"archive"` as `section` and drops a whole record that carries anything else.
<!-- /ccmagic:spec-only -->

<!-- ccmagic:plain-delta -->
**Only when the base has `openspec/specs/` and the grounding block has no `spec:` section.** When the run has a PR, set the run's `spec_delta` from the PR head before writing the record, whichever run made the archive: run `git fetch origin {BASE_BRANCH}`, then, each as its own Bash call,

```bash
"${CLAUDE_PLUGIN_ROOT}/bin/ccm-spec-delta" record {head_sha} origin/{BASE_BRANCH}
```

with `{head_sha}` the record's `head_sha` (the bare name `ccm-spec-delta` only when the path form is not found or is denied). When its `spec_delta` names a folder, that folder is the run's `spec_delta`, whatever the work step reported: a run that resumed a branch whose archive an earlier attempt made, and archived nothing itself, still names it (RD-42), since Reeve's gate reads only the record bound to the current head. When `touches_openspec` is `false`, or the call fails, keep the value from Step 1 (on a failure, say so under "Key autonomous decisions"). When `touches_openspec` is `true` and `spec_delta` is `null`, keep the value from Step 1 and put the script's `detail` under "Key autonomous decisions": the PR changes `openspec/` without adding exactly one archive folder, which the finish step's scope check refuses.

When the run then has a `spec_delta`, the record carries one more key, `spec_delta`, as the last key inside `ccmagic`, right after `follow_ups`:

```json
{"ccmagic": {"version": 2, "run_id": "{run_id}", "ticket": "{TICKET-ID}", "repo": "{owner/name}", "pr": {pr_number or null}, "head_sha": {"<PR head SHA>" or null}, "outcome": "{merged | handed-off | parked}", "classification": "{class}", "merge_owner": "{self | reeve}", "review_passes": {n}, "feedback_passes": {n}, "ci_attempts": {n}, "findings": {"critical": {n}, "high": {n}}, "steps": [{"step": "base-sync", "status": "done", "reason": "merged origin/main at {sha7} into {branch} ({n} commits behind)"}, {"step": "work-ticket", "status": "done"}, {"step": "review-ticket", "status": "clean"}, {"step": "validate", "status": "needs-human", "reason": "{one line}"}, {"step": "validate", "status": "done"}, {"step": "finish-ticket", "status": "done", "reason": "handed off to reeve; PR #12 awaiting merge"}], "follow_ups": [{"item": "{short description}", "step": "review-ticket", "ticket": "{id or null}", "reason": "{why not filed, or null}", "key": "{follow-up key}", "kind": "{kind or null}", "severity": "{severity or null}"}], "spec_delta": "{spec_delta: none, or openspec/changes/archive/<folder>}"}}
```

`spec_delta` is the string `none` or the archive folder's path, exactly as the work step reported it (`openspec/changes/archive/2026-10-13-bmc-430-fix-expiry`). For a requirements approval's archive ticket it is the archived change's folder (`openspec/changes/archive/2026-10-23-<change>`), and the record still has no `openspec` key (contract §3). Reeve's gate checks it against the archive folder the PR carries. The record stays `"version": 2`; a version 1 fallback record carries the key in the same place. The key is additive like `follow_ups`, and readers that don't know it ignore it. A run that parked before the work step decided, with no PR or a PR head that carries no archive folder, has no `spec_delta`, and its record leaves the key out. The parked note's record (contract §4) carries the same key. The Bash guard hook (`hooks/pre-tool-use-guard.sh`) now enforces this: it runs the same record check on any `gh` post of a version 2 record without an `openspec` key, and denies the post when the script names an archive folder that the record's `spec_delta` leaves out or contradicts.
<!-- /ccmagic:plain-delta -->

**Only when the run handed off with red CI** (Step 4d). The record carries one more key, `ci`, as the last key inside `ccmagic`: `"ci": {"status": "failed", "handed_off": true, "checks": ["{failed check name}", ...], "reason": "{attribution.reason, one line}"}`. The red CI is recorded here and never as a step status, and no step entry is added for it: Reeve's gate parks `run-overrode-verdict` on a step that returned `needs-human` or `fixable-findings` and was never resolved, and its parser drops keys it does not know. Reeve reruns the failed Actions jobs once, or waits while the base fails the same check, before it parks `ci-red` (RV-160). The key is additive like `follow_ups`; every other record leaves it out.

`version: 2` binds the record to what it describes, and Reeve treats a record whose binding doesn't match the PR it located as no record at all (RV-1). A version 2 record carries `repo`, `pr`, and `head_sha` on every outcome, never omitted (the one exception is the version 1 fallback below):

- `ticket`: the ticket ID exactly as `ccm-context` resolved it in Step 0 (`ENG-123`, or the GitHub issue number).
- `repo`: `owner/name` of the repository the PR is in: the `github_repo` config value when set, else the output of `gh repo view --json nameWithOwner --jq .nameWithOwner`. Never `null`.
- `pr`: the PR number as a JSON number, or `null` when the run stopped before opening one.
- `head_sha`: the PR's head as GitHub reports it, read right before posting with `gh pr view {PR_NUMBER} --json headRefOid --jq .headRefOid` (the full 40-character SHA, never a short one, and not the local `git rev-parse HEAD`, which can differ from what the PR holds); `null` exactly when `pr` is `null`.

If `repo` or `head_sha` can't be read (a `gh` error), write the record at `"version": 1` without `repo` and `head_sha`, and add `"fallback_reason": "<one line>"` right after `"run_id"`: a v1 record is still read, while a v2 record with a missing or malformed binding is not. The reason names the command that failed and the first line of its error, for example `"fallback_reason": "gh pr view 12 --json headRefOid failed: HTTP 502: Bad Gateway"`, with both separated by `; ` when both reads failed. Keep it to one line: collapse newlines, escape `"` and `\` for JSON, drop anything that looks like a token or credential, and write dashes as plain hyphens (never an em or en dash). The same line goes under "Key autonomous decisions" as `Run record fell back to version 1: {fallback_reason}`, so the run's final message (the summary, the parked note, and under prompt-relay the relayed message) says why. `fallback_reason` never appears on a version 2 record.

**Idempotency guard:** before posting to any surface, list its existing comments (`gh pr view {PR_NUMBER} --json comments --jq '.comments[].body'` for the PR; the tracker's comment list for the ticket) and **skip that surface** if a `🤖 Autonomous run summary` comment carrying this `run_id` already exists. Re-running Step 6 **within a single orchestrator context** — the same forked run reaching this step more than once — must never double-post. (Any fresh invocation of `/ccmagic:auto-ticket` — including a restart after a crash — mints a new `run_id` in Step 0 and posts its own summary; that is intentional — each run leaves its own audit trail.)

Post every PR comment with the body on stdin through a quoted heredoc, which passes it through unexpanded:

```bash
gh pr comment {PR_NUMBER} --body-file - <<'CCM_SUMMARY_EOF'
{the summary above, verbatim}
CCM_SUMMARY_EOF
```

Never write the summary to a temp file first: a session with narrow Bash grants refuses a write under `/tmp`, and this skill can't delete a file from the repo, so it would be left in the working tree.

- **Merged or handed-off (mcp transport)** → post the summary as a PR comment and a ticket comment, then report the final status to the user. The ticket comment takes the place of `finish-ticket`'s closing or hand-off comment, which the finish step leaves in its report instead of posting (contract §8); fold its "Summary of changes" into "What ran".
- **Parked (mcp transport)** → the summary is folded into the parked-comment posted by route-and-stop (contract §4); don't double-post.
- **Under prompt-relay (contract §7)** → do **not** attempt a ticket comment (there is no Linear API in the environment).
  - **Merged or handed-off** → still post the summary as a PR comment via `gh`, then emit that same summary as this skill's **own final top-level output**, ending with the delimited final-message block (the `=== FINAL MESSAGE TO RELAY (reproduce verbatim) ===` / `=== END FINAL MESSAGE ===` wrapper, contract §7). Carry the intent line `Requested state: Done` (merged) or `Requested state: {merge_handoff_state}` (handed-off) — sourced from the step handshakes' `requested_state:` fields (contract §3) — and any "Follow-ups to file" list into that summary.
  - **Parked** → route-and-stop has already produced the parked note and posted it to the PR (contract §4, prompt-relay branch); emit that same note as the single top-level final message, wrapped in the same delimiters.
  - *Why this shape:* only the orchestrator's top-level output is relayed to the tracker — per-step subagent output stays internal — so the summary must be **this** skill's final message, not a sub-skill's.

---

## Route-and-stop

The single early-exit routine, defined in `${CLAUDE_SKILL_DIR}/autonomous-contract.md` §4. In short: **do not merge**; move the ticket to `needs_human_state` (fall back to `needs_human_label` if the state doesn't exist); file the follow-ups (Step 6 *Follow-ups first*, contract §4 step 4), so the note lists filed ids or a reason per item; comment the exact reason on the PR **and** the ticket using the parked-comment template; emit a clear final status; exit. Call it, with the failing stage and the sub-skill's `reason`, at every `needs-human`, at the feedback-pass cap, and whenever CI/validation can't be made green within bounds.

**A park this skill decides is a step in the record.** When the reason is this skill's own (a cap, the CI wait, a fix-pass check, a stale head, the finish guard, a missing hand-off state, a failed base sync) rather than a step's `needs-human` passed on, first append one entry to the run record's `steps`: `{"step": "{name}", "status": "needs-human", "reason": "{the reason}"}`, with the step name contract §4 lists for that stop. A park on a step's own `needs-human` adds nothing, since that step's entry already says why.

Every run ends in exactly one of these states:

| Outcome | Meaning |
|---------|---------|
| **merged** | PR merged, ticket Done, summary posted. |
| **handed-off** | PR open, ticket in `merge_handoff_state`, summary posted. Only with `merge_owner: reeve`. |
| **parked-needs-human** (run record `outcome`: `parked`) | Not merged, ticket in `needs_human_state` (or labeled), reason posted. |

There is no stalled outcome. Never hang waiting for input.

---

## Error handling

| Situation | Action |
|-----------|--------|
| No tracker available / not connected | Stop and tell the user (setup error, not a parkable ticket). |
| Ticket ID can't be resolved | Exit cleanly with a message requesting a ticket ID — don't wait for input (setup error, not a parkable ticket). |
| Ticket not found | Stop (Sacred Rule). |
| Prompt-relay: ticket content missing from invocation | Stop and say so (a prompt-relay setup error, not a parkable ticket). |
| A sub-skill emits no handshake (crash/tool error) | Treat as `needs-human` → route-and-stop with reason "{skill} produced no handshake". |
| `work-ticket` → `needs-human` | route-and-stop (stage `work-ticket`). |
| `review-ticket` → `needs-human`, or `fixable-findings` unresolved after the bounded loop | route-and-stop (stage `review-ticket`). |
| visual step → `needs-human`, or a visual fix pass fails | route-and-stop (stage `visual`). |
| visual step returns no report, or one without `harness:` or `visual_results:` | Not a park: `harness: could-not-start: visual step returned no report`; take the harness down (Step 2b item 2), put the criteria on the UAT checklist, continue to Step 3. |
| A fix pass on the work step (Step 2b, 3, or 4b) returns `needs-human`, does not report an item it was sent, commits or switches branch, or changes no files | route-and-stop (stage `visual`, `review-ticket`, or `validate`); nothing from that pass is pushed, and the parked comment lists the uncommitted files it left. |
| The branch's history does not contain `origin/{base}` at the start of the run | Step 0 item 0 merges it in before config is read. A clean merge goes on; a conflicting one is aborted, config is read from `origin/{base}`, and Step 0b resolves it with one conflict fix pass or parks (`base-sync.md`). |
| `ccm-ci-status` says `conflicting` | The first time: merge the base, resolve any conflict with one fix pass, validate, push, wait for CI again, re-review (Step 4c, `base-sync.md`). After that, or when the merge fails → route-and-stop (step `ci-wait`). A conflict fix pass that fails is undone with the `abort` mode of `ccm-base-sync` (a reset to the HEAD before the merge) before the park; if even that fails, the next run's `sync` undoes it before any work. |
| `validate` → `needs-human` whose reason starts with `environment:` (missing Node dependencies that `ccm-validate` could not install), or does not start with `failed:` (a crash, no handshake) | route-and-stop (stage `validate`) without a fix pass. |
| `validate` → `needs-human` whose reason starts with `failed:`, however environmental the failure looks | Step 4b's fix passes, then route-and-stop if validation still fails. Never go on to finish. |
| A failed test check whose files pass when `ccm-validate` reruns them, or that fails again while CI passed on the same pushed, clean head (untracked sandbox files do not count, RV-227; `ccm-validate` with `--ci-confirm` says `ci-green`) | Not a park: validate returns `done` naming the files (RV-166), and the run goes on to 4c. A rerun that fails with CI red, absent, still running at the bound, or not yet run on the head (unpushed or uncommitted code) stays `failed:`. |
| `ccm-finish-guard` refuses the finish step (the hook denies the `auto-finish` call, or the finish step returns `finish guard (...)`) | route-and-stop (stage `validate`, `review-ticket`, or `base-sync`, as the denial names); nothing is merged or handed off. |
| `pr-feedback` → `needs-human` (genuine reviewer tie) | route-and-stop (stage `pr-feedback`). |
| Local `/ccmagic:validate` can't be made green within the bounded attempts | route-and-stop (reason: validation failures). |
| CI never settles within `ci_timeout_minutes` (watch loop cap) | route-and-stop (step `ci-wait`, reason: CI timeout). |
| Feedback-pass cap hit still not clean | route-and-stop (reason: remaining threads / red CI). |
| Red CI under `merge_owner: reeve`, no open threads, and `ccm-ci-status` with `--attribute` says `not-attributable` on the head validate passed on | Not a park: the pass is clean with red CI (4d); finish hands off with `ci_handoff: true` and the record's `ci` key. |
| Step 4 pushed after the last clean review (4a or 4b) | Re-review the pushed head (4f). A stale review never reaches finish: a clean re-review of another head, an unreadable PR head, or findings with no review fix or feedback passes left → route-and-stop (stage `review-ticket`), before any fix is pushed. |
| Step 4g cannot read or edit the PR description | Not a park. Say under "Key autonomous decisions" that the description may be stale (after the commit that needed the edit, when the edit failed), and continue. CI that does not settle green after an edit is route-and-stop (step `ci-wait`, Step 4g). |
| `finish-ticket` merge gate not satisfied | It returns `needs-human` and does not merge → route-and-stop (stage `finish-ticket`). |
| `requested_state: {merge_handoff_state}` and no state of that exact name exists | route-and-stop (stage `finish-ticket`); nothing was merged on the hand-off path. |
| Any other tracker write fails (In Progress, In Review, Done, PR link, follow-up ticket), on any outcome, a park included | Not a park. Say what failed in the summary and continue; an unfiled follow-up is listed with `create failed: {error}` as its reason, and the next run on the ticket files it (Step 6, *Carried over from earlier runs*). A failed duplicate search or "also raised by" comment is the same: file the follow-up anyway and note the failed search. |
| A step reports it has no `ticket_content` | Treat as a setup error of this skill: the grounding block must always carry it (Step 0 item 5). Fix the block and re-run the step once; if it still fails, route-and-stop. |
| `route-and-stop` can't move state (no matching state) | **mcp:** apply `needs_human_label`, leave state unchanged, still post the comment (contract §4). **prompt-relay:** contract §4's prompt-relay branch applies — no state/label writes; PR comment + relayed parked note. |

---

## Notes

- **Backlog selector (future).** This skill is deliberately single-ticket: give it a ticket, it drives that ticket. A future backlog-triage/selector skill can call `/ccmagic:auto-ticket {ID}` once per chosen ticket; nothing here assumes it is the top of the stack. Do not build the selector here.
- **Headless harnesses.** A headless harness that injects the ticket into the invocation and relays the session's final output back to the tracker is supported via the **prompt-relay transport** (contract §7): it engages when no Linear MCP is available to the session (with ticket content supplied in the invocation), tracker writes collapse to the single relayed final message, and the GitHub/PR half of the cycle runs on `gh` as usual. Where a hosted Linear MCP *is* present (e.g. Cyrus), runs use the `mcp` transport by default and fall back only during the brief session-start connect window. Deployment prerequisites and the required prompt template live in `docs/cyrus-deployment.md`.
- **Additivity.** This skill only ever invokes sub-skills in autonomous mode; it never alters their interactive paths.
