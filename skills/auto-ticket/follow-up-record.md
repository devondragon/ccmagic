# Follow-up kind and severity, and follow-ups kept by an external merge gate

Read by `/ccmagic:auto-ticket` Step 6 (and route-and-stop step 4, contract §4) when it writes the run record's `follow_ups` entries, on every run, and in place of the filing rules when `merge_owner` is not `self`.

Why (2026-12): in the cclens2 rerun, 13 build tickets on a repo an external merge gate merges for filed about 40 follow-up tickets, each one costing a full intake, dispatch, run, review, and gate. On such a repo the gate keeps unfixed findings on a per-repo list and fixes them in batches, so the run hands each finding to the gate through the run record instead of filing it. The gate groups and routes findings by `kind`, ranks them by `severity`, and deduplicates them by `key`.

## `kind`

Every `follow_ups` entry carries `kind`, after `key`. It comes from the kind prefix the item starts with (contract §11), so the same finding gets the same kind on every run and under either `finding_policy`:

| Item starts with | `kind` |
|------------------|--------|
| `pre-existing:` | `pre-existing` |
| `out of scope:`, or a fix pass's `declined: out of scope:` | `out-of-scope` |
| `needs a decision:`, or a fix pass's `declined: needs a decision:` | `decision` |
| `too large:`, or a fix pass's `declined: too large:` | `too-large` |
| `feature:` | `feature` |
| `too late: found on the last feedback pass:` | `pre-existing` |
| `limited:` (`finding_policy: limited`) | `pre-existing` |
| `optional:`, or a fix pass's `declined: not a defect:` | `null` |
| `other failures:` (the work step, work-ticket Step 6) | `out-of-scope` |
| no kind prefix (a step other than review) | `decision` when the item ends in "needs a human decision", else `out-of-scope` |

A `too late:` item is a defect in the PR's own code that the run found too late to fix. Once the PR merges, that defect is in the base branch's code like any other pre-existing one, and the fix is a change to merged code, so it is `pre-existing`. It is not `out-of-scope` (the fix is inside the ticket's scope) or `too-large` (nothing about the fix is large). The item text keeps its `too late:` prefix, so where it came from stays visible. A `limited:` item is the same case for a different reason: a defect the PR introduced that `finding_policy: limited` leaves unfixed.

An `optional:` item and a `declined: not a defect:` item are dropped, not findings, so their `kind` is `null`. With `merge_owner: self` they stay in the record with that reason; under any other `merge_owner` they are left out of the record (below). An item carried over from an earlier run keeps the `kind` the earlier record gave it; when the earlier record has none (a run before 3.34.0), derive it from the item text by the table above.

## `severity`

Every entry also carries `severity`, after `kind`: `critical`, `high`, `medium`, `low`, or `null`. A review item names its finding's severity in brackets right after its kind prefix (review-ticket *Autonomous mode*, under either policy): `[Critical]`, `[High]`, `[Medium]`, or `[Low]` from a DEEP report, and `[CRITICAL]`, `[WARNING]`, or `[INFO]` from a QUICK one. Write it lowercase, with `[WARNING]` as `medium` and `[INFO]` as `low`. An item for a `systemic:` group takes the highest severity in the group. A fix pass's `declined:` item takes the severity of the finding it was sent, from the review report that listed it, only when that pass had `fix_source: review`; a decline from any other fix source has `severity: null`. Every other item (pr-feedback, validate, the work step, an item with no bracketed severity) has `severity: null`.

## Under an external merge gate (`merge_owner` other than `self`)

`merge_owner` is Step 0's `config.merge_owner`. `ccm-context` takes it from `origin/{base}`'s copy of `.claude/ccmagic.local.md` whenever the base has one, so a branch cannot change it, and the external gate dispatches a ticket only when the base's copy names it. The run record's `merge_owner` key carries the same value.

When it is not `self`, Step 6 files no follow-up ticket on any outcome or transport. The gate records follow-ups only from the record of the run whose PR it merges, so that record must hold every finding still open on the PR, including those an earlier parked or handed-off run found. The list Step 6 goes through is every non-empty `follow_ups:` item from every step of this run, plus these items from earlier runs:

- Collect the earlier run summaries, parked notes, and run records on this PR and ticket, parked or not. An item one of them lists as filed is `already filed` with that id, with no comment.
- Carry over every earlier record entry with the reason `kept by {merge_owner}`, and every item an earlier run left for a human to file (`to file`, `create failed`, or an unknown reason). Several earlier entries with one `key` are one item: keep the newest. Drop a carried-over item when a step of this run raised the same key (this run's entry replaces it), or as `fixed since run {earlier run_id}` when the check at the current head shows the defect gone. A carried-over item keeps its earlier `item`, `step`, `key`, `kind`, and `severity`.
- The don't-file reasons `already a ticket`, `duplicate of {item}`, `fixed later in this run: ...`, `fixed since run ...`, `optional suggestion: {why}`, and `declined: not a defect: {why}`. `too minor` is not used: the gate's list is where a finding is dismissed.

A PR closed without merging loses the findings its runs recorded, since the gate reads no record from it. That is accepted: the work was discarded, and a later PR for the ticket finds again whatever still holds.

These parts do not run: the search of the team's open tickets for the key, reading related and mentioned tickets, the "Also raised by run ..." comment, writing a description, `ccm-followup-check`, the decision state, and the prompt-relay "to file" list. The gate deduplicates by key.

**Only real findings go in the record.** Under a `merge_owner` other than `self`, `follow_ups` leaves out every item with `kind: null` (an `optional:` item, a `declined: not a defect:` item) and every item whose reason starts with `fixed later in this run`, `fixed since run`, or `duplicate of`. The summary's Follow-ups section still lists them as not filed, with their reasons. An `already filed` or `already a ticket` item stays in the record with its ticket id, since the gate records it as promoted.

Every other item is recorded with `"ticket": null`, `"reason": "kept by {merge_owner}"`, its `key` (chosen by Step 6's key rule, so the same finding gets the same key on every run), its `kind`, and its `severity`, and with no `description`:

```json
{"item": "pre-existing: [High] src/net/abuse.ts:41 ipMatchesCIDR accepts a prefix over 32", "step": "review-ticket", "ticket": null, "reason": "kept by {merge_owner}", "key": "AbuseManager.ipMatchesCIDR", "kind": "pre-existing", "severity": "high"}
```

A `decision` item keeps the one-line form of contract §11's *Decision follow-ups* (the problem, `A:` and `B:` options each with `(for: ...; against: ...)`, and `Recommended: {letter}. {why}`): The gate builds its decision question from that text alone, with those options and that recommendation, and its auto-decide answers only a question with a recommendation.

`kept by {merge_owner}` is a known don't-file reason, with the configured value as written. The summary's Follow-ups section, and the parked note's Follow-ups line, list each such item as `Kept by {merge_owner}: {item} ({kind}{, {severity}}; from {step}; Follow-up key: {key})`. A tracker write is never needed for one, so nothing here can fail the run.

With `merge_owner: self`, filing is unchanged; the entries carry `kind` and `severity` all the same.
