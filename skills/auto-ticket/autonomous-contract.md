# Autonomous Contract

The shared contract `/ccmagic:auto-ticket` uses to drive the ticket-lifecycle skills unattended. Every sub-skill's "Autonomous mode" section is written against this contract, so the orchestrator and the skills it calls agree on how to signal, hand off results, and park work.

---

## 1. The autonomous signal

A sub-skill enters autonomous mode when the first present signal (in priority order) resolves truthy:

1. `--autonomous` in the skill arguments.
2. An `autonomous: true` line in the **grounding/context block** the orchestrator prepends when invoking the skill.
3. `autonomous: true` in `ccmagic.local.md` frontmatter — the project file `.claude/ccmagic.local.md` first, then the user file `~/.claude/ccmagic.local.md` (see §5 for the full config precedence).

`/ccmagic:auto-ticket` always drives sub-skills via signal **#2** (the grounding block), which also marks the sub-skill as **orchestrated** — meaning the orchestrator, not the sub-skill, owns parking on a `needs-human` outcome.

## 2. The grounding block

The orchestrator prepends this block to the arguments of **every** sub-skill invocation. Sub-skills read `autonomous: true` to switch modes, and may reuse `tracker` / `transport` / `ticket` to skip re-resolution:

```
AUTONOMOUS RUN CONTEXT
autonomous: true
orchestrator: auto-ticket
run_id: {short id}
tracker: {linear | github | jira}
transport: {mcp | prompt-relay}
ticket: {TICKET-ID}
ticket_url: {url}
pr: {PR number/url, once known}
base_branch: {base}
needs_human_state: {value}
needs_human_label: {value}
merge_owner: {self | reeve}
merge_handoff_state: {value}
draft_until_finish: {true, only when config sets it; absent otherwise}
max_feedback_passes: {n}
finding_policy: {fix-now | limited}
review_pass: {n, only on re-reviews (Step 3 fix loop, Step 4f late push); absent on the first review pass}
fix_pass: {n, only on a fix pass of the work step (Step 0b, 2b, 3, 4b, or 4c); absent otherwise}
fix_source: {review | validate | visual | conflict, only with fix_pass}
visual_round: {n, only to the visual step (Step 2b): 1 on the first round, up to 3}
last_feedback_pass: {true, only to Step 4f's late-push re-review on the last feedback pass; absent otherwise (§11)}
ci_handoff: {true, only to the finish step, and only when Step 4d found the pass clean with red CI; absent otherwise}
```

`finding_policy` comes from config (§5, default `fix-now`) and is on every grounding block; the review step, the work step's fix pass, and the pr-feedback step act on it (§11).

`merge_owner` and `merge_handoff_state` come from config (§5) with defaults `self` and `Awaiting Merge`; only `finish-ticket` acts on them. `ci_handoff: true` (RV-165) tells the finish step that CI is red and the orchestrator found no failure attributable to the PR (`ccm-ci-status` with `--attribute`); the finish step runs `ccm-merge-gate` with `--red-ci-handoff`, which checks the attribution again and takes it only under `merge_owner: reeve`, and hands off with CI red. It never lets a run merge.

`draft_until_finish: true` comes from config (§5, default `false`). With it, the work step opens the PR as a draft (`gh pr create --draft`), and only the finish step marks it ready for review (`gh pr ready`), after its merge gate passes and before it merges or hands off (`finish-ticket` Step 5b). A reviewer that triggers on GitHub's `ready_for_review` event then runs once, on the head the run finishes with, instead of on every push. A run that parks leaves the PR a draft. If marking it ready fails, the finish step returns `needs-human` and neither merges nor hands off.

The block always carries the ticket content, on every transport. The orchestrator fetches the ticket once in its Step 0 (under prompt-relay it takes the content from the invocation instead, §7) and appends a `ticket_content:` section:

```
ticket_content:
~~~
{title}

{description, as written}

{acceptance criteria, as written, when the tracker keeps them in a separate field}
~~~
```

The `~~~` fence is deliberate — issue bodies routinely contain backtick fences, so tildes keep the ticket body from prematurely closing the block. Copy the text as written; do not summarize it, because the step agents parse acceptance criteria out of it. Sub-skills in an orchestrated run read the ticket from this section **instead of** fetching it (§8).

<!-- ccmagic:spec-only -->
**Only when the ticket is a Reeve spec ticket.** When the orchestrator's Step 0 finds a well-formed `reeve:spec` block in the description (`ccm-spec-block` prints a non-null `spec`), it appends a `spec:` section after `ticket_content:`. No other ticket gets one, and every rule that names the `spec:` section applies only when it is there:

```
spec:
  repo: {owner/name}
  change: {change name}
  section: {a section number, archive, or parent}
  tasks: {the block's task ids, comma-separated; omitted when there are none}
```

The work step checks it against the checkout before any work, implements only that section's tasks (or runs the archive procedure), and emits a `tasks_done:` line (§3); the finish step checks the branch's OpenSpec files again before the merge or hand-off; the run record gains an `openspec` key. The `tasks:` line is not the source of the work: the section's tasks are read from `openspec/changes/{change}/tasks.md` in the checkout.
<!-- /ccmagic:spec-only -->

`review_pass:` appears only when the orchestrator re-invokes `review-ticket`: inside its Step 3 fix loop, or in its Step 4f re-review after a late push (a push in Step 4a or 4b after the last clean review). It is 2 on the first re-review and counts up across the run. `review-ticket` uses it to switch to a delta report (see its *Autonomous mode*); all other sub-skills ignore it. On those re-invocations the orchestrator also appends a `previous_findings:` section to the grounding block: a short fenced list of the findings the work step's fix pass just applied (its `applied_findings:`, id/title and file per finding), so the fresh review subagent knows exactly what to verify as fixed. On a late-push re-review the list holds each Step 4b fix pass's `applied_findings:` and one `- {short sha} {subject}` line per commit pushed since the last clean review:

```
previous_findings:
~~~
- {id/title}: {file}
- {id/title}: {file}; invariant test: {test file and name}
~~~
```

The `invariant test:` suffix appears only for a security or invariant finding fixed under §9; the reviewer checks that the test states the invariant and passes, and does not re-derive the invariant from scratch. The list is the `applied_findings:` section the work step's fix pass reported (below), copied as reported.

**Visual check.** When the ticket has visual criteria (§4) and the repository has a harness, the orchestrator's Step 2b runs the visual step (`auto-visual`) with `visual_round:` and a `visual_criteria:` section, one line per criterion, copied verbatim. Only the visual step receives either:

```
visual_criteria:
~~~
- V1: {criterion, verbatim}
- V2: {criterion, verbatim}
~~~
```

A visual fix pass carries `fix_source: visual` and a `findings_to_fix:` section with one item per unmet criterion (`V{n}: {criterion} | {why} | {screenshot path}`) or, for the harness's `failed-in-change`, one item `harness: {reason}`, whose id in `applied_findings:` is `harness`.

**Fix passes.** The orchestrator never edits code. When a review returns `fixable-findings` (its Step 3), the visual check finds an unmet criterion (its Step 2b), or local validation fails (its Step 4b), it runs the work step (`auto-work`) again as a **fix pass**: the grounding block carries `fix_pass:` and `fix_source:` and a `findings_to_fix:` section, and no `review_pass:` or `previous_findings:`:

```
findings_to_fix:
~~~
{review: each CRITICAL finding and fixable missing-AC item, and under finding_policy: fix-now each item the
 review marked [fix-now] (§11), copied from the review report as written, with its id, title, file and line,
 detail, systemic: enumeration, and Reproduction}
{validate: the validate step's failures: section as reported (§3)}
{conflict: one line per conflicted path, conflict: {path} | origin/{base} at {sha7}}
~~~
```

