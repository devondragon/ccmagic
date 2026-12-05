# Extensions

An extension is a separate Claude Code plugin that adds rules to ccmagic's ticket skills for one kind of repository, without changing ccmagic. Typical cases are an external merge gate with its own file rules, a ticket generator whose tickets carry a structured block, or a CI policy kept in a file of its own. A repository opts in by naming the extension in its config. Without that, an installed extension does nothing.

ccmagic never names an extension in its own files. It finds extensions at run time, runs their scripts through one dispatcher (`bin/ccm-ext`), and has its skills read their instructions at named points.

## Making a plugin an extension

1. Declare ccmagic as a dependency in the plugin's `.claude-plugin/plugin.json`, with a version range on the major version whose extension API the plugin uses:

   ```json
   "dependencies": [{ "name": "ccmagic", "marketplace": "ccmagic", "version": "^4.0" }]
   ```

   A plugin in another marketplace also needs `"allowCrossMarketplaceDependenciesOn": ["ccmagic"]` in its marketplace's `marketplace.json`. ccmagic tags each release `ccmagic--v<version>` for version ranges to resolve.

2. Ship `extension.json` at the plugin root:

   ```json
   {
     "name": "example",
     "api": 1,
     "handlers": "bin/example-ext",
     "addenda": {
       "work-ticket": "addenda/work-ticket.md",
       "finish-ticket": "addenda/finish-ticket.md"
     },
     "handshake_keys": ["example_key"],
     "record_keys": ["example"]
   }
   ```

   `name` is lowercase letters, digits, and hyphens. `api` must be the API version this ccmagic reads (1). `handlers` and each addendum are paths relative to the plugin root. `handshake_keys` and `record_keys` are optional.

3. Register the plugin root in a SessionStart hook, so that ccmagic's scripts can find it in every Bash command of the session, subagents included:

   ```bash
   #!/bin/bash
   [ -n "${CLAUDE_ENV_FILE:-}" ] && printf 'export CCM_EXTENSIONS="${CCM_EXTENSIONS:+$CCM_EXTENSIONS:}%s"\n' "$CLAUDE_PLUGIN_ROOT" >>"$CLAUDE_ENV_FILE"
   exit 0
   ```

   `CCM_EXTENSIONS` is a colon-separated list of plugin roots. Append to it; never replace it.

## Turning an extension on in a repository

In `.claude/ccmagic.local.md`:

```yaml
extensions: [example]
```

`extensions` is read from the base branch's copy whenever the base has one, like `merge_owner`, so a branch cannot turn an extension off for its own run. A named extension that is not registered is an error: `ccm-context` lists it under `extensions.missing`, work-ticket, review-ticket, and finish-ticket stop, an autonomous run parks, `/ccmagic:doctor` reports a FAIL, and `ccm-ext run` exits 3. A run never goes ahead without the rules an extension was named to add.

## Handlers

`ccm-ext run [--stdin] POINT ARG...` runs `<root>/<handlers> POINT ARG...` for each active extension, in the order the config names them. Every handler gets the same stdin: `ccm-ext`'s own stdin with `--stdin`, else an empty one, and `CCM_ROOT` (ccmagic's plugin root, for calling `"$CCM_ROOT/bin/ccm-context"` and the other ccmagic scripts) and `CCM_EXT_ROOT` (its own root) in its environment.

A handler prints one JSON value on stdout and exits 0. It exits 2 for a point it does not implement. Any other exit, or output that is not JSON, is an error: `ccm-ext` reports it and exits 3. Skills and agents call only `ccm-ext`, never a handler, so a skill's tool grants never have to name another plugin's files.

| Point | Called by | Arguments and stdin | Output |
|---|---|---|---|
| `classify` | auto-ticket Step 0, the ticket lookup in work-ticket and review-ticket | stdin: the ticket description | `{"grounding": {...}}`: sections to add to the grounding block, which the extension's addenda then read. `{}` when the ticket is not one the extension handles |
| `check` | the anchors below that say so | `STAGE` and arguments the anchor names; stdin as the anchor says | `{"pass": true}` or `{"pass": false, "rule": "...", "detail": "..."}` |
| `ci-policy` | `ccm-ci-status` | `OWNER/REPO BASE-BRANCH` | `{"required": [...], "ignore": [...]}`, `{"none": "why"}`, or `{"error": "why"}`. An entry is `{"name": "...", "app": "..."}` for a check run or `{"context": "...", "creator": "..."}` for a commit status, `app` and `creator` optional. An ignored check that fails does not decide the CI status |
| `record` | auto-ticket Step 6 and route-and-stop | stdin: the run's state as JSON (grounding, step handshakes, PR head and base) | an object whose keys are appended inside the run record's `ccmagic` object, after every key ccmagic writes |
| `followups` | auto-ticket Step 6 | stdin: the grounding block as JSON | `{"sources": [...]}`: more tickets or PRs to collect follow-ups from |

When several extensions implement `ci-policy`, their lists are joined, and an error from any of them is the result.

## Addenda and anchors

Rules that need judgment are prose. An extension writes them in an addendum, one markdown file per ccmagic skill, with one `##` section per anchor it uses:

```markdown
## work.before-work

When the grounding block has an `example:` section, ...
```

Each ccmagic skill marks its anchors with a line naming the anchor. At an anchor the agent reads that section of each active extension's addendum for the skill (the paths are in `ccm-context`'s `extensions.active[].addenda`, and in the grounding block) and follows it. A section may add steps, add a stop, or tighten a rule. It may not loosen a rule the skill states. An addendum with no section for an anchor adds nothing there.

| Skill | Anchors |
|---|---|
| work-ticket | `work.before-work`, `work.rules`, `work.pre-push`, `work.pr-body`, `work.fix-pass`, `work.handshake` |
| review-ticket | `review.criteria`, `review.extra-pass`, `review.report`, `review.verdict` |
| finish-ticket | `finish.preflight` |
| auto-ticket | `auto.step0`, `auto.tracking`, `auto.uat`, `auto.record`, `auto.followups` |
| propose | `propose.check`, `propose.after-write` |
| spec-polish | `polish.preflight`, `polish.round`, `polish.record` |

A rule with one right answer belongs in a `check` handler, which the anchor's section tells the agent to run through `ccm-ext run check ...`, so a skipped paragraph shows up as a failed check.

## Handshake and run record keys

A step agent's handshake may carry the keys in an active extension's `handshake_keys`, after `follow_ups:`, as `key: value` lines. The SubagentStop hook and `ccm-post-review` accept them only while that extension is active.

The run record's `ccmagic` object gets the keys the `record` handlers return. ccmagic writes its own keys first and never lets a handler replace one of them.

## What ccm-ext trusts

`ccm-ext` runs code from the roots listed in `CCM_EXTENSIONS`. That variable is set by SessionStart hooks, and anything able to add a hook or set the session's environment can already run commands in it, so `ccm-ext` adds no new way in. It does refuse what a mistake or a stale install could cause: a `handlers` or addendum path that is absolute or climbs out of its root with `..`, a handlers file that is missing or not executable, and a name that two registered roots both claim (neither is used, so a required name counts as missing).

## Versioning

`api` changes only when a point's arguments or output, an anchor name, or the manifest's shape changes in a way an existing extension would break on. `ccm-ext` refuses a manifest with another `api` value and lists it under `errors`. A new point or a new anchor does not change `api`.
