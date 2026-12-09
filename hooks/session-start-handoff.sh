#!/usr/bin/env bash
# SessionStart hook (matcher startup|clear): when the worktree has an
# untracked HANDOFF.md written by /ccmagic:handoff, tell the new session it is
# there. The notice is short (the 10,000-character cap on injected context
# would spill a whole handoff to a file Claude is not told to read), and it
# points Claude at the skill (`ccmagic:handoff` with `resume`), whose
# allowed-tools cover the pickup, never at the bare script.
#
# Automatic pickup: source is clear, the handoff's branch is the current
# branch, and it is under 7 days old. Anything else (a new terminal, a branch
# switch, an old file, a detached HEAD) only mentions it, so a session started
# for other work does not consume it. A HEAD that moved on the same branch is
# expected and only adds a line. The notice leads with the path and the
# instruction, then the purpose, next step, and mismatch lines quoted from the
# file. Design: docs/handoff-design.md.
#
# Never blocks and never fails a session start: any problem prints nothing.

set -o pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
MAX_AUTO_AGE=604800 # 7 days
MAX_CHARS=1400

INPUT=$(cat)
command -v jq >/dev/null 2>&1 || exit 0

source=$(jq -r '.source // empty' <<<"$INPUT" 2>/dev/null) || exit 0
case $source in
  startup|clear) ;;
  *) exit 0 ;;
esac
cwd=$(jq -r '.cwd // empty' <<<"$INPUT" 2>/dev/null) || exit 0
[ -z "$cwd" ] || cd "$cwd" 2>/dev/null || exit 0

status=$("$here/../bin/ccm-handoff" status 2>/dev/null) || exit 0
jq -e '.exists == true and .tracked == false' >/dev/null 2>&1 <<<"$status" || exit 0

notice=$(jq -r --arg source "$source" --argjson max_age "$MAX_AUTO_AGE" '
  def age_words:
    if . < 60 then "less than a minute"
    elif . < 3600 then ((. / 60 | floor) as $m | if $m == 1 then "1 minute" else "\($m) minutes" end)
    elif . < 86400 then ((. / 3600 | floor) as $h | if $h == 1 then "1 hour" else "\($h) hours" end)
    else ((. / 86400 | floor) as $d | if $d == 1 then "1 day" else "\($d) days" end)
    end;
  def cap($n): if length > $n then .[:$n] + "..." else . end;
  (.age_seconds // 0) as $age
  | (.branch_matches and $age < $max_age and $source == "clear") as $auto
  | [
      "ccmagic: a session handoff is waiting at \(.path | cap(300)), written \($age | age_words) ago.",
      (if $auto then
         "The user ran /clear to continue this work, so before acting on the user'"'"'s first message, invoke the ccmagic:handoff skill with the argument resume to load the handoff, then continue from its next step unless the user asks for something else."
       else
         "Mention this handoff to the user in one line. Invoke the ccmagic:handoff skill with the argument resume only if the user'"'"'s first message continues that work or asks to resume; otherwise leave the file alone."
       end),
      (if .purpose then "Purpose (from the file): \(.purpose | cap(200))" else empty end),
      (if .next_step then "Next step (from the file): \(.next_step)" else empty end),
      (if .branch_matches then empty
       elif .branch == null then "The handoff records no branch."
       else "It was written on branch \(.branch | cap(120)); the current branch is \(.current_branch // "a detached HEAD" | cap(120))."
       end),
      (if .branch_matches and .head != null and (.head_matches | not) then
         (if .commits_since != null then
            "\(.commits_since) commit\(if .commits_since == 1 then "" else "s" end) were made on this branch since it was written."
          else "HEAD no longer contains the commit it was written at." end)
       else empty end)
    ]
  | join("\n")
  | gsub("[\u0080-\u009f\u2028\u2029]"; "")
' <<<"$status" 2>/dev/null) || exit 0

# The instruction is the second line and every field before it is capped, so
# the cap only ever cuts the details after it. Under LC_ALL=C the cut counts
# bytes and may split a character; jq replaces a broken one.
notice=$(printf '%s' "$notice" | LC_ALL=C tr -d '\000-\011\013-\037\177')
notice=${notice:0:$MAX_CHARS}

jq -n --arg c "$notice" '{hookSpecificOutput: {hookEventName: "SessionStart", additionalContext: $c}}'
exit 0