A **conflict fix pass** (`fix_source: conflict`) resolves a merge of the base into the branch that the `begin` mode of `ccm-base-sync` left in progress, at the orchestrator's Step 0b or 4c (`skills/auto-ticket/base-sync.md`). The work step follows `skills/work-ticket/base-conflict.md`: it keeps both sides' intent, adds no file, and leaves the resolution uncommitted; the orchestrator commits the merge with the `conclude` mode of `ccm-base-sync`, never the push step. A conflict a human must decide is a `needs-human` whose `reason` starts `merge conflict with origin/{base} in {path}:`. Each entry point runs at most one conflict fix pass in a run, and none counts against `max_review_fix_passes`.

On a fix pass `work-ticket` skips its Steps 2 to 4 and follows its *Fix pass* section in place of Steps 5 to 8: it stays on the PR's branch, applies only the listed items (a `systemic:` finding as a class, a security or invariant finding under §9), runs the narrowest tests that cover them, and leaves the changes **uncommitted**. It does not re-implement the ticket, commit, push, or open a PR: the orchestrator's push step is the one commit and push of the pass, and it runs only after a `done`. All other sub-skills ignore the fix-pass keys. The orchestrator checks the git state around each fix pass (its Step 3, *Fix-pass git check*) and parks a pass that committed, switched branch, or changed no files.

The push step's grounding block after a fix pass may carry a `commit_notes:` section, copied from the fix pass's report (§3); only `push` reads it.

The finish step's grounding block ends with a `steps:` section: the run record's `steps` array so far (the orchestrator's Step 6), one `{"step", "status", "reason"}` object per step invocation in order, as JSON on one line in a `~~~` fence. Only `finish-ticket` reads it:

```
steps:
~~~
[{"step": "work-ticket", "status": "done"}, {"step": "review-ticket", "status": "clean"}, {"step": "validate", "status": "done", "reason": "validation passed"}]
~~~
```

`ccm-finish-guard` checks it before the run can merge or hand off: the latest `validate` entry must be `done`, the latest `review-ticket` entry `clean`, and no `work-ticket`, `pr-feedback`, or `base-sync` entry may come after that validate. The plugin's PreToolUse hook (`hooks/pre-tool-use-finish-guard.sh`) runs it on the orchestrator's call that starts `auto-finish` and denies the call when it fails, a missing or malformed section included; the finish agent runs it again as its first action and returns `needs-human` when it fails (RV-86).

A sub-skill that sees `orchestrator:` in its grounding block must **not** park on `needs-human` — it emits the handshake and returns control so the orchestrator performs the single route-and-stop.

`auto-ticket` always runs each step in a per-step subagent (`agents/auto-*.md`) on the step's model, passing this grounding block as the child's task prompt and reading back the child's handshake (§3). The child agents preload their lifecycle skill rather than invoking it, so the step runs on the agent's model. The grounding block and handshake are unchanged by this — they're identical to how a directly-invoked sub-skill reads and emits them.

## 3. The status handshake

In autonomous mode, every sub-skill ends its output with a fenced block:

```
status: clean | fixable-findings | needs-human | done
head: <review-ticket only: the full 40-character SHA from git rev-parse HEAD at review time>
reason: <one line, when not clean/done>
follow_ups: [<ticket ids or short descriptions of anything filed/deferred>]
requested_state: <intended tracker state: orchestrated runs (§8) and the prompt-relay transport; omit otherwise>
```

`head:` is emitted by `review-ticket` alone, on every pass and every transport, in its returned handshake and in the report it posts to the PR. It binds the verdict to the commit the review read: Reeve's merge gate accepts a report whose `head` is the PR's head and parks any other head as `review-not-clean` (RV-1). `ccm-post-review` refuses to post a report without it or with a `head` other than the checkout's HEAD. The other steps never emit it, and the SubagentStop hook accepts the line but does not require it.

<!-- ccmagic:spec-only -->
**Only when the grounding block has a `spec:` section (§2).** The work step's handshake carries one more line, after `follow_ups:`: `tasks_done: [<task ids>]`, the ids of the section's tasks whose boxes the step changed from unchecked to checked (`[]` when it ticked none: the archive, a park before any box, and every fix pass). No other step emits it, and the SubagentStop hook accepts the line without requiring it.
<!-- /ccmagic:spec-only -->

<!-- ccmagic:plain-delta -->
**Only when the base has `openspec/specs/` and the grounding block has no `spec:` section.** The work step's handshake may carry one more line, after `follow_ups:`: `spec_delta: none` when the ticket changed no specified behavior, or `spec_delta: openspec/changes/archive/<folder>` naming the archived delta the PR carries. For the archive ticket of a Reeve requirements approval (RV-136: a plain ticket whose description has the step line ``Run `openspec archive <change> --yes` at the repository root.`` for a change active at the base tip, as work-ticket's approval check at the start of its Step 5 decides), the work step runs the archive instead of a delta, and `<folder>` is that change's archive folder; Reeve's gate parks a record with `none` for this ticket, and the record carries no `openspec` key, since Reeve counts it as a plain ticket. The first pass emits it once it has decided, on `done` and on `needs-human`, except on a stop after it decided a delta was needed and before the delta was archived and checked; a fix pass emits it only when it changed the delta. A pass that resumes a branch already holding the archive (a redispatch after a park) reports that folder, whichever run archived it. No other step emits it, and the SubagentStop hook accepts the line without requiring it.

The run record does not depend on the handshake alone. A version 2 record for a PR that changes anything under `openspec/` always carries `spec_delta`, set from the archive folder the PR head carries against the base, whichever run created it: the orchestrator runs `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-spec-delta" record {head_sha} {base-ref}` before it writes the record (`skills/auto-ticket/SKILL.md` Step 6), and a folder it names wins over the work step's value. Reeve's gate reads only the record bound to the current head, so a record from an earlier attempt on the same branch never stands in for this one (RD-42).
<!-- /ccmagic:plain-delta -->

Which values each sub-skill can emit:

| Sub-skill | Emits |
|-----------|-------|
| `work-ticket` | `done` \| `needs-human` (on a fix pass, `done` means every listed item was applied and is uncommitted) |
| `review-ticket` | `clean` \| `fixable-findings` \| `needs-human` |
| `pr-feedback` | `done` \| `needs-human` |
| `validate` | `done` \| `needs-human` |
| `push` | `done` \| `needs-human` |
| `visual` (agent `auto-visual`) | `done` \| `needs-human` (`done` whatever the judgments; `needs-human` only with no `visual_criteria:` section or no PR) |
| `finish-ticket` | `done` \| `needs-human` (with `merge_owner: reeve`, `done` carries `reason: handed off to reeve; ...` and the PR is not merged; with `ci_handoff: true` the reason goes on `; CI red, {attribution reason}`) |

On a fix pass (§2) the work step's report carries an `applied_findings:` section and, when there is something to note, a `commit_notes:` section, both fenced and just **before** the handshake block, so the handshake stays last:

```
applied_findings:
~~~
- {id/title}: {file}
- {id/title}: {file}; invariant test: {test file and name}
- {id/title}: {file}; declined: {kind}: {why}
~~~
commit_notes:
~~~
- {file}: {a line for the fix commit's body, such as a §9 corpus sampled down or an invariant derived from a finding with no inputs}
~~~
```

`applied_findings:` lists every item from `findings_to_fix:`, one line each, in the `previous_findings:` format; for a validate fix the id/title is the check name. The orchestrator copies it into the re-review's `previous_findings:` and treats a missing section, or a missing item, as a failed pass. A `declined:` line is allowed only for an item marked `[fix-now]` (§11). `commit_notes:` is omitted when there is nothing to note. Each line starts with the repository file it concerns (for a §9 note, the invariant test). The orchestrator appends the section to the push step's grounding block, and `push` writes each line into the body of the commit that holds that file, or into the first commit's body when no commit holds it, so no note is dropped. The fix pass's handshake is `status: done | needs-human`, `reason: fix pass {n} ({fix_source}): applied {k} items` (or on `needs-human`, the item it could not fix; for a §9 fix that still fails, the finding and the first failing input), and `follow_ups:`, with no `requested_state:`.

