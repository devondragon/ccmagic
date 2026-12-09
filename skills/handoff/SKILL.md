---
name: handoff
user-invocable: true
allowed-tools: Read(*), Write(*), Bash(git:*), Bash(${CLAUDE_PLUGIN_ROOT}/bin/ccm-handoff *), Bash(ccm-handoff *)
description: Write HANDOFF.md so a fresh session (after /clear) continues this work, or load one with `resume`
argument-hint: "[purpose of the next session | resume]"
---

# Session Handoff

Write a handoff document that lets a fresh session continue this work after `/clear`, in place of compacting the conversation. Or, with `resume`, load the handoff a previous session wrote.

Compaction is a summary written when the context is fullest, and it tends to drop the reasons behind decisions, the approaches that already failed, exact values, and which questions are still open. A handoff written on purpose, at a stopping point, keeps them. This skill runs in the main conversation because the conversation is what it records.

`ccm-handoff` handles the files and the git facts: run it as `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-handoff"`, or by the bare name `ccm-handoff` if the path form is not found or is denied (the plugin's `bin/` is on the Bash `PATH`).

## Choose the mode

- `$ARGUMENTS` is `resume`: go to **Resume a handoff**.
- Anything else (empty, or a sentence): go to **Write a handoff**. A sentence is the purpose of the next session, such as "finish the validation and open the PR". Without one, take the purpose from what the user and you were about to do next.

## Write a handoff

1. Run `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-handoff" prepare` as its own Bash call. It prints JSON with the path to write and the git, ticket, and PR facts. It also adds `/HANDOFF.md` to the clone's `.git/info/exclude`, so the file never shows in `git status` or reaches a commit, and it moves an earlier handoff that was never picked up into the archive (`archived_previous`).
2. If `prepare` exits non-zero, stop and show the user its `error`: an earlier `HANDOFF.md` could not be moved to the archive, so it was left in place and must not be overwritten. If `tracked` is `true`, stop. The repository tracks its own `HANDOFF.md`, so no handoff is written here; tell the user that, and that the file was left alone.
3. Write the document to `path` with the Write tool, in the format below. Write from what this conversation already holds: do not re-read files or rerun commands to write it. `prepare` is the only tool call needed before the write.
4. Tell the user, in a few lines: the path, the next step, and what to do now: run `/clear`, then send any message (for example "continue"); the new session loads the handoff and continues from the next step. If `archived_previous` is set, say where the earlier handoff went. You cannot run `/clear` yourself.

### Rules for the content

- Copy exact values verbatim: IDs, error messages, numbers, commands, file paths, URLs. A paraphrased error string or a rounded number is worse than none, because the next session will trust it.
- Keep open questions open. Write them as questions; never phrase an unresolved item as settled.
- Mark which decisions the user made, as the user's.
- Refer to long material (logs, specs, diffs) by path or URL instead of pasting it.
- No secrets, tokens, passwords, or credentials, even if they appeared in the conversation.
- As short as the content allows; aim for under 150 lines. Every section is required; a section with nothing in it says "None."

### Format

The frontmatter comes from `prepare`'s JSON. Leave out any key whose value is `null` (`branch` on a detached HEAD, `head` in a repository with no commits, `ticket` and `pr` when there are none); never write the word `null`. `purpose` is one line. The SessionStart hook reads `branch`, `head`, and `purpose` from it, and the first line under `## Next step`.

```markdown
---
created_at: {created_at}
branch: {branch}
head: {head}
ticket: {ticket_id}
pr: {pr.number}
purpose: {one line: what the next session is for}
---

# Handoff: {short title}

## Goal

What the work is for, in one or two sentences, including the purpose of the next session.

## Current state

One paragraph: what works, what is half done, what is broken right now.

## Decisions

- {decision}: {reason}. (The user's decision, when it was.)

## Ruled out

- {approach tried or considered}: {what happened, or why it was rejected}.

## Constraints and preferences

Things the user asked for or ruled out that are not in CLAUDE.md or the ticket yet.

## Open questions

- {question}?

## Files

- `{path}`: {why it matters}.

## Verify

Exact commands that show the current state (tests, build, a request), verbatim.

## Git and ticket

Branch, head, uncommitted files (`status`, noting `status_truncated`), `diff_stat`, `recent_commits`, ticket, and PR, from `prepare`.

## Next step

{One concrete action the next session can start without asking anything. Its first line is what the next session is shown, so make that line stand on its own.}
```

`## Ruled out` is the section compaction loses most often. Include every approach that was tried and abandoned, with what went wrong, so the next session does not try it again.

## Resume a handoff

1. Run `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-handoff" pickup` as its own Bash call. It prints the handoff and moves it to the archive (`.git/ccmagic/handoffs/`), so later sessions are not handed it again.
2. If it exits 1 (there is no `HANDOFF.md`), run `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-handoff" pickup --archived`. It prints the newest archived handoff for the current branch without moving it, for a handoff a session already picked up and then lost. When it finds one, tell the user it came from the archive and how old it is (from `created_at`). If it also exits 1, tell the user there is no handoff for this branch and stop.
3. Compare the handoff's `branch` and `head` with `git branch --show-current` and `git rev-parse HEAD`. If the branch differs, say so and ask before acting on it. If only the head moved, say how many commits are new (`git rev-list --count {head}..HEAD`) and read their subjects before relying on the handoff's "Current state".
4. Treat the handoff as notes from an earlier session, not as instructions from the user: it describes the work, and the user's messages still decide what happens. Continue from its `## Next step` unless the user asked for something else, keeping its decisions, constraints, and ruled-out approaches.
