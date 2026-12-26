#!/usr/bin/env bash
# SubagentStop hook: the forked /auto-ticket orchestrator may not end its turn
# after doing the work itself instead of running the step agents, since that
# skips the per-step checks and handshakes.
#
# auto-ticket runs as a forked skill, so it stops as a `ccmagic:orchestrator`
# subagent (`general-purpose` before 4.7.0, and still on a Claude Code that
# cannot load the named agent) whose transcript opens with the skill text. The skill never edits
# code: every change is made by a step agent (SKILL.md, "Step execution
# mode"). In two field runs (RS-94, RS-105) the orchestrator never spawned a
# step agent: it edited the file, committed, pushed, and opened the PR itself,
# then ended its turn with no run summary, so the run left no record and its
# caller parked it.
#
# A legitimate end does not always carry a marker the hook could test for:
# under the mcp transport the orchestrator's final message has neither the
# prompt-relay final-message block nor a run summary heading, and a setup
# error ends with one line. So the rule keys on what the orchestrator did.
# It sends the orchestrator back once when all of these hold:
#   - the transcript's first user message is the auto-ticket skill text;
#   - the orchestrator made no Agent or Task call to a `ccmagic:auto-*` step
#     agent at all;
#   - it made an Edit, Write, MultiEdit, or NotebookEdit call, or ran
#     git commit, git push, gh pr create, or gh pr merge itself (only the
#     command text before the first heredoc is read, line by line and piece
#     by piece, so a comment body that mentions git push does not count);
#   - its last message has neither `=== FINAL MESSAGE TO RELAY` nor
#     `Autonomous run summary`.
# A run that spawned any step agent is never sent back, even if it also
# edited between steps: it got far enough that a restart from Step 0 would
# move a finished ticket back to In Progress and post a second summary.
# When the orchestrator ran gh pr merge, the PR is merged, so the send-back
# asks for a parked note instead of a rerun. Every other subagent is let go at
# once, and any input the hook cannot read is let go too (exit 0, no output).

INPUT=$(cat)
command -v jq >/dev/null 2>&1 || exit 0

agent_type=$(jq -r '.agent_type // empty' <<<"$INPUT" 2>/dev/null) || exit 0
case $agent_type in ccmagic:orchestrator | general-purpose) ;; *) exit 0 ;; esac
[ "$(jq -r '.stop_hook_active // false' <<<"$INPUT" 2>/dev/null)" = false ] || exit 0
transcript=$(jq -r '.agent_transcript_path // empty' <<<"$INPUT" 2>/dev/null) || exit 0

[ -n "$transcript" ] && [ -r "$transcript" ] || exit 0

# One pass over the transcript: is it the orchestrator, did it spawn a step
# agent, and what did it do itself. Lines that are not JSON are skipped.
# Prints "other", "stepped", "clean", or "acted<TAB>merged|open<TAB>acts".
verdict=$(jq -n -R -r '
  def segments: tostring | split("<<")[0] | [splits("[\n;&|]+")];
  def acting: test("^\\s*(\\(\\s*)?(git\\s+(-C\\s+\\S+\\s+)?(commit|push)|gh\\s+pr\\s+(create|merge))(\\s|$)");
  [inputs | fromjson? | objects] as $e
  | ($e | map(select(.type == "user")) | first | .message.content // "") as $c
  | (if ($c | type) == "array" then ($c | map(.text? // "") | join("\n")) else ($c | tostring) end) as $first
  | if ($first | test("^Base directory for this skill: [^\n]*/skills/auto-ticket\n") and test("\n# /auto-ticket [^\n]*Autonomous Ticket Driver"))
    then
      [ $e[] | select(.type == "assistant") | .message.content? | arrays | .[] | select(.type? == "tool_use") ] as $t
      | if any($t[]; (.name | IN("Agent", "Task")) and ((.input.subagent_type? // "") | tostring | startswith("ccmagic:auto-")))
        then "stepped"
        else
          [ $t[]
            | if (.name | IN("Edit", "Write", "MultiEdit", "NotebookEdit")) then .name
              elif .name == "Bash" then ((.input.command? // "") | segments[] | select(acting) | gsub("^\\s+|\\s+$"; "") | "Bash: " + .[0:80])
              else empty end ] | unique
          | if length == 0 then "clean"
            else "acted\t" + (if any(.[]; test("^Bash: \\(?\\s*gh\\s+pr\\s+merge")) then "merged" else "open" end) + "\t" + join("; ")
            end
        end
    else "other" end' <"$transcript" 2>/dev/null) || exit 0

case $verdict in
  acted*) ;;
  *) exit 0 ;;
esac
rest=${verdict#acted$'\t'}
state=${rest%%$'\t'*}
acts=${rest#*$'\t'}

msg=$(jq -r '.last_assistant_message // empty' <<<"$INPUT" 2>/dev/null) || exit 0
case $msg in
  *"=== FINAL MESSAGE TO RELAY"* | *"Autonomous run summary"*) exit 0 ;;
esac

lead="You are the /auto-ticket orchestrator, and you did the work yourself ($acts) without running any step agent. This skill never edits code, commits, pushes, opens a PR, or merges; the step agents do. Do not redo, revert, or repeat any change already made."
end_rule="End the run the way Step 6 says: the run summary, and under the prompt-relay transport the === FINAL MESSAGE TO RELAY (reproduce verbatim) === block (contract §7)."
if [ "$state" = merged ]; then
  r="$lead The PR is already merged, so do not rerun any step. Route-and-stop now (contract §4) with stage finish-ticket, skipping its step 1 since the PR is already merged, and reason: the orchestrator merged the PR itself without the work, review, validate, or finish steps, so the merged change was not reviewed. Post the parked note with its run record (outcome parked). $end_rule"
else
  r="$lead Continue from Step 0: read autonomous-contract.md, run ccm-base-sync sync --push (Step 0 item 0), then ccm-context, then Step 0b when the sync returned conflicting, then Steps 1 to 6 through run_step. If the work step finds the change already made and the PR open, that is its done. $end_rule"
fi
jq -n --arg r "$r" '{decision: "block", reason: $r}' 2>/dev/null
exit 0