The visual step's report carries these sections just **before** its handshake, so the handshake stays last:

```
harness: ran | could-not-start: <reason> | failed-in-change: <reason> | timed-out
judged_head: <40-char sha>
visual_results:
- V1: met | <why, one line> | <screenshot url or local path>
- V2: not-met | <why> | <url or path>
evidence: pushed | skipped: <reason> | failed: <reason>
```

`judged_head` is the PR head the screenshots were taken from (`none` when the harness never ran). `visual_results:` has one line per criterion it was sent; it is empty unless `harness: ran`. A visual report that is missing, unparseable, or lacks `harness:` or `visual_results:` is the one exception to the missing-handshake rule below: the orchestrator treats it as `harness: could-not-start: visual step returned no report`, takes the harness down, lists the criteria on the UAT checklist, and continues, since a visual criterion is never a reason to park (§4). An evidence failure never changes a judgment.

A validate `done` has one of four reasons: `validation passed`, `no checks configured`, `validation passed; test passed only on rerun: {files}`, or `local tests failed, CI passed on {sha7}: {files}` (RV-166). `ccm-validate` reruns a failed test check once (only the failed files for vitest and jest, the whole command otherwise); when the rerun fails too and it is the only failed check, `ccm-validate` with `--ci-confirm` decides: CI green on the pushed head, with a clean working tree (no tracked change, and no untracked file other than one git ignores or a sandbox path that the validate skill's step 2C lists, RV-227), at least one counted check that ran and passed, and no failed `ci.ignore` check, makes the step `done`, and anything else leaves it `failed:`. The last two reasons go into the run summary's "Key autonomous decisions", and neither counts as validate passing for the RV-165 red-CI hand-off.

A validate `needs-human` has one of two reasons. `environment:` means `ccm-validate` found the root `package.json`'s dependencies missing and could not install them (no lockfile, the lockfile's tool missing, or the install failing or timing out), so no check ran; there is no `failures:` section, and the orchestrator parks without a fix pass. `failed:` means a check ran and failed. When a check fails, the validate step's report carries a `failures:` section just before its handshake, and its `reason` starts with `failed:`. The orchestrator copies the section into a validate fix pass's `findings_to_fix:`:

```
failures:
~~~
- {check}: `{command}`, exit {exit_code}{, timed out}; log: {log path}
  {the lines of the check's tail that show the cause, indented}
~~~
```

Parse the **last** such block in the sub-skill's output. If a sub-skill fails to emit one (crash, tool error), treat it as `needs-human` with `reason: "{skill} produced no handshake"`.

The plugin's SubagentStop hook (`hooks/subagent-stop-handshake.sh`) enforces this on the `ccmagic:auto-*` step agents: a final message without a valid block (a `status:` value allowed for that step, then `reason:` and `follow_ups:`, with nothing after) sends the agent back once to add it. A second miss is let through, and the rule above applies.

**Delivering the handshake from a step agent.** Some harnesses deliver a background subagent's report through a `SubagentHandback` tool call, and the caller then sees only that call's `message`, not the agent's final text. So a step agent:

- ends its final report with the handshake block, with nothing after it;
- when it delivers the report with `SubagentHandback`, puts the full report, ending with the handshake, in `message` (never an empty `message`), and then ends its final text with the same handshake, which is what the hook checks;
- never writes tool-call tags such as `<SubagentHandback>` as text;
- runs helper agents in the foreground, or keeps waiting for background ones, rather than ending its turn to wait for them (the hook fires on every stop).

In an orchestrated run (§8) a sub-skill that would have transitioned ticket state reports the intended state in `requested_state:`, and the orchestrator applies it after the step returns. Under the prompt-relay transport the orchestrator cannot apply it either, so it folds it into its final relayed summary as an intent line `Requested state: {X}` (§7 `set_state`).

## 4. Route-and-stop (park the ticket)

The single routine the orchestrator (or a standalone top-level sub-skill) runs whenever an outcome is `needs-human`, the feedback-pass cap is hit still-not-clean, or CI/validation can't be made green within bounds. **Never merge in this path.**

A visual criterion is never a reason to park. When a run cannot check one (no harness, or a harness that could not start for a reason outside the change), the criterion goes on the run summary's UAT checklist (the orchestrator's Step 6), which is posted on the PR and on the ticket, and the run continues. A run parks over a visual criterion only when the visual check ran and the criterion was still not met after its last round.

1. **Do not merge.** Leave the PR open.
2. **Move the ticket to `needs_human_state`:**
   - **Linear** — `mcp__*Linear*__save_issue` transitioning to the state whose name matches `needs_human_state` (case-insensitive). If no such state exists, apply `needs_human_label` via `save_issue` labels and leave the state unchanged.
   - **GitHub** — GitHub issues have no custom states. Apply `needs_human_label` with `gh issue edit {N} --add-label "{label}"` (create the label first with `gh label create` if missing). Leave the issue open.
   - **JIRA** — transition to the matching status via the Atlassian MCP; if no transition matches, apply `needs_human_label` as a label and leave the status unchanged.
3. **List uncommitted changes.** Run `git status --porcelain`. A non-empty result is work that was not pushed, such as a fix pass that failed; it goes in the parked comment's **Uncommitted changes** line so a human reviews it before anything re-runs. Leave the files as they are.
4. **File or record the follow-ups.** When the orchestrator parks, it runs its Step 6 follow-up routine now, before anything is posted: every follow-up rule of `skills/auto-ticket/SKILL.md` Step 6 from *Follow-ups first, on every outcome* up to the summary template, the spec-only collection from the change's other tickets and the prompt-relay paragraph included. It covers the run's follow-up list and the items earlier runs on this ticket or PR left unfiled (*Carried over from earlier runs*). A park decides only whether the PR merges, so a parked run files exactly what a merged run would, with the same duplicate search by `Follow-up key:` and the same "Also raised by run ..." comment when a step of this run raised an item that is already a ticket. The parked comment's **Follow-ups** line and the run record's `follow_ups` then give each item's filed ticket id, or a reason it was not filed, with the key (and, for an item left for a human, the draft description) of every item that has no ticket. A failure here is not a park reason and never stops the routine. Only a failed create lists the item as not filed, with the reason `create failed: {error}`; after a failed search or comment the item is still filed, and the summary says the search or comment failed. The park goes on either way. Under prompt-relay nothing can be filed, so items are listed as "to file" (below). Under `merge_owner: reeve` nothing is filed on any transport: each item is recorded for Reeve with the reason `kept by Reeve`, its `key`, `kind`, and `severity`, without the duplicate search or a comment (`skills/auto-ticket/follow-up-record.md`). A standalone top-level sub-skill files its follow-ups by its own rules, as before.
5. **Comment the reason** on both surfaces (skip a surface only if it doesn't exist). Before the comment, when the orchestrator parks with a PR open whose head is not its `described_head` (or `described_head` is none), run its Step 4g description check now (`skills/pr/refresh-description.md`; before Step 2, with the PR number from Step 0's `ccm-context` `pr`), so a push before the park does not leave the description false; its result goes under "Key autonomous decisions", and a failed edit never stops the park:
   - PR comment (`gh pr comment {PR} --body-file - <<'CCM_COMMENT_EOF'`, the body on stdin through the quoted heredoc; never a temp file, which a session with narrow Bash grants can't write under `/tmp` or delete from the repo) and ticket comment (`save_comment` / `gh issue comment` / Atlassian MCP), using the parked-comment template below.
6. **Emit the run's final status** (see the orchestrator's Step 6 summary) and exit cleanly. Never wait for input. The parked run skips Step 6's follow-up routine here, since step 4 already ran it, and uses step 4's results; if the routine is entered again within the same run, it reuses the ids this run already filed and files nothing a second time.

