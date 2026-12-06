---
name: work-ticket
description: End-to-end ticket workflow. Detects your tracker (Linear, GitHub Issues, or JIRA), looks up the ticket, assigns it to you, moves it to In Progress, triages the work type, creates a branch, executes the work (delegating to /ccmagic:debug for bugs), validates scope, then commits and opens a PR.
user-invocable: true
allowed-tools: Read(*), Write(*), Edit(*), Bash(git:*, gh:*, mkdir:*, timeout:*, gtimeout:*), Bash(${CLAUDE_PLUGIN_ROOT}/bin/ccm-context *), Bash(ccm-context *), Bash(${CLAUDE_PLUGIN_ROOT}/bin/ccm-acceptance *), Bash(ccm-acceptance *), Bash(${CLAUDE_PLUGIN_ROOT}/bin/ccm-openspec-scope *), Bash(ccm-openspec-scope *), Bash(${CLAUDE_PLUGIN_ROOT}/bin/ccm-openspec-version *), Bash(ccm-openspec-version *), Bash(${CLAUDE_PLUGIN_ROOT}/bin/ccm-spec-delta *), Bash(ccm-spec-delta *), Glob(*), Grep(*), Task(*), TodoWrite(*), AskUserQuestion(*), Skill(*)
argument-hint: Ticket ID (e.g. ENG-123, PROJ-456, or a GitHub issue number like 42)
model: inherit
---

# /work-ticket — End-to-End Ticket Workflow

Given a ticket ID, handles the full development lifecycle from ticket lookup through PR creation. Works with Linear, GitHub Issues, or JIRA.

**On invocation, announce:** "I'll resolve your tracker, look up the ticket, classify it (quick fix / complex feature / debugging), create a branch, execute the work, review it, and open the PR. I'll pause at the classification and PR steps for your confirmation."

## Sacred Rule: Never Guess Ticket Content

**If the ticket cannot be found, stop immediately and tell the user. Do not infer, guess, or fabricate what the ticket might contain.** The ticket system is the source of truth.

---

## Step 0: Load project settings & resolve tracker

### 0a. Load settings

Run:
```bash
"${CLAUDE_PLUGIN_ROOT}/bin/ccm-context" {TICKET-ID}
```

It prints JSON with the resolved `config` (project `.claude/ccmagic.local.md` over user `~/.claude/ccmagic.local.md` over built-in defaults), the `ticket_id` from the argument (a leading `#` is stripped), its `ticket_kind` (`integer` or `key`), a `tracker_hint`, `gh_available`, the current `branch`, and `base_branch`. Use those values; do not re-read the config files or re-derive them yourself. If its `extensions.missing` is not empty, stop and name each one: the repository's config requires that extension and it is not installed (`docs/extensions.md`). Relevant `config` keys:

- `tracker` (`linear` | `github` | `jira` | `auto`, default `auto`)
- `ticket_url_base` (for display links)
- `ticket_id_regex` (defaults to `[A-Z][A-Z0-9]+-[0-9]+`)
- `github_repo` (`owner/repo`, only used when tracker is GitHub)

The `ccm-*` scripts are also on the Bash `PATH` while the plugin is enabled. If the `${CLAUDE_PLUGIN_ROOT}/bin/` path doesn't resolve (for example, the variable wasn't expanded), call it by bare name: `ccm-context`.

### 0b. Resolve tracker (cascade — runs when `tracker: auto` or unset)

