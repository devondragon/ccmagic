# Follow-up kind and severity, and follow-ups kept by Reeve

Read by `/ccmagic:auto-ticket` Step 6 (and route-and-stop step 4, contract §4) when it writes the run record's `follow_ups` entries, on every run, and in place of the filing rules when `merge_owner` is `reeve`.

Why (RV-213, 2026-12): in the cclens2 rerun, 13 build tickets on a repo Reeve merges for filed about 40 follow-up tickets, each one costing a full intake, dispatch, run, review, and gate. On such a repo Reeve keeps unfixed findings on a per-repo list and fixes them in batches, so the run hands each finding to Reeve through the run record instead of filing it. Reeve groups and routes findings by `kind`, ranks them by `severity`, and deduplicates them by `key`.

## `kind`

Every `follow_ups` entry carries `kind`, after `key`. It comes from the kind prefix the item starts with (contract §11), so the same finding gets the same kind on every run:

| Item starts with | `kind` |
|------------------|--------|
| `pre-existing:` | `pre-existing` |
| `out of scope:`, or a fix pass's `declined: out of scope:` | `out-of-scope` |
| `needs a decision:`, or a fix pass's `declined: needs a decision:` | `decision` |
| `too large:`, or a fix pass's `declined: too large:` | `too-large` |
| `feature:` | `feature` |
| `too late: found on the last feedback pass:` | `pre-existing` |
| `optional:`, or a fix pass's `declined: not a defect:` | `null` |
| `other failures:` (the work step, work-ticket Step 6) | `out-of-scope` |
| no kind prefix (a step other than review, or `finding_policy: limited`) | `decision` when the item ends in "needs a human decision", else `out-of-scope` |

A `too late:` item is a defect in the PR's own code that the run found too late to fix. Once the PR merges, that defect is in the base branch's code like any other pre-existing one, and the fix is a change to merged code, so it is `pre-existing`. It is not `out-of-scope` (the fix is inside the ticket's scope) or `too-large` (nothing about the fix is large). The item text keeps its `too late:` prefix, so where it came from stays visible.

An `optional:` item and a `declined: not a defect:` item are dropped, not findings, so their `kind` is `null`, and Reeve does not keep them. An item carried over from an earlier run keeps the `kind` the earlier record gave it; when the earlier record has none (a run before 3.34.0), derive it from the item text by the table above.

## `severity`

Every entry also carries `severity`, after `kind`: `critical`, `high`, `medium`, `low`, or `null`. A review item names its finding's severity in brackets right after its kind prefix (review-ticket *Autonomous mode*): `[Critical]`, `[High]`, `[Medium]`, or `[Low]` from a DEEP report, and `[CRITICAL]`, `[WARNING]`, or `[INFO]` from a QUICK one. Write it lowercase, with `[WARNING]` as `medium` and `[INFO]` as `low`. A fix pass's `declined:` item takes the severity of the finding it was sent, from the review report that listed it. Every other item (pr-feedback, validate, the work step, an item with no bracketed severity) has `severity: null`.

## Under `merge_owner: reeve`

`merge_owner` is Step 0's `config.merge_owner`. `ccm-context` takes it from `origin/{base}`'s copy of `.claude/ccmagic.local.md` whenever the base has one, so a branch cannot change it, and Reeve dispatches a ticket only when the base's copy says `reeve`. The run record's `merge_owner` key carries the same value.

When it is `reeve`, Step 6 files no follow-up ticket on any outcome or transport. The list it goes through is the same: every non-empty `follow_ups:` item from every step, and the items carried over from earlier runs. These parts of Step 6 still apply:

- Collect the earlier run summaries, parked notes, and run records on this PR and ticket. An item one of them lists as filed is `already filed` with that id, with no comment.
- Carry over an item an earlier run left for a human to file (`to file`, `create failed`, or an unknown reason), and drop it as `fixed since run {earlier run_id}` when the check at the current head shows the defect gone. An entry whose reason is `kept by Reeve` is not carried over: Reeve already has it.
- The don't-file reasons `already a ticket`, `duplicate of {item}`, `fixed later in this run: ...`, `fixed since run ...`, `optional suggestion: {why}`, and `declined: not a defect: {why}`. `too minor` is not used: Reeve's list is where a finding is dismissed.

These parts do not run: the search of the team's open tickets for the key, reading related and mentioned tickets, the "Also raised by run ..." comment, writing a description, `ccm-followup-check`, the decision state, and the prompt-relay "to file" list. Reeve deduplicates by key.

Every other item is recorded with `"ticket": null`, `"reason": "kept by Reeve"`, its `key` (chosen by Step 6's key rule, so the same finding gets the same key on every run), its `kind`, and its `severity`, and with no `description`:

```json
{"item": "pre-existing: [High] src/net/abuse.ts:41 ipMatchesCIDR accepts a prefix over 32", "step": "review-ticket", "ticket": null, "reason": "kept by Reeve", "key": "AbuseManager.ipMatchesCIDR", "kind": "pre-existing", "severity": "high"}
```

`kept by Reeve` is a known don't-file reason. The summary's Follow-ups section, and the parked note's Follow-ups line, list each such item as `Kept by Reeve: {item} ({kind}{, {severity}}; from {step}; Follow-up key: {key})`. A tracker write is never needed for one, so nothing here can fail the run.

Without `merge_owner: reeve`, filing is unchanged; the entries carry `kind` and `severity` all the same.