### The step that parked the run

The run record must always name the step and the reason that parked it, since a merge gate reads the last `needs-human` entry in `steps` to decide what kind of park it was (Reeve maps a reason that names a merge conflict to `merge-conflict`, unless the step name contains `validate`, `review`, or `feedback`). When a step returned `needs-human` and the orchestrator parks on it, that step's entry already does. When the orchestrator decides the stop itself, it appends one entry before it posts the parked note, `{"step": "{name}", "status": "needs-human", "reason": "{the route-and-stop reason}"}`, with the name for that stop:

| Stop the orchestrator decides | `step` |
|------------------------------|--------|
| No PR after the work step's `done` (Step 2) | `locate-pr` |
| Visual criteria still not met after 3 rounds (Step 2b) | `visual-check` |
| A fix pass that left out an item, committed, switched branch, or changed no files | `{fix_source}-fix-check`: `visual-fix-check`, `review-fix-check`, `validate-fix-check`, or `conflict-fix-check` |
| Review fix passes used up, or a late-push re-review with findings and no passes left (Steps 3, 4f) | `review-fix-cap` |
| The PR head cannot be read, or a re-review read another head (Steps 4e, 4f, 5) | `review-head-check` |
| Local validation still failing after `max_validate_attempts` (Step 4b) | `validate-fix-cap` |
| CI timed out, could not be read, or conflicts with the base and the merge of the base did not fix it (Step 4c) | `ci-wait` |
| Still not clean after `max_feedback_passes` (Step 4e) | `feedback-cap` |
| A merge of the base that was needed and could not be made, started, or committed (Steps 0, 0b, 4c) | `base-sync` |
| `ccm-finish-guard` refused the finish step (Step 5) | `finish-guard` |
| No state named `merge_handoff_state` on the team | `handoff-state` |
| A step still had no `ticket_content` after one retry | `grounding` |

The CI wait's name contains none of `validate`, `review`, or `feedback`, so a conflict park there is read as a merge conflict: `{"step": "ci-wait", "status": "needs-human", "reason": "PR has merge conflicts with its base, so CI cannot run: mergeable_state is dirty"}`. Every park on a merge conflict, at any step, has a reason that names it (`merge conflict with origin/{base}`, or the CI wait's wording above).

### Parked-comment template

````markdown
## 🅿️ Autonomous run summary for {TICKET-ID} (parked for a human)

`/ccmagic:auto-ticket` stopped this run because it needs a human decision.