1. **Ticket shape hint:** read `tracker_hint` from `ccm-context`. `github` (an integer ID such as `42`) leans GitHub when `gh_available` is true. `linear` or `jira` means a key-shaped ID (such as `ENG-123`) whose `ticket_url_base` points at that tracker; `linear-or-jira` means it could be either.
2. **MCP probe:** check which tools are available in the current session.
   - Linear MCP: a Linear MCP **server** available to the session — case-insensitive `mcp__*[Ll]inear*__get_issue` (e.g. `mcp__claude_ai_Linear__get_issue`, `mcp__plugin_linear_linear__get_issue`, or Cyrus's lowercase `mcp__linear__get_issue`), **including a server that is registered but still connecting** (see contract §7 for the full availability rule + load-with-retry).
   - Atlassian/JIRA MCP: any tool matching `mcp__*atlassian*__*` or `mcp__*Atlassian*__*`.
   - Pick the first match. If both Linear and JIRA MCPs are available, prefer Linear unless `ticket_url_base` looks JIRA-shaped (`*.atlassian.net`).
3. **CLI probe:** `command -v gh && gh repo view --json nameWithOwner 2>/dev/null` — if available and inside a repo, GitHub is a candidate.
4. **Branch hint:** if the current `branch` from `ccm-context` matches `config.ticket_id_regex`, prefer whichever tracker `ticket_url_base` points at.
5. **Ambiguous:** ask the user via `AskUserQuestion`. Offer to write the choice to `.claude/ccmagic.local.md` so they're not asked again.
6. **Prompt-relay fallback:** if the contract §7 detection rule matches (`skills/auto-ticket/autonomous-contract.md` §7), resolve `tracker: linear` with `transport: prompt-relay` instead of stopping — do not fall through to item 7.
7. **None available:** stop. Tell the user: "I couldn't find a Linear MCP, GitHub CLI, or Atlassian MCP. Install one or set `tracker:` in `.claude/ccmagic.local.md`."

Record the resolved tracker (`linear`, `github`, or `jira`) and transport (`mcp` or `prompt-relay`) for use in steps 1, 2, and 8.

Transport resolution depends on how this skill was invoked. **When invoked with a grounding block that carries a `transport:` value (orchestrated/autonomous runs — contract §2), trust that value and do not re-detect** — the orchestrator resolved transport once for the whole run, so every sub-step stays consistent. **Only when running standalone (no grounding block)** do you resolve transport yourself: whenever the tracker is `linear` — pinned in config or detected via the cascade — apply the contract §7 detection rule (`skills/auto-ticket/autonomous-contract.md` §7, including its server-availability rule and load-with-retry) to set `transport: mcp | prompt-relay`. A pinned `tracker:` skips the cascade above, never standalone transport resolution.

---

## Step 1: Look up the ticket

Validate `ticket_id` against `config.ticket_id_regex`, or accept it when `ticket_kind` is `integer` (GitHub). `ccm-context` takes the argument as given and does not check it against the regex. Then fetch the ticket using the resolved tracker:

### Linear

Use the available Linear MCP tool (e.g. `mcp__claude_ai_Linear__get_issue`) with the ticket ID. Extract:

- `title`
- `description`
- `state.name` (current status)
- `assignee`
- `labels` and `priority` (helpful for triage)
- URL: from the response, or `{ticket_url_base}/{TICKET-ID}` if available

**Under prompt-relay** (contract §7), **or when orchestrated** (`orchestrator:` in the grounding block, contract §8, any transport): skip the fetch and read `title` and `description` (and any acceptance criteria) from the grounding block's `ticket_content:` section (contract §2). If that section is absent, stop with the setup-error message per contract §7 `fetch_ticket` (orchestrated: emit `needs-human` per contract §8); never guess, and never spawn a helper to fetch it. The "If not found" stop text below applies only to the MCP path.

<!-- ccmagic:spec-only -->
**Only when the grounding block has a `spec:` section** (a Reeve spec ticket, contract §2), and not on a fix pass: before any other work, check the ticket against the checkout, as its own Bash call:

```bash
"${CLAUDE_PLUGIN_ROOT}/bin/ccm-openspec-scope" --precheck --repo {spec.repo} {spec.change} {spec.section}
```

It checks that `section` is not `parent` (the parent carries no work), that `repo` is this checkout's `owner/name` ignoring case, that `openspec/changes/{change}/tasks.md` exists, for a section that `tasks.md` has a `## {section}.` heading with at least one task, and for the archive that no folder under `openspec/changes/archive/` is already this change's archive. Exit 0: keep its `tasks` (the section's task ids, or every task id for the archive) and `unchecked` lists for Steps 5 to 7. Any other exit: stop with `needs-human`, `reason: spec ticket check failed ({rule}): {detail}` (or `cannot run the spec ticket check: {detail}` when it printed no `rule`), before creating a branch or changing a file.
<!-- /ccmagic:spec-only -->

### GitHub

```bash
gh issue view {N} --repo {github_repo or auto-detected} --json title,body,state,assignees,labels,url
```

Extract `title`, `body` (treat as description), `state`, `assignees`, `labels`, `url`.

### JIRA

Use the available Atlassian MCP tools (e.g. `mcp__plugin_atlassian_atlassian__*` or `mcp__claude_ai_Atlassian__*`). Common operations: get issue by ID, update assignee, transition status, add comment. Extract `summary` (title), `description`, `status.name`, `assignee`, `issuetype.name`, URL.

### If not found

Stop. Tell the user:

> "I could not find ticket `{TICKET-ID}` in {tracker}. Please verify the ticket ID and confirm the tracker integration is connected."

Do not proceed.

---

## Step 2: Assign the ticket and move to In Progress

Under prompt-relay (contract §7), skip this step entirely — the harness already assigned the ticket and moved it to In Progress on assignment. When orchestrated (contract §8), skip it too: the orchestrator already did it.

### Linear

Use the Linear MCP tool to save the issue with the current user as assignee and state transitioned to "In Progress" (or the closest equivalent in the workflow).

### GitHub

```bash
gh issue edit {N} --add-assignee @me
# GitHub issues don't have a built-in "In Progress" state — labels are commonly used.
# If a project board with an "In Progress" status exists, the user can configure that;
# otherwise add a label if one is defined in .claude/ccmagic.local.md, else skip silently.
```

### JIRA

Use the available Atlassian MCP tools to assign to current user and transition to "In Progress".

**If this step fails:** Warn the user ("Could not update ticket status — continuing with local work"), then proceed. Work can happen even if the ticket update failed.

---

## Step 3: Triage the ticket

Read the full ticket title and description carefully. Reason about the type of work this represents.

Present your classification to the user in this exact format:

```
Ticket: {TICKET-ID} — "{title}"
Classification: {Quick Fix | Complex Feature | Debugging}
Reasoning: {2-3 sentences explaining your reasoning, citing specific evidence from the ticket}
Proposed branch: {branch-name}

Is this classification correct? (yes / quick fix / complex feature / debugging / cancel)
```

**Classification rules:**

- **Quick Fix** — Small, bounded change. Likely touches one or two files. No new abstractions, no new UI flows, no API contract changes. Examples: typo fix, wrong color, off-by-one error, missing null check, single config value change.
- **Complex Feature** — New capability that introduces new abstractions, UI flows, or API behavior. Touches multiple files. Has multiple acceptance criteria or a non-trivial implementation path.
- **Debugging** — The ticket reports something "not working", "broken", a regression, an unexpected error, or incorrect behavior. The root cause is unknown. The ticket describes symptoms, not a solution.

Wait for the user to confirm or override before proceeding. If they cancel, stop.

---

## Step 4: Create the feature branch

Check `git branch --show-current`.

If already on a branch that contains `{TICKET-ID}` (matched against `ticket_id_regex`, or the literal integer for GitHub issues), use it — skip branch creation.

Otherwise derive a slug from the ticket title: lowercase, kebab-case, max 40 characters, no special characters. Create the branch using the prefix matching the confirmed classification:

| Classification | Branch prefix |
|----------------|---------------|
| Quick Fix (bug) | `bugfix/{TICKET-ID}-{slug}` |
| Quick Fix (chore/maintenance) | `chore/{TICKET-ID}-{slug}` |
| Complex Feature | `feature/{TICKET-ID}-{slug}` |
| Debugging | `bugfix/{TICKET-ID}-{slug}` |

For GitHub issues use the integer as the `{TICKET-ID}` segment (e.g. `bugfix/42-fix-cart-total`).

```bash
git checkout -b {branch-name}
```

---

## Step 5: Execute the work

<!-- ccmagic:spec-only -->
**Only when the grounding block has a `spec:` section.** The ticket is one section of an OpenSpec change, or the change's archive. The rules below come on top of the path you take, and nothing here applies to any other ticket.

For a section (`section:` is a number N):

- Read section N's task lines from `openspec/changes/{change}/tasks.md` in the checkout (the `tasks` list from Step 1). They are the work: the ticket body's copy can be older, and when the two lists differ, say so in the PR body ("the ticket listed 2.1, 2.2; tasks.md section 2 now lists 2.1, 2.2, 2.3") and build what `tasks.md` says. You may read `proposal.md`, `design.md`, the change's delta specs, and `openspec/specs/**` for context.
- Implement section N's tasks, and only those. Then change each of section N's checkboxes from unchecked to `[x]`, and change no other character in `tasks.md`.
- Change nothing else under `openspec/`: no other section's box or text, no text of your own tasks, no `proposal.md`, `design.md`, delta spec, or `.openspec.yaml`, no other change's folder, nothing under `openspec/changes/archive/`, `openspec/specs/`, or `openspec/config.yaml`.
- Run no `openspec` command that writes (`openspec archive`, `openspec new`, and the like). `openspec validate --all --strict --no-interactive` only reads, and may be run.
- A task you cannot do as written (wrong, impossible, or needing a decision) is a `needs-human` stop whose `reason` names the task id and why. Never edit the task text to match what you built. Never open a PR that ticks only some of the section's tasks: if you can do only some, stop with `needs-human` naming the ones left.

For the archive (`section: archive`), run the *Archive procedure* below in place of this step's paths and of Step 6.

#### Archive procedure

`{base-ref}` below is `origin/{base-branch}` after `git fetch origin {base-branch}` (its own Bash call), so the check sees the base tip the merge gate sees; with no `origin` remote it is `{base-branch}`. Run each command as its own Bash call, at the repository root.

1. Run `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-openspec-version"` (the bare name only when the path form is not found or is denied) and read its JSON. On `status` `ok`, continue. On `newer` (a later 1.x release), continue and print one warning line: `OpenSpec {version} is newer than {tested}; the format rules were checked against {tested}.` On `too-old`, `unsupported`, or `missing` (exit 1), stop: `reason: openspec {version, or "missing or unreadable"}; the archive needs {tested} or a newer 1.x release (npm i -g @fission-ai/openspec@{tested})`.
2. Read `.openspec.yaml` and `tasks.md` in `openspec/changes/{change}/`.
3. Every task in `tasks.md` must be checked: the `unchecked` list from Step 1 is empty. Otherwise stop, naming the unchecked task ids. (`openspec archive` archives over unchecked tasks with only a warning, so this step is what enforces it.)
4. Run `openspec archive {change} --yes`, with no other flag (not `--skip-specs`, not `--no-validate`).
5. Run `openspec validate --all --strict --no-interactive`. A failure stops with the validator's first lines, joined into one line, as the reason. Never edit a file to make validation pass, a placeholder Purpose included.
6. Run `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-openspec-scope" --worktree {change} archive {base-ref}`. Unless it exits 0, stop: `reason: spec scope check failed ({rule}): {detail}`.
7. Continue with Step 7 (commit, push, and open the PR). The handshake's `tasks_done:` is `[]`.

A stop in any of steps 1 to 6 ends the same way: restore the worktree with two separate Bash calls, `git checkout -- openspec` and then `git clean -fd -- openspec`, open no PR, and return `needs-human` with the reason.
<!-- /ccmagic:spec-only -->

<!-- ccmagic:plain-delta -->
**Only when the base has `openspec/specs/` and the grounding block has no `spec:` section, and the ticket description contains `openspec archive`** (it may be the archive ticket of a Reeve requirements approval, RV-136), and not on a fix pass. Read `${CLAUDE_SKILL_DIR}/spec-delta.md` and run its *Approval check*. When it finds the approval's archive ticket, run that file's *Approval archive procedure* in place of this step's paths, the spec delta block at the end of this step, and Step 6.
<!-- /ccmagic:plain-delta -->

### Acceptance tests (all paths)

Reeve can write a ticket's acceptance tests in a separate tests ticket that merges before the build (RV-134); `${CLAUDE_SKILL_DIR}/acceptance.md` holds the rules. When the description carries a `reeve:acceptance` block, the ticket is a tests ticket: follow that file's *Tests ticket* section, which writes only the tests and the marker and treats "Criteria to test" as input, not scope. Otherwise, before the path you take, run that file's `ccm-acceptance` find check; when the ticket has acceptance tests, follow its *Build with acceptance tests* section: delete the marker, run the tests, never edit them, and stop naming a test that cannot pass.

### Quick Fix path

1. Implement the fix directly in this session. Read the relevant files first to understand the codebase. Make the minimal change that addresses the ticket scope. Follow the project's coding standards from `context/conventions.md`.
2. Do not over-engineer. If the fix is genuinely one line, make it one line.
3. **Run `/ccmagic:review`** on the change. The auto-router will usually pick QUICK for a one-or-two-file fix and DEEP if it touches risky paths. Address any CRITICAL findings before moving on. A fix made after the review is code the review did not read, so Step 7's review head check reviews the pushed head again.

### Complex Feature path

Implement the feature inline in this session, following these phases:

1. **Discovery** — read the ticket carefully, identify acceptance criteria.
2. **Exploration** — use `/ccmagic:analyze-impact` if the change touches risky paths, or read the relevant files directly to understand existing patterns.
3. **Clarifying questions** — ask the user about any underspecified details. Do not guess.
4. **Architecture** — propose a brief implementation plan before writing code; pause for confirmation on non-trivial designs.
5. **Implementation** — write the code following `context/conventions.md`.
6. **Review**: invoke `/ccmagic:review-ticket` so the review is grounded in the ticket scope. Address CRITICAL findings and, under `finding_policy: fix-now`, `[fix-now]` items, or decline a `[fix-now]` item with a reason (contract §11). Note the commit the review read (`git rev-parse HEAD`); a fix after it gets a second review at Step 7's review head check.

> If you want the multi-agent feature workflow (parallel codebase exploration, architecture review), consider `/ccmagic:research` for the exploration phase and `/ccmagic:codex-review` for the review phase.

**Scoping a broad ticket:** when the ticket is too broad to ship whole and you narrow it to a slice (deferring the rest with rationale), prefer shipping the **lower-risk** slice first. If the retained slice introduces a new latent-failure mode — an aggressive caching policy, a destructive migration, an auth change — call that out explicitly in the PR body so reviewers and future readers see the risk you took on.

### Debugging path

Invoke the `ccmagic:debug` skill via the Skill tool. Pass the ticket details as context:

```
Bug report: {TICKET-ID} — {title}

Symptoms: {description}

{any reproduction steps or error messages from the ticket}
```

The debug skill runs its systematic investigation. After it finishes, **run `/ccmagic:review-ticket`** on the resulting fix — debug focuses on correctness of the fix, not code quality or ticket coverage. A fix made after that review is reviewed again at Step 7's review head check.

### Build and test runs (all paths)

Never disable, skip, or loosen a test or a check to make it pass: no skip or expected-to-fail marking, no weaker assertion, no excluded file, no raised threshold. Fix the code, or change a test only because the ticket changes the behavior it checks, and say so in the PR body. A test you cannot make pass any other way is a stop: `needs-human` naming the test (interactive: tell the user).

On JVM projects each build tool invocation is slow, so keep the count down:

- Skip separate compile-only runs (`compileJava`, `compileTestJava`, `mvn compile`) when a test run follows. Go straight to the narrowest test run that covers the change: `./gradlew test --tests <pattern>` or `mvn test -Dtest=<pattern>`. It compiles main and test sources on the way.
- Use a compile-only run only when no test is ready to run yet, such as while scaffolding.
- Batch related test classes into one run (`--tests 'com.example.cart.*'`, or several `--tests` flags; `-Dtest=CartTest,CheckoutTest` for Maven) instead of several single-class runs.

---

<!-- ccmagic:plain-delta -->
**Only when the base has `openspec/specs/` and the grounding block has no `spec:` section** (a plain ticket in a repository with OpenSpec specs), and not on a fix pass. A plain ticket that changes specified behavior carries its own spec delta, archived in the same PR as the code. After the implementation and before Step 6, read `${CLAUDE_SKILL_DIR}/spec-delta.md` and follow its *Spec delta* section: it decides whether specified behavior changed, writes and archives the delta when it did, and gives the run's `spec_delta`. A branch that already carries the archive from an earlier run keeps it, whichever run made it, and reports its folder. A requirements approval's archive ticket skips this block: its *Approval archive procedure* runs instead.
<!-- /ccmagic:plain-delta -->

## Step 6: Validate scope

After work is complete (regardless of path), re-read the original ticket title and description. Compare against what was actually built.

**`{base-branch}`** is the `base_branch` field from the `ccm-context` call in Step 0a: the repo's default branch from `gh`, or `develop` (local or `origin/develop`) when `gh` can't answer, otherwise `main`. Do not re-derive it.

Then run:

```bash
git diff {base-branch}...HEAD --stat
git diff {base-branch}...HEAD
```

Read the changed files to confirm the implementation aligns with the ticket. **A criterion that needs an out-of-scope change.** When meeting an acceptance criterion would mean changing something the ticket's out of scope section excludes (another ticket's flaky test, for one), do not make that change. Meet the criterion as far as the ticket's own change can, and name the other failures in the PR body by test name. In autonomous mode they also become a follow-up, filed or matched to an existing ticket as the follow-up rules say (orchestrated: a `follow_ups:` item that starts with `other failures: ` and names each test and its file, which auto-ticket files or matches by its key and adds to the PR body in its Step 4g). Such a criterion counts as addressed: it is not a gap and not a `needs-human` reason.

**Invariant self-check.** Identify any invariant the change's correctness or safety depends on — *especially one the change itself asserts* in a comment, doc, or the PR body (e.g. "every /js asset is fingerprinted", "all callers hold the lock"). Verify each one actually holds repo-wide with a search across every mechanism that could violate it, before shipping. A violated invariant is a gap like any unmet acceptance criterion: close it, or surface it (autonomous mode: close it or `needs-human` — never ship on a premise the repo violates).

On a tests ticket (a `reeve:acceptance` block), the criteria are the block's own "Acceptance criteria"; its "Criteria to test" are the parent's, and are input (`acceptance.md`). On a build with acceptance tests, each acceptance test is a criterion too.

For each acceptance criterion or stated goal in the ticket, report:
- **Addressed** — describe how.
- **Partially addressed** — explain the gap.
- **Not addressed** — ask the user how to proceed.

If there are gaps, offer two options:
1. Continue working to address them.
2. Proceed to commit and note the gaps in the PR description.

<!-- ccmagic:spec-only -->
**Only when the grounding block has a `spec:` section, for a section ticket** (the archive procedure in Step 5 ran its own check). Before the first push, check the branch's OpenSpec files with the merge gate's file rules, as its own Bash call, with `{base-ref}` as in Step 5's *Archive procedure*:

```bash
"${CLAUDE_PLUGIN_ROOT}/bin/ccm-openspec-scope" --worktree {spec.change} {spec.section} {base-ref}
```

`--worktree` includes the uncommitted changes to tracked files, staged new files, and untracked files under `openspec/` (it skips untracked files elsewhere, such as session files, and anything that is not a regular file or a symlink). Exit 0: keep its `tasks_done` list for the handshake. Exit 1: a rule failed; fix what it names when the fix is within the section rules (for example a box you ticked by mistake), and run it again; otherwise stop with `needs-human`, `reason: spec scope check failed ({rule}): {detail}`, before committing. Any other exit: stop with `needs-human`, `reason: cannot run the spec scope check: {detail}`.
<!-- /ccmagic:spec-only -->

> Note: scope validation is complementary to the code review run in Step 5 — review checks code quality, scope validation checks ticket coverage. Both matter. If you ran `/ccmagic:review-ticket` in Step 5, the scope drift section already gives you a head start here.

---

## Step 7: Commit and open PR

### Commits

Invoke `/ccmagic:push` to commit the work. The commit-format hook (installed alongside ccmagic) will validate the conventional-commit format post-commit.

If there are multiple logical groups (e.g. model changes, then API changes, then UI changes), invoke push once per group so each commit stays focused.

### PR

Invoke `/ccmagic:pr`. The PR skill will:
- Detect the base branch (the `base_branch` from `ccm-context`, unless `context/branching.md` names another).
- Compose the PR title and body using the standard template.
- Include the ticket link as `{ticket_url_base}/{TICKET-ID}` (or the GitHub issue URL).

Confirm the PR with the user before creating it.

**Draft until finish.** When `draft_until_finish` is `true` (a `draft_until_finish: true` line in the grounding block, else the `config` object from `ccm-context`), create the PR as a draft: pass `--draft` to `gh pr create`. `/ccmagic:finish-ticket` marks it ready for review at its Step 5b. Never mark it ready here, and never in a fix pass. Absent the key, or with `false`, open the PR as before.

<!-- ccmagic:plain-delta -->
**Only when the base has `openspec/specs/` and the grounding block has no `spec:` section** (Step 5's spec delta block ran its decision). The PR body gets a `## OpenSpec` section, one of:

- `Spec delta: archived as {spec_delta}/.` then one line per capability naming each requirement and its operation (`inbox: MODIFIED "Inbox expiry"`), then `Strict validation passed after the archive (openspec {version}).`
- `Spec delta: none. No specified behavior changed: {one sentence}.` naming the requirements you checked as `openspec/specs/{cap}/spec.md:{line}`, or `no capability covers {area}`.
- For a requirements approval's archive ticket: `Approval archive: archived {change} as {spec_delta}/, tasks left unchecked as the approval wrote them.` then `Strict validation passed after the archive (openspec {version}).` The PR body says the PR carries only the result of `openspec archive {change} --yes`.
<!-- /ccmagic:plain-delta -->

After the PR is created, capture the PR URL returned by `gh pr create`. **Review head check (RV-178).** Then, and again after any later push to the PR branch in this run (a fix of a review finding, a fix for PR feedback, a merge of the base), and before Step 8 moves the ticket to In Review or the `done` handshake: read `${CLAUDE_SKILL_DIR}/review-head.md` and run its check. It reads the PR head with `gh pr view {PR_NUMBER} --json headRefOid --jq .headRefOid`, reruns `/ccmagic:review-ticket` on the new head when the last review read another commit (or uncommitted changes that were edited after it), and confirms the report's `head:` equals the PR head. Skip it when orchestrated (`orchestrator:` in the grounding block): `/ccmagic:auto-ticket` re-reviews the pushed head itself. In autonomous mode a review that cannot be brought to the PR head is `needs-human`, never `done`.

---

## Step 8: Update ticket with PR link and move to In Review

Once the PR exists, update the ticket to reflect that work is ready for review.

### Linear

Save the issue with state transitioned to "In Review" (or the closest equivalent — Linear teams often customize this). Add the PR link via the `mcp__*Linear*__create_attachment` tool, or as a comment using `save_comment` if attachments aren't available.

**Under prompt-relay** (contract §7), **or when orchestrated** (contract §8, any transport, for every tracker below): make no tracker write; report the intended state via the handshake's `requested_state: In Review` field (contract §3). The PR URL travels in the run summary; the tracker's GitHub integration auto-links the PR via the branch name. Never a failure — the "If transition fails" note below applies only to the MCP path.

### GitHub

```bash
gh issue comment {N} --body "PR ready for review: {pr_url}"
# Optionally update labels or project board status if configured.
```

GitHub issues don't auto-transition; the PR-to-issue link (via `Closes #N` in the PR body) handles closure on merge.

### JIRA

Use the available Atlassian MCP tools to transition the issue to "In Review" (or "Ready for Review"). Post a comment in this format:

```markdown
## Pull Request Ready for Review

**PR:** [{pr_title}]({pr_url})

Work is complete and ready for code review. See the PR for full details on changes, testing instructions, and checklist.
```

### If transition fails

Warn the user ("Could not move ticket to In Review — continuing"), then proceed. If the comment also fails, provide the PR URL so the user can add it manually.

---

## Autonomous mode

`/ccmagic:work-ticket` runs interactively by default. Autonomous mode is **opt-in and additive** — it changes behavior only at the human-gates listed below; every other step (tracker resolution, lookup, branching, execution, ticket updates) is unchanged.

### When autonomous mode is active

Autonomous mode is ON when the first present signal (in priority order) resolves truthy:

1. `--autonomous` in the skill arguments.
2. An `autonomous: true` line in the grounding/context block a parent skill (e.g. `/ccmagic:auto-ticket`) prepends when invoking this skill.
3. `autonomous: true` in `ccmagic.local.md` frontmatter — the project file `.claude/ccmagic.local.md` first, then the user file `~/.claude/ccmagic.local.md`.

Absent all three, run the interactive path exactly as documented above. In autonomous mode, announce instead: "Running `{TICKET-ID}` unattended — I'll classify, branch, implement, review, and open the PR without pausing, and park the ticket for a human if I hit a material decision."

Also read these keys from `.claude/ccmagic.local.md`: `needs_human_state:`, `needs_human_label:`.

**Orchestrated vs. standalone.** If the signal came from a parent's grounding block (#2), the parent owns routing — on a `needs-human` outcome, emit the handshake and stop, and let the parent park the ticket. If the signal came from `--autonomous` or config (#1/#3) with no parent, this skill is the top-level autonomous entry point — perform **route-and-stop** yourself before emitting the handshake.

**No tracker I/O when orchestrated.** With `orchestrator:` in the grounding block, the orchestrator owns every tracker read and write on every transport (contract §8): Step 1 reads the ticket from `ticket_content:`, Step 2 is skipped, and Step 8 only reports `requested_state: In Review`. Deferred items go in `follow_ups:` as short descriptions; don't file tickets. Never spawn a helper agent to reach the tracker. Standalone runs keep the tracker steps as written.

### Behavior at each human-gate

- **Step 3 (Classification):** do not ask. Proceed with your own classification and reasoning; record both in the PR body ("Autonomous classification: {class} — {reasoning}"). No pause.
- **Step 5 (Complex Feature — clarifying questions & architecture plan):** do not pause.
  - If a **material** implementation choice would be a guess — the ticket is underspecified, or ambiguous acceptance criteria change the approach — stop with `needs-human` (the `reason` names the specific decision needed).
  - If only minor/cosmetic unknowns remain, pick the reasonable option and note the choice in the PR body.
  - Record the implementation/architecture plan as a **PR comment** after the PR is created (Step 7) instead of pausing for confirmation.
- **Step 6 (Validate scope):** a missing acceptance criterion means **not done**: keep working to close it. Never take the interactive "commit with gaps noted" option and never treat a partial as shippable. If a gap genuinely cannot be closed within the ticket's scope, stop with `needs-human` (the `reason` lists the unmet AC). A criterion that only an out-of-scope change could meet fully is not such a gap: meet it as far as the ticket's change can and report the rest, as *A criterion that needs an out-of-scope change* above says.
  A visual criterion (one that asks for a screenshot or names a visible UI state: a page, a layout, a mode or element shown on screen) is not a gap this step can close by looking: implement what it describes, and leave the looking to auto-ticket's visual check or its UAT checklist. A visual criterion is never a `needs-human` reason by itself.
- **Step 7 (PR confirmation):** create the PR without pausing.
- **Sub-skills:** when invoking `/ccmagic:review`, `/ccmagic:review-ticket`, `/ccmagic:debug`, or `/ccmagic:push`, prepend the same autonomous grounding block so they don't pause either. Address CRITICAL review findings, and under `finding_policy: fix-now` `[fix-now]` items, before proceeding; if a CRITICAL finding can't be resolved in-scope → `needs-human`, while a `[fix-now]` item that can't is declined with a reason (contract §11, `review-head.md` step 4) and reported as a follow-up.

### Fix pass (orchestrated)

When the grounding block carries `fix_pass:`, `/ccmagic:auto-ticket` is sending back findings on the work already in the PR (contract §2, *Fix passes*): review findings from its Step 3 (`fix_source: review`), unmet visual criteria from its Step 2b (`fix_source: visual`), failed local checks from its Step 4b (`fix_source: validate`), or the conflicts of a merge of the base into the branch from its Step 0b or 4c (`fix_source: conflict`, which follows `${CLAUDE_SKILL_DIR}/base-conflict.md` in place of items 1 to 3 and 5 below), listed in the `findings_to_fix:` section. Do not re-implement the ticket. Read the ticket from `ticket_content:` for scope, skip Steps 2 to 4 (no classification; stay on the current branch, the PR's head, and create or switch no branch), and in place of Steps 5 to 8:

1. **Apply every listed item, and only those.** For a review finding, apply its fix, or for an item marked `[fix-now]` (contract §11) decline it when its fix is out of scope, needs an owner's decision, is too large for this PR (say what makes it large), or it is not a defect, reporting it as item 6 says and in `follow_ups:` as `declined: {kind}: {id/title} at {file}:{line}: {why}` (for a `needs a decision` decline, `{why}` is the problem, the lettered options each with `(cost: ...)`, and `Recommended: {letter}. {why}`, in contract §11's *Decision follow-ups* form); never decline a CRITICAL finding or a missing-AC item; for a missing-AC item, close the gap. For a validate failure, fix the cause of the failing check; never disable, skip, or loosen a check or test to make it pass. For a visual item (`fix_source: visual`), Read the screenshot at the item's path and change the UI so the criterion holds; an item with id `harness` is a build or startup failure caused by this change, so fix its cause. Change nothing the items don't need.
2. **Fix a `systemic:` finding as a class.** Apply the fix to every enumerated instance, then re-run the enumeration search yourself, across every mechanism that could carry the pattern and not only the syntax of the reported instance, to catch stragglers. Never point-fix only the reported line.
3. **Apply contract §9 to a security finding**, or to any finding whose correctness depends on an invariant over untrusted input: run the verifier's triggering inputs (the finding's **Reproduction**) against the fix, rerun any fuzzed or enumerated corpus within the scratch-program limits (`timeout -k 5 60`, or `gtimeout -k 5 60` on macOS; the smallest corpus that shows the behavior), and add a property or parameterized test stating the invariant. If the fix still fails any of those inputs, keep fixing within the pass; if it cannot be made to pass, stop with `needs-human` (the `reason` names the finding and the first failing input, escaped as in `reproduction:`).
4. **Run the narrowest tests that cover the changes** (see *Build and test runs*), plus the invariant tests from item 3.
5. **Leave the changes uncommitted.** No `git add`, `git commit`, `git push`, or `gh pr` command: the orchestrator's push step commits and pushes the pass, and only after a `done`.
6. **Report** an `applied_findings:` section (one line per listed item, `- {id/title}: {file}`, with `; invariant test: {test file and name}` for an item fixed under §9, or `; declined: {kind}: {why}` for a `[fix-now]` item declined under item 1) and, when there is something for the commit body (a §9 corpus sampled down, an invariant derived from a finding with no inputs), a `commit_notes:` section with lines of the form `- {file}: {note}`, naming the repository file the note concerns (for a §9 note, the invariant test), both `~~~`-fenced, just before the handshake (contract §3).

<!-- ccmagic:plain-delta -->
**Only when the base has `openspec/specs/` and the grounding block has no `spec:` section.** A fix pass changes nothing under `openspec/` unless a listed item concerns the spec delta; for such an item, and on a requirements approval's archive ticket, follow the *Fix pass* section of `${CLAUDE_SKILL_DIR}/spec-delta.md`. A fix pass that changed the delta carries `spec_delta:` with the new value; every other fix pass leaves `openspec/` alone and emits no `spec_delta:` line.
<!-- /ccmagic:plain-delta -->

<!-- ccmagic:spec-only -->
**Only when the grounding block has a `spec:` section.** A fix pass follows Step 5's section rules too: it changes nothing under `openspec/`, ticks and unticks no box, and before it reports `done` it runs the Step 6 scope check (for the archive, `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-openspec-scope" --worktree {change} archive {base-ref}`); a failure is a `needs-human` naming the rule. Its handshake carries `tasks_done: []`.
<!-- /ccmagic:spec-only -->

On a tests ticket or a build with acceptance tests, a fix pass also follows `${CLAUDE_SKILL_DIR}/acceptance.md` and runs its `ccm-acceptance` check before it reports `done`.

An item that cannot be fixed within the ticket's scope → `needs-human` naming it (an item marked `[fix-now]` is declined instead, item 1). The handshake on a fix pass has no `requested_state:`:

```
status: done | needs-human
reason: <"fix pass {n} ({fix_source}): applied {k} items" on done; the item that could not be fixed on needs-human>
follow_ups: [<anything noticed outside the listed items>]
```

### Route-and-stop (park the ticket) — top-level entry points only

1. Do **not** create a throwaway/partial PR as if the work were done.
2. Move the ticket to `needs_human_state`. If that state/transition doesn't exist in the tracker, apply `needs_human_label` if configured and/or leave the state unchanged. On **GitHub** (no custom states), always apply `needs_human_label` — create it first if missing (`gh label create "{needs_human_label}" 2>/dev/null || true`) so `gh issue edit {N} --add-label "{needs_human_label}"` can't fail on a first-time park.
3. Post a ticket comment (and a PR comment if a PR already exists) stating exactly what needs a human and why (the `reason`).
4. Emit the handshake with `status: needs-human`. Exit cleanly — never wait for input.

**Under prompt-relay** (contract §7): apply contract §4's *Under the prompt-relay transport* adjustments — no state move or label (step 2's Linear writes are skipped), post the parked note to the PR only, and emit it — with `Requested state: {needs_human_state}` — wrapped in the §7 final-message delimiters as your final output.

