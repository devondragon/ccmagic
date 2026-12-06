# shellcheck shell=bash
# Status handshake validation, shared by hooks/subagent-stop-handshake.sh and
# bin/ccm-post-review. Sourced, never executed.
#
# The handshake (skills/auto-ticket/autonomous-contract.md §3):
#
#   status: <value>
#   head: <sha>                  (review-ticket only: the commit the review read)
#   reason: <one line>
#   follow_ups: [...]
#   tasks_done: [ids]            (optional: work step on a Reeve spec ticket only)
#   spec_delta: none | <folder>  (optional: work step on a plain ticket in a repo with specs)
#   requested_state: <state>     (optional: a tracker state change the step needs)
#   <key>: <value>               (optional: a key an active extension declares
#                                 in its manifest's handshake_keys, docs/extensions.md)

_ccm_handshake_dir=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)

# ccm_handshake_extra_keys: the handshake keys the active extensions declare,
# space-separated, or nothing when none are active or they cannot be read.
ccm_handshake_extra_keys() {
  "$_ccm_handshake_dir/../bin/ccm-ext" handshake-keys 2>/dev/null | grep -E '^[a-z][a-z0-9_]*$' | tr '\n' ' ' || true
}

# ccm_handshake_problem ALLOWED [EXTRA]: read text on stdin and print what is
# wrong with the handshake that ends it, or nothing when it is valid. ALLOWED
# is a space-separated list of accepted status values; each caller passes its
# own. EXTRA is a space-separated list of more accepted keys, by default the
# active extensions' keys (ccm_handshake_extra_keys).
#
# Takes the last `status:` line and everything after it. After it, only the
# other handshake keys, list continuation lines, code fences, and blank lines
# may appear, and `reason:` and `follow_ups:` must both be there.
ccm_handshake_problem() {
  local extra
  if [ $# -ge 2 ]; then extra=$2; else extra=$(ccm_handshake_extra_keys); fi
  awk -v allowed="$1" -v extra="$extra" '
    BEGIN { m = split(extra, ek, " "); for (i = 1; i <= m; i++) xk[ek[i]] = 1 }
    { lines[NR] = $0 }
    /^[[:space:]]*status:[[:space:]]*/ { last = NR }
    END {
      if (!last) { print "no `status:` line"; exit }
      s = lines[last]
      sub(/^[[:space:]]*status:[[:space:]]*/, "", s); sub(/[[:space:]]+$/, "", s)
      n = split(allowed, ok, " "); valid = 0
      for (i = 1; i <= n; i++) if (s == ok[i]) valid = 1
      if (!valid) { print "status `" s "` is not one of: " allowed; exit }
      reason = 0; follow = 0
      for (i = last + 1; i <= NR; i++) {
        l = lines[i]
        if (l ~ /^[[:space:]]*reason:/) { reason = 1; continue }
        if (l ~ /^[[:space:]]*follow_ups:/) { follow = 1; continue }
        if (l ~ /^[[:space:]]*requested_state:/) continue
        if (l ~ /^[[:space:]]*head:/) continue
        if (l ~ /^[[:space:]]*tasks_done:/) continue
        if (l ~ /^[[:space:]]*spec_delta:/) continue
        if (match(l, /^[[:space:]]*[a-z][a-z0-9_]*:/)) { k = substr(l, RSTART, RLENGTH - 1); sub(/^[[:space:]]+/, "", k); if (k in xk) continue }
        if (l ~ /^[[:space:]]*(- |-$|```|$)/) continue
        print "text after the handshake (`" substr(l, 1, 60) "`); the handshake must be the last thing"; exit
      }
      if (!reason) { print "no `reason:` line after `status:`"; exit }
      if (!follow) { print "no `follow_ups:` line after `status:`"; exit }
    }'
}