**Waiting on:** {the one-line reason from the sub-skill's handshake}
**Stage:** {work-ticket | review-ticket | pr-feedback | validate | finish-ticket}
**PR:** {pr_url or "not created"}
**Uncommitted changes:** {the files from step 3, with "left in the working tree, not pushed; review or discard them before re-running"; omit this line when the tree is clean}
**State moved to:** {needs_human_state, or "unchanged — applied label `{needs_human_label}`" | prompt-relay: "not moved — Requested state: {needs_human_state}"}

**Autonomous decisions so far:**
{bullet list: classification, minor choices made, drift flagged, and on a v1 fallback "Run record fell back to version 1: {fallback_reason}"}

**Follow-ups:** {from step 4, one entry per item: `Filed: {id}: {one-liner}`, or `Not filed: {item} (Follow-up key: {key}): {reason}` (an existing ticket's id with "already filed", a duplicate, fixed later, fixed since an earlier run, too minor, or `create failed: {error}`); under prompt-relay only, `To file: {item} (Follow-up key: {key})`; under `merge_owner: reeve` only, `Kept by Reeve: {item} ({kind}{, {severity}}; from {step}; Follow-up key: {key})`; an item left for a human to file (to file, or create failed) is followed by its draft description in a `<details>` block ending in its `Follow-up key:` line, ready to paste; or "none"}

### Run record
```json
{"ccmagic": {"version": 2, "run_id": "{run_id}", "ticket": "{TICKET-ID}", "repo": "{owner/name}", "pr": {pr_number or null}, "head_sha": {"<PR head SHA>" or null}, "outcome": "parked", "classification": "{class}", "merge_owner": "{self | reeve}", "review_passes": {n}, "feedback_passes": {n}, "ci_attempts": {n}, "findings": {"critical": {n}, "high": {n}}, "steps": [{"step": "work-ticket", "status": "done"}, {"step": "review-ticket", "status": "clean"}, {"step": "validate", "status": "done"}, {"step": "ci-wait", "status": "needs-human", "reason": "PR has merge conflicts with its base, so CI cannot run: {one line}"}], "follow_ups": [{"item": "{short description}", "step": "review-ticket", "ticket": "{id or null}", "reason": "{why not filed, or null}", "key": "{follow-up key}", "kind": "{kind or null}", "severity": "{severity or null}"}]}}
```

Nothing was merged. Resolve the item above (and any uncommitted changes), then re-run `/ccmagic:auto-ticket {TICKET-ID}` (or continue manually).
````

The keys and rules are the same as the Step 6 `### Run record` block (contract §2's grounding block feeds `merge_owner`; see `skills/auto-ticket/SKILL.md` Step 6, which says where `repo`, `pr`, and `head_sha` come from; a run parked before opening a PR writes `"pr": null, "head_sha": null`). When `repo` or the PR head can't be read, the record falls back to `"version": 1` without `repo` and `head_sha` and carries `"fallback_reason": "<one line>"` naming the failed command and its first error line; the same line appears under **Autonomous decisions so far**. This block is what lets Reeve's `parseRunRecord` read a parked run: it matches on a comment containing "Autonomous run summary" and reads that comment's final ```json fence, so the heading above must keep that exact phrase.

<!-- ccmagic:spec-only -->
**Only when the grounding block has a `spec:` section.** The parked record carries the `openspec` key as the last key inside `ccmagic`, as `skills/auto-ticket/SKILL.md` Step 6 describes, with the ids the work step ticked before it stopped. When the `spec:` section's `section` is `parent`, leave the key out: the parked record is the ordinary one above, since Reeve accepts only a number or `"archive"` as `section` and drops a whole record that carries anything else. For a section or the archive ticket:

```json
{"ccmagic": {"version": 2, "run_id": "{run_id}", "ticket": "{TICKET-ID}", "repo": "{owner/name}", "pr": {pr_number or null}, "head_sha": {"<PR head SHA>" or null}, "outcome": "parked", "classification": "{class}", "merge_owner": "{self | reeve}", "review_passes": {n}, "feedback_passes": {n}, "ci_attempts": {n}, "findings": {"critical": {n}, "high": {n}}, "steps": [{"step": "work-ticket", "status": "done"}, {"step": "review-ticket", "status": "clean"}, {"step": "validate", "status": "done"}, {"step": "ci-wait", "status": "needs-human", "reason": "PR has merge conflicts with its base, so CI cannot run: {one line}"}], "follow_ups": [{"item": "{short description}", "step": "review-ticket", "ticket": "{id or null}", "reason": "{why not filed, or null}", "key": "{follow-up key}", "kind": "{kind or null}", "severity": "{severity or null}"}], "openspec": {"change": "{spec.change}", "section": {spec.section: a number, or "archive"}, "tasks_done": [{"task id", ...}]}}}
```
<!-- /ccmagic:spec-only -->

<!-- ccmagic:plain-delta -->
**Only when the base has `openspec/specs/` and the grounding block has no `spec:` section,** and only when the run has a `spec_delta` (`skills/auto-ticket/SKILL.md` Steps 1 and 6: when the run has a PR, the orchestrator first runs `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-spec-delta" record {head_sha} {base-ref}`, and the archive folder the PR head carries is the run's `spec_delta`, whichever run archived it). The parked record carries the `spec_delta` key as the last key inside `ccmagic`:

```json
{"ccmagic": {"version": 2, "run_id": "{run_id}", "ticket": "{TICKET-ID}", "repo": "{owner/name}", "pr": {pr_number or null}, "head_sha": {"<PR head SHA>" or null}, "outcome": "parked", "classification": "{class}", "merge_owner": "{self | reeve}", "review_passes": {n}, "feedback_passes": {n}, "ci_attempts": {n}, "findings": {"critical": {n}, "high": {n}}, "steps": [{"step": "work-ticket", "status": "done"}, {"step": "review-ticket", "status": "clean"}, {"step": "validate", "status": "done"}, {"step": "ci-wait", "status": "needs-human", "reason": "PR has merge conflicts with its base, so CI cannot run: {one line}"}], "follow_ups": [{"item": "{short description}", "step": "review-ticket", "ticket": "{id or null}", "reason": "{why not filed, or null}", "key": "{follow-up key}", "kind": "{kind or null}", "severity": "{severity or null}"}], "spec_delta": "{spec_delta: none, or openspec/changes/archive/<folder>}"}}
```
<!-- /ccmagic:plain-delta -->

### Under the prompt-relay transport

When the run is on the **prompt-relay transport** (§7), the park routine changes at three points, and the parked-comment template above renders its **State moved to** and **Follow-ups** lines per their prompt-relay alternatives:

- **Step 2 (state move) is skipped.** There is no Linear API in the environment, so the ticket state is not moved — the harness/human owns the transition. A park that can't move state is **never** a failure. Emit `Requested state: {needs_human_state}` as an intent line in the final output so the tracker (and the human reading the relay) knows where the ticket should go.
- **Step 4 (follow-ups)** files nothing, since there is no create API: every item is listed as `To file: {item} (Follow-up key: {key})` for a human, with its draft description and the record reason `to file: no create API under prompt-relay`. A carried-over item is listed again only when no note after the one that first listed it has listed it already (`skills/auto-ticket/SKILL.md` Step 6). This is the only park whose note lists items "to file".
- **Step 5 (comment)** still posts the parked-comment template to the **PR** via `gh pr comment` (the GitHub side is intact). It is *additionally* emitted as the orchestrator's final top-level output, wrapped in the §7 final-message delimiters, so the relay delivers the parked note to the tracker as the run's single Linear-facing message.

## 5. Config keys

| Key | Type | Default | Meaning |
|-----|------|---------|---------|
| `autonomous` | bool | `false` | Default mode when no `--autonomous` flag and no grounding block is passed. |
| `needs_human_state` | string | *(none)* | Tracker state a parked ticket is moved to (e.g. `Blocked`, `Needs Human`). |
| `needs_human_label` | string | `needs-human` | Fallback label applied when `needs_human_state` doesn't exist (and always on GitHub). |
| `merge_owner` | string | `self` | Who owns merging the PR: `self` merges here, `reeve` hands off to an external merge gate instead of merging, and the orchestrator's Step 6 then records follow-ups for Reeve instead of filing them (`skills/auto-ticket/follow-up-record.md`). |
| `merge_handoff_state` | string | `Awaiting Merge` | Tracker state a handed-off ticket moves to when `merge_owner: reeve`. |
| `draft_until_finish` | bool | `false` | `true` opens the PR as a draft and marks it ready for review only at the finish step, before the merge or hand-off (§2). |
| `max_feedback_passes` | int | `3` | Cap on the `pr-feedback` loop (orchestrator Step 4) before parking. |
| `max_review_fix_passes` | int | `3` | Cap on the ticket-review fix loop (orchestrator Step 3) before parking. Visual fix passes (Step 2b) do not count against it; `visual_round`, at most 3, bounds them. |
| `finding_policy` | `fix-now` \| `limited` | `fix-now` | Which review findings the run fixes in its own PR and which it files as follow-ups (§11). `limited` fixes only CRITICAL findings and missing AC, the behavior before 3.33.0. |
| `max_validate_attempts` | int | `2` | Cap on local `/ccmagic:validate` fix attempts (orchestrator Step 4b) before parking. |
| `ci_timeout_minutes` | int | `30` | Max minutes to wait for CI to settle (orchestrator Step 4c) before parking on timeout; quantized up to whole 10-minute watch cycles (`CYCLES = ceil(minutes / 10)`). |
| `ci_poll_interval_seconds` | int | `60` | Interval passed to `gh pr checks --watch` during the CI wait (orchestrator Step 4c); when the Checks API is unreadable (fine-grained PAT 403), the wait falls back to the Actions/Status APIs (Step 4c item 5) and this interval no longer applies. |
| `visual_checklist` | `on` \| `off` | `on` | `off` drops visual criteria the run could not check instead of listing them on the UAT checklist. |
| `model_work_ticket` | string | `opus` | Model for the work step's agent (`auto-work`). |
| `model_review_ticket` | string | `opus` | Model for the review step's agent (`auto-review`). |
| `model_pr_feedback` | string | `sonnet` | Model for the pr-feedback step's agent (`auto-feedback`). |
| `model_finish_ticket` | string | `sonnet` | Model for the finish step's agent (`auto-finish`). |
| `model_validate` | string | `sonnet` | Model for the validate step's agent (`auto-validate`). |
| `model_push` | string | `haiku` | Model for the push step's agent (`auto-push`). |
| `model_visual` | string | `opus` | Model for the visual step's agent (`auto-visual`). |

**Where keys are read — precedence (highest first):**

1. An explicit arg, or a value in the orchestrator's grounding block (§2).
2. The **project** file: `.claude/ccmagic.local.md` at the repo root.
3. The **user** file: `~/.claude/ccmagic.local.md` (personal defaults across every project).
4. The built-in default listed above.

A project file overrides the user file, which overrides the built-in default. This lets a solo dev set, say, a longer `ci_timeout_minutes` or `autonomous: true` once in `~/.claude/ccmagic.local.md` and still override it per-repo. The user file is optional — nothing changes until it exists.

## 6. Invariants

- **Autonomous is additive.** Interactive behavior is never changed; every autonomous default is gated behind the signal above.
- **Every decision is recorded** in the PR body/comments and/or a ticket comment, so an unattended run leaves an audit trail.
- **Never finish past a failed validate.** The run reaches `finish-ticket` only when its latest validate step returned `done` and its latest review `clean`; `ccm-finish-guard` checks the `steps:` section (§2) in the PreToolUse hook and again in the finish agent. A failed check gets the bounded fix passes of orchestrator Step 4b, an `environment:` result parks, and no orchestrator judgment (such as "the failure is environmental") replaces either. The one failed check that can end in `done` is a test check that `ccm-validate` itself reran, and only on its rerun passing or on `--ci-confirm` reporting `ci-green` (RV-166).
- **Never finish on a stale review.** The last clean review's `head:` must be the PR head when `finish-ticket` runs. A late push (Step 4a or 4b) gets a re-review (orchestrator Step 4f) within the existing loop limits, and a run that can't re-review the pushed head parks.
- **Follow-ups are filed or recorded on every outcome.** Merged, handed off, or parked, the orchestrator files (or, under `merge_owner: reeve`, records) the run's follow-ups, and the items earlier runs on the ticket or PR left unfiled, before it posts the summary or the parked note, deduplicated by `Follow-up key:` (§4 step 4). A failed tracker write for a follow-up is never a park. Only under prompt-relay, with no create API, are items listed "to file". Under `merge_owner: reeve` nothing is filed: every item is recorded in the run record for Reeve (`kept by Reeve`), which keeps the findings list.
- **Every exit is `merged`, `handed-off` (only with `merge_owner: reeve`), or `parked-needs-human` (with a reason).** Never `stalled`, never a silent hang, never a merge on a guess. A parked run's record names the step and reason that parked it (§4, *The step that parked the run*).
- **The run starts from its base.** Before config is read, the orchestrator merges `origin/{base}` into a branch whose history lacks it (the `sync` mode of `ccm-base-sync`), and with no project config in the checkout `ccm-context` reads the base's copy, so a reused, old checkout never runs on default settings. The base is always merged in, never rebased onto, and nothing is force-pushed, since the branch may back an open PR. No step works on top of a merge in progress, and `merge_owner` and `merge_handoff_state` come from the base branch's copy of the config whenever it has one.
- **Red CI is handed off only when it is not the PR's** (RV-165): only with `merge_owner: reeve`, with no open threads, a clean review of the PR head, and a `done` validate on that head that records no local test failure, and only when `ccm-ci-status` with `--attribute` finds every counted failure to be an Actions job whose log cannot be read or a check the base tip fails too. The run record carries the red CI in its `ci` key, never as a step status. A red PR never merges.

## 7. Prompt-relay transport

A **transport** is *how* a tracker is reached, independent of *which* tracker it is. The default transport is `mcp` — Linear/JIRA via their MCP, GitHub via `gh` — and every skill behaves exactly as documented in §1–§6. The **prompt-relay** transport covers headless-harness runs where the tracker is Linear but **no Linear MCP exists in the environment**: the harness injects the ticket into the prompt, the agent works the cycle, and the harness relays the session's final output back to the tracker as a comment. Reads arrive with the invocation; writes leave as the single relayed message. The GitHub/PR half of the cycle (`gh` for PR, push, merge, CI) is untouched.

### Detection

transport = `prompt-relay` when ALL of: (a) the tracker resolves to `linear`; (b) **no Linear MCP server is available to the session** (definition below); (c) ticket content (title + description) was explicitly provided in the invocation arguments or grounding block. Otherwise transport = `mcp`. The check runs *before* any "none available → stop" branch. Content-presence (c) is a *transport* signal, not a tracker tiebreaker — condition (a) still resolves the tracker via config or the detection cascade, so a headless deployment with no MCP should pin `tracker: linear` (or a Linear-shaped `ticket_url_base:`) to keep (a) deterministic.

**A Linear MCP server is "available"** if ANY of these hold (the pattern is **case-insensitive** — Cyrus registers its server lowercase as `mcp__linear__*`):

1. a `mcp__*[Ll]inear*__*` tool (e.g. `mcp__linear__get_issue`, `mcp__claude_ai_Linear__get_issue`) is directly callable; or
2. `mcp__*[Ll]inear*__*` tool names appear in the session's deferred / loadable tool list (discoverable via `ToolSearch`); or
3. the session reports a Linear MCP server that is registered but **still connecting** (e.g. a system-reminder naming a `linear` server as connecting).

A registered-but-connecting server (signals 2–3) is **present, not absent** — do not fall to prompt-relay on the strength of a tool not being *immediately* callable.

**Loading the tools (bounded, non-blocking).** When a Linear MCP server is present but its tools are not yet callable in *this* context, make a bounded attempt to load them: run `ToolSearch` for `mcp__*linear*__get_issue` (plus the other tools the step needs) 2–3 times. If they resolve, `transport = mcp`. If they do not, **do not block or sleep waiting** — on Cyrus the server connects in well under a second, but its tools populate the deferred-tool index on a **per-context lag**: a forked sub-skill frequently cannot see tools the top-level session already has, and a short wait does not reliably bridge that gap. Fall through to `prompt-relay`, which must **always** be viable because the run's ticket content travels with the invocation (see §2 — inline `ticket_content:` or the working-directory handoff file). If neither the MCP tools nor injected content is available, stop with the §7 `fetch_ticket` setup-error (never hang, never guess). When the tools are immediately callable (e.g. a laptop's always-on connector) the first attempt resolves.

### Operations

Each tracker-I/O step in the lifecycle skills carries a one-line "in prompt-relay transport, see contract §7" pointer to this table instead of a duplicated branch:

| Op | Prompt-relay behavior |
|---|---|
| `fetch_ticket(id)` | Read the title + description from the invocation arguments / grounding block's `ticket_content:` section (§2), or — for a forked orchestrator whose parent injected the content — from a `.ccmagic-ticket.md` handoff file in the working directory (read it, then `rm` it so it is never committed). Absent from all → **setup error, stop and say so** — never guess, never park (the caller should have injected it). |
| `set_state(In Progress)` | No-op — the harness already moved the ticket to "started" on assignment. |
| `set_state(In Review \| Done \| needs_human)` | No-op at the API level; report the intended state via the handshake's `requested_state:` field (§3), and the orchestrator emits `Requested state: {X}` as an intent line in the final message. The harness lifecycle / tracker automation owns the actual move. Never a failure or a park trigger. |
| `comment(ticket, body)` | **Skip.** No accumulation machinery — the PR carries the detailed audit trail via `gh`, and the orchestrator's single Step 6 summary is the only Linear-facing message. |
| `link_pr(url)` | Include the PR URL in the final summary. Linear's GitHub integration auto-links the PR via the issue-id branch name anyway; there is no attachment API. |
| `file_followup(desc)` | No create API: record the item as a short description in `follow_ups:` (§3) and list it under "Follow-ups to file" in the final summary (or the parked note) for a human, on every outcome. |

### Final message

Under prompt-relay the orchestrator's Step 6 summary (or parked note) is emitted as its own final top-level output, ending with a delimited block opened by the exact line `=== FINAL MESSAGE TO RELAY (reproduce verbatim) ===` and closed by `=== END FINAL MESSAGE ===`:

```
=== FINAL MESSAGE TO RELAY (reproduce verbatim) ===
{the Step 6 run summary or parked note}
=== END FINAL MESSAGE ===
```

Only the top-level session's output reaches the tracker — per-step subagent output stays internal — and the harness's main-loop model may **paraphrase** the forked skill's return before relaying it. The delimited block above, together with the deployment-side prompt instruction to *repeat the returned final message verbatim*, is the mitigation: the two together keep the relayed comment faithful to what the orchestrator produced.

### Scope

This transport adds no config keys and changes nothing when an MCP is present — it is a purely additive branch, gated on the detection rule above.

## 8. Tracker access in orchestrated runs

In an **orchestrated** run (the grounding block carries `orchestrator: auto-ticket`) the orchestrator is the only part of the run that reads or writes the tracker, on every transport. Step agents list only built-in tools, so tracker MCP tools do not reach them; they must not work around that by spawning helper agents to fetch or update the ticket, or by calling a tracker API or CLI themselves. A step agent and every sub-skill it runs apply the §7 operations table as if the transport were prompt-relay, with these specifics:

| Op | Orchestrated step behavior | The orchestrator then |
|---|---|---|
| `fetch_ticket(id)` | Read the title, description, and acceptance criteria from the grounding block's `ticket_content:` (§2). If it is missing, emit `needs-human` with `reason: grounding block has no ticket_content` (never guess, never fetch). | Nothing: it fetched the ticket in Step 0. |
| `set_state(In Progress)` | Skip. | Assigns the ticket and moves it to In Progress in Step 0. |
| `set_state(In Review \| Done \| merge_handoff_state)` | Report it in the handshake's `requested_state:`. | Applies it after the step returns (mcp), or relays it as `Requested state:` (prompt-relay). |
| `comment(ticket, body)` | Skip. Put anything the ticket should carry (for example finish-ticket's closing or hand-off comment) in the step's final report. | Posts its run summary to the ticket in Step 6 (mcp). |
| `link_pr(url)` | Skip; the PR URL is in the handshake's `reason` (work-ticket). | Links the PR to the ticket after the work step (mcp). |
| `file_followup(desc)` | Record a short description in `follow_ups:`, one finding per item, in the §11 *Decision follow-ups* form (lettered options with costs and a `Recommended:` part) when the item needs a decision; reply to a deferred PR thread through `ccm-pr-reply` with `--ticket requested`. | Searches for an earlier ticket on the same finding first, then files it with a `Follow-up key:` line, comments on the existing one, or lists it with a reason (its *Follow-ups* rule). A filed description has the decision shape (`**q1.**` questions, lettered options, a `Recommended:` line; filed in the tracker's decision state) or the change shape (a `Goal:` line, `## Change` naming the file, `## Out of scope`, and `## Acceptance criteria` whose items check only that change), checked with `ccm-followup-check` (its *Follow-up descriptions* rule). It does this on every outcome, a park included, before the summary or parked note is posted, and also for items an earlier run on the ticket or PR left unfiled. |

Needs-human parking is already the orchestrator's (§4). Comments on the PR (`gh pr comment`, `ccm-post-review`, `ccm-pr-reply`) are not tracker writes and stay in the steps. A sub-skill invoked without a grounding block (interactive or standalone autonomous) keeps its full tracker behavior; this section changes nothing there.

## 9. Fixing security and invariant findings

This applies wherever an autonomous run fixes a finding: the work step's fix pass in the review-fix loop (`auto-ticket` Step 3, run by `auto-work`, §2) and `pr-feedback`'s address-now fixes (the `auto-feedback` step). It covers a finding tagged security (`specialist: security`, or a review comment that reports a vulnerability) and any finding whose correctness depends on an invariant over untrusted input, such as "no filename can produce the fence marker". A few hand-picked cases do not show such a fix is complete, and every gap the next review pass finds costs a full fix, push, and review cycle. So before committing the fix:

1. **Reproduce the verifier's inputs.** Take the triggering inputs from the finding's `reproduction:` field (`skills/review/finding-schema.md`; the review report shows it as **Reproduction**), or from its detail or the review comment when the field is absent. Run each one against the fixed code in a scratch program kept outside the repository (for example under `$TMPDIR`), so it is never committed. Every input must now satisfy the invariant.
2. **Rerun the corpus.** If the verifier fuzzed or enumerated, rebuild that corpus from its stated generator or rule and run it against the fix. Keep it within the scratch-program limits in `skills/review/agent-instructions.md`: a hard timeout of about 60 seconds (`timeout -k 5 60 ...`, or `gtimeout -k 5 60 ...` on macOS where GNU `timeout` is missing) and the smallest corpus that exercises the behavior. If the verifier's corpus does not fit, sample it down and say so in the commit body (on a fix pass, in `commit_notes:`, §3, which the push step writes there). The result is zero failures, or the first failing input.
3. **State the invariant as a test.** Add a property or parameterized test to the repository that asserts the invariant over the verifier's inputs plus a generated or enumerated set, using the project's existing test framework (a property-testing library only if the project already uses one). Run it with the project's normal targeted test command; the 60-second limit is for scratch programs, not the project's test runner, which can take longer than that on a JVM build. The fix commit includes the test, so the next review pass checks the invariant instead of rediscovering it.
4. **Do not push a fix that fails.** If any verifier input or corpus input still breaks the invariant, keep fixing within the pass. If the fix cannot be made to pass, do not commit or push it as fixed: the fix pass emits `needs-human` and the orchestrator route-and-stops (§4) without running the push step, and `pr-feedback` does not reply `fixed` and emits `needs-human`. Either way the reason names the finding and the first failing input, written in its escaped form (as in `reproduction:`) so the handshake `reason:` stays on one line.

When a finding carries no inputs, derive the invariant and inputs from its detail, and name both in the commit body (on a fix pass, in `commit_notes:`). This section changes nothing for other findings.

## 10. Acceptance tests (Reeve RV-134)

On a repository that opts in, Reeve creates a tests ticket for a ticket before its build: a child titled `Acceptance tests: <PARENT>` whose description is a `reeve:acceptance` block. Its PR adds black-box tests under `<path>/<PARENT>/` and an empty marker `<pending>/<PARENT>`, a person approves it, and the tests merge marked as expected to fail. The parent's build then runs from a base that holds them. `skills/work-ticket/acceptance.md` has the step-by-step rules; `ccm-acceptance` checks a branch by the gate's file rules. These rules hold in every step of a run:

- **Every work pass, first or fix, never disables, skips, or loosens a test or a check to make it pass,** on any ticket. A test it cannot make pass is a `needs-human` naming the test.
- **On a tests ticket** (a `reeve:acceptance` block), the work step writes only under the named directory, plus the marker; starts each test title with the `AC-<n>` it checks; and treats "Criteria to test" as input, not scope. The ticket's criteria are the block's own "Acceptance criteria": the review step never reports a criterion to test as missing, and the orchestrator lists visual criteria (§4) only from the block's own criteria, since the criteria to test describe the parent's build.
- **On a build whose acceptance directory exists** (the `find` mode of `ccm-acceptance` reports `applies: true`), the work step deletes the marker, runs the acceptance tests, and never edits them; a test that cannot pass without a change to it is a `needs-human` whose `reason` names the test. The review step treats the marker's deletion as in scope and any change under the tests' or the marker's directory as a CRITICAL finding, and a fix pass never changes an acceptance test: a finding that asks for one is a `needs-human` naming it.

Reeve's gate parks a tests PR that changes anything outside the directory and the marker, and a build PR that changes the tests or keeps its marker (`acceptance-mismatch`). These rules keep a run from reaching that park.

## 11. Finding policy

`finding_policy` (§5) decides which review findings a run fixes in its own PR and which become follow-ups. The intent is to fix real defects in the PR's own code now, not to block on every suggestion. The orchestrator copies it into every grounding block (§2) as exactly `fix-now` or `limited`; a standalone skill reads `config.finding_policy` from `ccm-context`. `ccm-context` compares the configured value case-insensitively (`Limited` is `limited`) and reads any other value as `fix-now`; its `config_normalized` output then holds the value as written, and the orchestrator's run summary adds the line "finding_policy `{value as written}` read as `{value used}`" under "Key autonomous decisions".

**`limited`** is the behavior before 3.33.0, unchanged. Only introduced CRITICAL findings and fixable missing-AC items are fixed in the PR. Every other finding, and every optional item from a `clean` review, goes to `follow_ups:`, and the orchestrator's Step 6 files each one unless it is a duplicate or too minor. The follow-up items are written as under `fix-now`, each starting with its kind and its bracketed severity (below), so the run record's `kind` and `severity` do not depend on the policy; an introduced finding below Critical that `fix-now` would fix starts with `limited:`.

**`fix-now`** (the default) has the PR fix the defects it introduced. Besides CRITICAL findings and fixable missing-AC items, these are `[fix-now]` items, at any severity:

- a defect (the code, a test, or a config does something wrong or misses a safeguard) on a line the PR added or changed (`pre_existing: false`) or in code the PR added;
- a missing test for code the PR added;
- an error in a doc or spec the PR added or changed: a wrong statement, a stale example, a spec that disagrees with the code.

A suggestion is never a `[fix-now]` item: a style or naming preference, an optional refactor, an equally valid alternative, a "consider ...", or an idea for later work. Every INFO item of a QUICK report, and every Low item of a DEEP report that is a suggestion rather than a defect, is one. It goes to `follow_ups:` starting with `optional:` and is never filed: the orchestrator's Step 6 drops it with the reason `optional suggestion: {why}`, so it still appears in the run record.

A `[fix-now]` item becomes a follow-up instead only for one of these reasons, and the item starts with its kind:

- `pre-existing:` the finding is on lines the PR did not touch (`pre_existing: true`);
- `out of scope:` the fix is work outside the ticket's scope; name what the ticket does not cover;
- `needs a decision:` the fix needs an owner to choose between options; the item names the options, their costs, and a recommendation (*Decision follow-ups* below);
- `too large:` the fix is too large for this PR; say what makes it large (the files or modules it would touch, a migration, a redesign);
- `too late: found on the last feedback pass` (below).

One more kind is never a `[fix-now]` item, since it is planned work and not a defect fix: `feature:`, new behavior or a scope gap the ticket does not ask for (a missing capability, an unhandled use case), as against `out of scope:`, a fix to existing behavior outside the ticket.

**Severity in a follow-up.** Under either policy, a review `follow_ups:` item names its finding's severity in brackets right after its kind (`pre-existing: [High] src/a.ts:12 ...`, `too late: found on the last feedback pass: [Medium] ...`): `[Critical]`, `[High]`, `[Medium]`, or `[Low]` in a DEEP report, `[CRITICAL]`, `[WARNING]`, or `[INFO]` in a QUICK one. An `optional:` item needs none. The orchestrator's Step 6 maps each item's kind and severity to the run record's `kind` and `severity` (`skills/auto-ticket/follow-up-record.md`); under `merge_owner: reeve` it records every item for Reeve and files nothing.

**Decision follow-ups.** A `needs a decision:` item states the choice so the owner can make it without reading the code, and so Reeve can show it as a question with the item's own options and recommendation and its auto-decide can answer it (RV-221). Without lettered options and a `Recommended:` part, Reeve falls back to two generic options ("make the change", "keep the current behavior") with no recommendation, which neither says what the change is nor lets auto-decide act. The item is one line, in this form:

`needs a decision: [{severity}] {file}:{line} {the problem, in one sentence}. A: {option} (cost: {cost}). B: {option} (cost: {cost}). Recommended: {letter}. {why, in one sentence}`

- Each option names a concrete change (what changes, and where) or a concrete keep (what stays as it is, and what that leaves open). "Make the change", "fix it", or "keep the current behavior" alone is not an option.
- The letters run `A:`, `B:`, in order from A, at least two. Add `C:` and `D:` only for real extra options, never `E:` or later.
- `cost:` says what choosing the option costs: code to write and keep, latency, a migration, behavior users lose, or a risk left open.
- `Recommended:` names one of the options, and the sentence after it says why.
- No other option marker appears on the line. Reeve reads any capital A to F that follows the start of the text, a space, `(`, `;`, or `,` (with an optional `(` before the letter) and is followed by `)` or `:` and a space as an option marker, so `B) `, `(B) `, `(B: `, and `, B: ` are markers as much as `B: `. Outside the options, write such a letter without the `)` or `:` after it (`plan B is slower`, not `plan B: slower` or `see (B) above`). The word "recommend" appears only in the `Recommended:` part.
- The item stays on one line and under 500 characters (Reeve keeps the first 600). When it runs long, shorten the problem and the costs, never the letters or the `Recommended:` part.
- `[{severity}]` is the review's bracketed severity (*Severity in a follow-up* above). An item from a step with no severity (pr-feedback) leaves it out.

A fix pass's `declined: needs a decision: {id/title} at {file}:{line}: {why}` item writes `{why}` the same way: the problem, the lettered options with their costs, and `Recommended:`. Under `merge_owner: reeve` Step 6 records the item as written; otherwise it files the item's options and recommendation as the follow-up's `**q1.**` question.

Example:

```text
needs a decision: [Medium] src/api/index.ts:40 Every API request reloads the whole search index from disk. A: cache the index per process and reload it when the file changes (cost: about 40 lines and a file watcher). B: keep reloading on each request (cost: about 200 ms per request). C: build the index once at startup and require a restart after edits (cost: stale results until a restart). Recommended: A. Request latency matters more here than the extra code.
```

**The review verdict under `fix-now`.** `review-ticket` returns `fixable-findings` only when at least one `[fix-now]` item, CRITICAL finding, or fixable missing-AC item is left to fix, and `clean` otherwise, optional items included. It lists each `[fix-now]` item in its report in full, as it lists a CRITICAL finding (id, severity, file and line, detail, suggestion, and `systemic:` and **Reproduction** when present), with `[fix-now]` at the start of its title, so the fix pass can act on it. Each of its `follow_ups:` items starts with one of the kinds above.

**Convergence on a re-review.** On a re-review (`review_pass:` 2 or more), a net-new finding on lines changed since the head the previous report read (what the fix pass or feedback pass itself changed) is a `[fix-now]` item only at Medium or above (Critical, High, or Medium in a DEEP report; CRITICAL or WARNING in a QUICK one). Below that it is `optional:`. A finding from an earlier report that is still not fixed keeps the status it had.

**The last feedback pass.** The orchestrator's Step 4f sends `last_feedback_pass: true` to the late-push re-review on its last feedback pass, when a fix pushed now could get no CI run or bot review. That review lists each `[fix-now]` item in `follow_ups:` as `too late: found on the last feedback pass: {item}` instead of for a fix, and returns `fixable-findings` only for a CRITICAL finding or a missing-AC item, which still parks the run. Step 6 files the `too late:` items like any other follow-up.

**The fix loop.** The orchestrator copies every item the review listed for a fix into `findings_to_fix:`, keeping the `[fix-now]` mark (§2). `max_review_fix_passes` still bounds the loop: passes used up with the review still `fixable-findings` is a route-and-stop, as under `limited`.

**Declining an item.** The fix pass may decline an item marked `[fix-now]`, never a CRITICAL finding or a missing-AC item, for one of four reasons: `out of scope`, `needs a decision`, `too large: {what makes it large}`, or `not a defect: {why}`. It reports the item in `applied_findings:` as `- {id/title}: {file}; declined: {kind}: {why}` (§3) and in its `follow_ups:` as `declined: {kind}: {id/title} at {file}:{line}: {why}`, so no item is dropped without a reason. A `declined:` line for an item not marked `[fix-now]` is a failed pass: the orchestrator route-and-stops. The re-review receives the declined lines in `previous_findings:`. When the reason holds, it does not list the item for a fix again and does not repeat it in `follow_ups:`; when it does not hold, it lists the item for a fix again and says why the reason does not hold. When every item a fix pass was sent carried `[fix-now]`, it declined all of them, and it changed no files, the orchestrator skips the fix-pass git check's "changed no files" park and the push, and goes on to the re-review.

**Declined items at Step 6.** Step 6 files a declined item of the first three kinds like any other follow-up, and drops a `not a defect` one with the reason `declined: not a defect: {why}`. When a re-review rejected a decline and a later fix pass fixed the item (its `applied_findings:` line has no `declined:`), the earlier `declined:` follow-up is not filed: its reason is `fixed later in this run: pass {n}`.

**Standalone runs.** A standalone autonomous `work-ticket` or `pr-feedback` fixes a `fixable-findings` review in the loop of `skills/work-ticket/review-head.md`, which follows the same rules: a `[fix-now]` item may be declined with one of the four reasons, never a CRITICAL finding or a missing-AC item, and the next review receives the declines in `previous_findings:`. A declined item is reported as a follow-up the way that skill reports others. A pass that only declined items and changed no files pushes nothing and reviews the same head again.

**PR feedback.** Under `fix-now`, `pr-feedback` defers a valid comment only for one of the first four follow-up kinds above or as `feature:` (a request for new behavior), and treats a valid comment about a defect on lines the PR touched or code it added, a missing test for that code, or a doc or spec error the PR introduced as address-now. A suggestion it does not take is declined or deferred as before. Under `limited` it is unchanged.