### Handshake (emit last, in autonomous mode)

`/ccmagic:work-ticket` emits `done` (PR created and ticket moved to In Review) or `needs-human`. A fix pass has its own handshake, under *Fix pass (orchestrated)* above. A `follow_ups:` item that needs an owner's choice, on any pass, is written in contract §11's *Decision follow-ups* form without the severity: `needs a decision: {file}:{line} {the problem, in one sentence}. A: {option} (cost: {cost}). B: {option} (cost: {cost}). Recommended: {letter}. {why, in one sentence}`, not as a sentence ending in "needs a human decision". When orchestrated (contract §8) or under prompt-relay (contract §7), "moved to In Review" means `requested_state: In Review` was reported in the handshake; the orchestrator or the harness owns the actual move:

```
status: done | needs-human
reason: <one line — the PR URL on done; the blocking decision on needs-human>
follow_ups: [<any tickets or deferrals noted>]
requested_state: <In Review when orchestrated or under prompt-relay; omit otherwise>
```

<!-- ccmagic:spec-only -->
**Only when the grounding block has a `spec:` section.** Every handshake this step emits, on `done`, on `needs-human`, and on a fix pass, carries one more line right after `follow_ups:`:

```
tasks_done: [<task ids whose boxes this step changed from unchecked to checked>]
```

