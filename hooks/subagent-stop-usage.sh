#!/usr/bin/env bash
# SubagentStop hook: when a step agent of an /auto-ticket run stops, total the
# run's token use so far, per step and model, into the checkout's ccmagic state
# directory, where bin/ccm-run-usage prints it for the run record.
#
# A hook does this because a session cannot: its sandbox may not let Bash read
# the transcripts, and a model asked for its own token use would guess.
#
# The totals are computed again from the transcripts at every step, so nothing
# adds up twice. They cover the orchestrator and every agent under it. Left out:
# the session that started the skill, and what the orchestrator does after its
# last step (the summary). They count tokens only; ccmagic prices nothing.
#
# It never blocks a stop: on anything it cannot read it writes nothing.

set -o pipefail

INPUT=$(cat)
command -v jq >/dev/null 2>&1 || exit 0

agent_type=$(jq -r '.agent_type // empty' <<<"$INPUT" 2>/dev/null) || exit 0
case $agent_type in ccmagic:auto-*) ;; *) exit 0 ;; esac
transcript=$(jq -r '.agent_transcript_path // empty' <<<"$INPUT" 2>/dev/null) || exit 0
session=$(jq -r '.session_id // empty' <<<"$INPUT" 2>/dev/null) || exit 0
cwd=$(jq -r '.cwd // empty' <<<"$INPUT" 2>/dev/null) || exit 0
[ -n "$session" ] && [ -r "$transcript" ] && [ -r "${transcript%.jsonl}.meta.json" ] || exit 0
cd "$cwd" 2>/dev/null || exit 0

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=bin/ccm-lib.sh
. "$here/../bin/ccm-lib.sh"
state=$(ccm_state_dir 2>/dev/null) || exit 0

dir=$(dirname "$transcript")
tmp=$(mktemp "$state/run-usage.XXXXXX" 2>/dev/null) || exit 0
trap 'rm -f "$tmp"' EXIT

# Every agent of the session: {id, type, parent}.
agents=$(for m in "$dir"/agent-*.meta.json; do
  id=${m##*/agent-}
  jq -c --arg id "${id%.meta.json}" '{id: $id, type: (.agentType // "unknown"), parent: (.parentAgentId // null)}' "$m" 2>/dev/null
done | jq -sc .) || exit 0
self=${transcript##*/agent-}
self=${self%.jsonl}

# The run is the stopping step's parent (the orchestrator) and all below it.
# Each gets a label: the step's name, `-fix` for a fix pass (its grounding block
# has a fix_pass: line), and `<step>/<agent type>` for an agent a step started.
tree=$(jq -c --arg self "$self" '
  (map({(.id): .}) | add // {}) as $by
  | ($by[$self].parent) as $root
  | def path($id): [$id | recurse($by[.].parent // empty)];
    if $root == null then empty else
      map(path(.id) as $p | select($p | index($root)) | . + {depth: ($p | index($root)), step: (if ($p | index($root)) > 0 then $p[($p | index($root)) - 1] else null end)})
      | .[] | [.id, (.depth | tostring), .type, (.step // "-"), (if .step then $by[.step].type else "-" end)]
    end' <<<"$agents" 2>/dev/null | jq -r '@tsv') || exit 0
[ -n "$tree" ] || exit 0

is_fix() { # AGENT_ID
  head -n 1 "$dir/agent-$1.jsonl" 2>/dev/null | jq -e '
    .message.content | (if type == "array" then map(.text? // "") | join("\n") else tostring end)
    | test("(^|\n)fix_pass: *[0-9]")' >/dev/null 2>&1
}

step_name() { # AGENT_TYPE
  case $1 in
    ccmagic:auto-work) echo work-ticket ;;
    ccmagic:auto-review) echo review-ticket ;;
    ccmagic:auto-feedback) echo pr-feedback ;;
    ccmagic:auto-finish) echo finish-ticket ;;
    ccmagic:auto-*) echo "${1#ccmagic:auto-}" ;;
    *) echo "$1" ;;
  esac
}

while IFS=$'\t' read -r id depth type step step_type; do
  if [ "$depth" = 0 ]; then
    label=orchestrator
  else
    label=$(step_name "$step_type")
    if is_fix "$step"; then label=$label-fix; fi
    [ "$depth" = 1 ] || label=$label/$type
  fi
  # A message is written once per content block, each time with the usage so
  # far, so the last entry of an id is the one to count.
  grep -F '"type":"assistant"' "$dir/agent-$id.jsonl" 2>/dev/null | jq -n -R -c --arg label "$label" --arg id "$id" '
    reduce (inputs | fromjson? | select(.type == "assistant" and (.message.usage | type) == "object" and .message.model != "<synthetic>")) as $e
      ({}; .[$e.message.id // $e.uuid] = $e.message)
    | [.[]] | group_by(.model)[]
    | (map(.usage)) as $u
    | def total(f): $u | map(f // 0) | add;
      total(.cache_creation.ephemeral_1h_input_tokens) as $cw1h
    | {step: $label, agent: $id, model: .[0].model, calls: length, in: total(.input_tokens), out: total(.output_tokens),
       cw5m: (total(.cache_creation_input_tokens) - $cw1h), cw1h: $cw1h, cr: total(.cache_read_input_tokens)}' 2>/dev/null
done <<<"$tree" | jq -sc --arg session "$session" '
  {session: $session, usage: (group_by([.step, .model]) | map({
     step: .[0].step, model: .[0].model, runs: (map(.agent) | unique | length), calls: (map(.calls) | add),
     in: (map(.in) | add), out: (map(.out) | add), cw5m: (map(.cw5m) | add), cw1h: (map(.cw1h) | add), cr: (map(.cr) | add)}))}' >"$tmp" 2>/dev/null || exit 0
[ -s "$tmp" ] && mv -f "$tmp" "$state/run-usage.json"
exit 0