On `done` for a section it is the `tasks_done` list from the Step 6 scope check. On a stop, it lists the ids of the boxes you ticked before stopping. It is `[]` for the archive, for a stop before any box, and on every fix pass.
<!-- /ccmagic:spec-only -->

<!-- ccmagic:plain-delta -->
**Only when the base has `openspec/specs/` and the grounding block has no `spec:` section.** Once Step 5's spec delta block has decided, every handshake of the first pass, on `done` and on `needs-human`, and the handshake of a fix pass that changed the delta, carries one more line right after `follow_ups:`:

```
spec_delta: none | openspec/changes/archive/<folder>
```

It is the `spec_delta` from the scope check, or `none` when no specified behavior changed. On a branch that already carried the archive when this run started, it is that folder, whichever run archived it; never `none` and never left out because this run archived nothing. A stop before the decision, a stop after deciding that behavior changed but before the scope check passed, and a fix pass that left `openspec/` alone, emit no such line: never write `none` for a delta that was needed and not archived. On a requirements approval's archive ticket it is the `folder` from the *Approval archive procedure*'s scope check, on `done` only, since Reeve's gate requires the run record's `spec_delta` to name that folder; a stop in that procedure emits no such line.
<!-- /ccmagic:plain-delta -->

---

## Error handling

| Situation | Action |
|-----------|--------|
| No tracker available (no MCP, no `gh`) — unless the prompt-relay detection rule matched (contract §7) | Stop. Tell user to install one or set `tracker:` in `.claude/ccmagic.local.md`. |
| Ticket not found | Stop. Tell user clearly. Do not proceed. |
| MCP server not connected for the chosen tracker | Stop. Tell user which integration is needed. |
| Ticket assign/status update fails | Warn user, continue with work |
| Already on correct branch | Skip branch creation, continue |
| Branch already exists locally | Ask user: switch to it, or create a new one? (Autonomous: reuse it if it contains the ticket ID, else `needs-human`.) |
| Sub-skill fails (`/ccmagic:debug`, `/ccmagic:review`, etc.) | Surface the error clearly. Do not silently skip or retry blindly. |
| Scope validation finds gaps | Present gaps. Ask: continue working, or commit with gaps noted? (Autonomous: close the gap or `needs-human` — never commit with gaps.) |
| User cancels at triage | Stop cleanly. No branch was created yet, so no cleanup needed. |
| In Review state not found | Warn user, list available states, leave status unchanged. |
| PR comment fails | Warn user, provide PR URL for manual addition. |
| Autonomous: material implementation decision or unclosable AC gap | `needs-human` — route-and-stop (park to `needs_human_state`, comment) if top-level; else emit handshake for the parent. |
