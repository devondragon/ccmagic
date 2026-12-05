#!/usr/bin/env bash
# Tests for bin/ccm-* and the hook scripts. Plain bash, no framework.
#
#   tests/run.sh            run everything
#   tests/run.sh merge      run tests whose name contains "merge"
#
# Each test gets a fresh git repo and a fixture directory for the gh stub
# (tests/stubs/gh). Fixtures are recorded shapes of real gh output.

set -uo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
BIN=$ROOT/bin
HOOKS=$ROOT/hooks
FILTER=${1:-}
# The commit a ticket without a Reeve spec block must behave exactly like
# (RV-75): the spec-only regression tests compare the skill and agent files
# against it, both sides with their spec-only blocks removed. One ref, set
# here: the last commit before RV-75. A later change that is meant to alter
# every ticket's behavior records its edits in $EVERY_TICKET_DIFF, which the
# comparison must then equal (a squash merge leaves no commit on main to move
# the baseline to). Regenerate it with
#   CCM_WRITE_EVERY_TICKET_DIFF=1 bash tests/run.sh skills_non_spec
# and review the diff of that file like any other change.
SPEC_BASELINE=491a05cad5e520a648ce9eda411ccc75c560c5af
EVERY_TICKET_DIFF=$ROOT/tests/every-ticket-since-baseline.diff
PASS=0 FAIL=0 FAILED=()

# ---- helpers ---------------------------------------------------------------

setup() {
  T=$(mktemp -d)
  export GH_FIXTURES=$T/fx
  mkdir -p "$GH_FIXTURES" "$T/repo"
  export PATH="$ROOT/tests/stubs:$PATH"
  export CCM_USER_CONFIG=$T/no-user-config.md
  export CCM_PROJECT_CONFIG=$T/repo/.claude/ccmagic.local.md
  export CCM_MERGEABLE_RETRY_SECONDS=0
  cd "$T/repo" || exit 1
  git init -q -b main
  git -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
  fx repo-view '{"nameWithOwner":"acme/app","defaultBranchRef":{"name":"main"}}'
}

teardown() {
  cd "$ROOT" || exit 1
  rm -rf "$T"
}

# qgrep ARGS...: grep that prints nothing and reads all of its input. Use it
# in place of grep -q at the end of a pipe: grep -q exits at its first match,
# and under pipefail the writer before it (GNU sed or grep on CI) then fails
# with EPIPE ("couldn't flush stdout: Broken pipe"), which fails the check.
# BSD tools on macOS hide this, so a check can pass locally and fail on CI.
qgrep() { grep "$@" >/dev/null; }

# fx NAME JSON [RC] [STDERR]: write a gh stub fixture.
fx() {
  printf '%s' "$2" >"$GH_FIXTURES/$1.json"
  if [ -n "${3:-}" ]; then echo "$3" >"$GH_FIXTURES/$1.rc"; fi
  if [ -n "${4:-}" ]; then echo "$4" >"$GH_FIXTURES/$1.err"; fi
}

# fx_err NAME STDERR RC: a gh call that fails with no stdout.
fx_err() {
  rm -f "$GH_FIXTURES/$1.json"
  echo "$2" >"$GH_FIXTURES/$1.err"
  echo "$3" >"$GH_FIXTURES/$1.rc"
}

config() {
  mkdir -p .claude
  printf -- '---\n%s\n---\n' "$1" >.claude/ccmagic.local.md
}

workflows() {
  mkdir -p .github/workflows
  echo 'on: pull_request' >.github/workflows/ci.yml
}

pr_open() {
  local mergeable=${1:-MERGEABLE} reviews=${2:-[]}
  fx pr-view "{\"number\":7,\"url\":\"https://github.com/acme/app/pull/7\",\"state\":\"OPEN\",\"mergeable\":\"$mergeable\",\"baseRefName\":\"main\",\"headRefName\":\"feature/ENG-1-x\",\"headRefOid\":\"abc123\",\"reviews\":$reviews}"
}

# run CMD...: capture stdout in OUT and exit code in RC.
run() {
  OUT=$("$@" 2>"$T/stderr") && RC=0 || RC=$?
}

# The command reaches jq through a file: Linux caps one exec argument at 128 KB
# (MAX_ARG_STRLEN), and a long run summary can pass that.
hook() {
  local input
  printf '%s' "$1" >|"$T/hook-command"
  input=$(jq -n --rawfile c "$T/hook-command" --arg a "${2:-}" --arg cwd "$PWD" \
    '{tool_name: "Bash", tool_input: {command: $c}, cwd: $cwd} + (if $a == "" then {} else {agent_type: $a} end)')
  OUT=$(printf '%s' "$input" | "${HOOK_BASH:-bash}" "$HOOKS/pre-tool-use-guard.sh" 2>"$T/stderr") && RC=0 || RC=$?
}

need_compose() { docker compose version >/dev/null 2>&1 || { echo "    skipped: no docker compose"; return 1; }; }
# shellcheck disable=SC2015  # the || arm must run when either check fails
need_docker() { need_compose && docker info >/dev/null 2>&1 || { echo "    skipped: no Docker daemon"; return 1; }; }

# harness_file [EXTRA_SERVICE_YAML] [DECL_EXTRA_YAML]: a minimal harness. The
# app is nginx serving index.html; the runner is node:22-alpine with workdir w/.
harness_file() {
  mkdir -p .ccmagic/app w
  printf 'FROM nginx:1.27-alpine\nCOPY index.html /usr/share/nginx/html/index.html\n' >.ccmagic/app/Dockerfile
  echo '<h1>harness ok</h1>' >.ccmagic/app/index.html
  cat >.ccmagic/harness.compose.yml <<EOF
services:
  web:
    build: { context: app }
${1:-}
x-ccm-harness:
  version: 1
  app: { service: web, port: 80, health: /, health_timeout_seconds: 120 }
  runner: { image: "node:22-alpine", workdir: w }
${2:-}
EOF
  echo '{"name":"w","private":true}' >w/package.json
  git add -A && git -c user.email=t@t -c user.name=t commit -qm harness
}

check() {
  if [ "$1" != "$2" ]; then
    echo "    expected: $2"
    echo "    actual:   $1"
    [ -s "$T/stderr" ] && sed 's/^/    stderr: /' "$T/stderr"
    return 1
  fi
}

jqval() { jq -r "$1" <<<"$OUT"; }
jqc() { jq -c "$1" <<<"$OUT"; }
# outjson: OUT, or {} when the hook printed nothing (it allowed the call).
outjson() { if [ -n "${OUT:-}" ]; then printf '%s' "$OUT"; else printf '{}'; fi; }
denied() { [ "$(outjson | jq -r '.hookSpecificOutput.permissionDecision // "allow"')" = deny ] && echo deny || echo allow; }

t() {
  local name=$1
  shift
  if [ -n "$FILTER" ] && [[ $name != *"$FILTER"* ]]; then return; fi
  setup
  # Not `if ( ... )`: bash ignores set -e inside a condition, which would let
  # a failed check pass unless it was the test's last command.
  local rc
  ( set -e; "$@" )
  rc=$?
  if [ "$rc" -eq 0 ]; then
    PASS=$((PASS + 1))
    echo "ok   $name"
  else
    FAIL=$((FAIL + 1))
    FAILED+=("$name")
    echo "FAIL $name"
  fi
  teardown
}

# ---- ccm-context -----------------------------------------------------------

context_ticket_from_feature_branch() {
  git checkout -q -b feature/ENG-123-add-search
  fx_err pr-view 'no pull requests found' 1
  run "$BIN/ccm-context"
  check "$(jqval .ticket_id),$(jqval .ticket_kind),$(jqval .ticket_source)" "ENG-123,key,branch"
  check "$(jqval .tracker_hint),$(jqval .base_branch),$(jqval .checkout)" "linear-or-jira,main,primary"
}

context_ticket_from_github_branch() {
  git checkout -q -b bugfix/42-fix-cart
  run "$BIN/ccm-context" --offline
  check "$(jqval .ticket_id),$(jqval .ticket_kind),$(jqval .tracker_hint)" "42,integer,github"
}

context_argument_wins_and_url_base_picks_tracker() {
  git checkout -q -b feature/ENG-1-x
  config 'ticket_url_base: https://acme.atlassian.net/browse'
  run "$BIN/ccm-context" --offline PROJ-9
  check "$(jqval .ticket_id),$(jqval .ticket_source),$(jqval .tracker_hint)" "PROJ-9,arg,jira"
}

context_github_integer_argument() {
  git checkout -q -b feature/ENG-9-x
  run "$BIN/ccm-context" --offline '#42'
  check "$(jqval .ticket_id),$(jqval .ticket_source),$(jqval .ticket_kind),$(jqval .tracker_hint)" \
    "42,arg,integer,github"
}

context_config_precedence() {
  printf -- '---\nmerge_owner: reeve\nneeds_human_label: user-label\n---\n' >"$CCM_USER_CONFIG"
  config $'needs_human_label: "project-label"   # comment\nci_timeout_minutes: 12'
  run "$BIN/ccm-context" --offline
  check "$(jqval .config.merge_owner),$(jqval .config.needs_human_label),$(jqval .config.ci_timeout_minutes),$(jqval .config.max_feedback_passes)" \
    "reeve,project-label,12,3"
}

context_draft_until_finish_default_off() {
  run "$BIN/ccm-context" --offline
  check "$(jqval .config.draft_until_finish)" "false"
  config 'draft_until_finish: true'
  run "$BIN/ccm-context" --offline
  check "$(jqval .config.draft_until_finish)" "true"
}

# Base sync (cclens CCL-20, CCL-39): auto-ticket syncs before config, resolves a
# conflict at the CI wait, and every park it decides is a step in the record.
# shellcheck disable=SC2016 # literal backticks in the markdown being matched
skills_auto_ticket_base_sync_wired() {
  local s=$ROOT/skills/auto-ticket/SKILL.md c=$ROOT/skills/auto-ticket/autonomous-contract.md
  local b=$ROOT/skills/auto-ticket/base-sync.md missing=
  # Step 0 runs the sync before the ccm-context call.
  [ "$(grep -n 'bin/ccm-base-sync" sync --push`' "$s" | head -1 | cut -d: -f1)" -lt "$(grep -n 'bin/ccm-context" {TICKET-ID}' "$s" | head -1 | cut -d: -f1)" ] || missing+=" step0-order"
  grep -qF -- '--config-ref {base_ref}' "$s" || missing+=" config-ref"
  grep -qF '## Step 0b: Merge conflict with the base' "$s" || missing+=" step0b"
  grep -qF 'follow *Conflict at the CI wait*' "$s" || missing+=" ci-wait"
  grep -qF 'A park this skill decides is a step in the record.' "$s" || missing+=" park-entry"
  grep -qF '### The step that parked the run' "$c" || missing+=" contract-table"
  grep -qF '| `ci-wait` |' "$c" || missing+=" contract-ci-wait"
  grep -qF 'fix_source: {review | validate | visual | conflict' "$c" || missing+=" contract-fix-source"
  for m in 'base-sync" begin' 'base-sync" conclude' 'base-sync" abort' 'base-sync" sync --base {BASE_BRANCH}`' 'base-sync" push'; do
    grep -qF "$m" "$b" || missing+=" [$m]"
  done
  grep -qF 'base-conflict.md' "$ROOT/skills/work-ticket/SKILL.md" || missing+=" work-ticket"
  grep -qF 'fix_source: conflict' "$ROOT/agents/auto-work.md" || missing+=" auto-work"
  grep -qF '"Bash(ccm-base-sync *)"' "$ROOT/docs/cyrus-deployment.md" || missing+=" cyrus-deployment"
  # The CI wait's entry is shown in the contract, the skill, and base-sync.md.
  for f in "$c" "$s" "$b"; do grep -qF '{"step": "ci-wait", "status": "needs-human"' "$f" || missing+=" ci-wait-entry:${f##*/}"; done
  check "${missing# }" ""
}

# draft_until_finish (RV-106): the PR opens as a draft and only finish marks it ready.
# shellcheck disable=SC2016 # literal backticks in the markdown being matched
skills_draft_until_finish_wired() {
  local missing=
  grep -qF 'pass `--draft` to `gh pr create`' "$ROOT/skills/work-ticket/SKILL.md" || missing+=" work-ticket"
  grep -qF '## Step 5b: Mark the PR ready for review' "$ROOT/skills/finish-ticket/SKILL.md" || missing+=" finish-step"
  grep -qF 'gh pr ready {pr_number}' "$ROOT/skills/finish-ticket/SKILL.md" || missing+=" finish-command"
  grep -qF 'never a hand-off of a draft' "$ROOT/skills/finish-ticket/SKILL.md" || missing+=" handoff"
  grep -qF 'draft_until_finish: {true' "$ROOT/skills/auto-ticket/autonomous-contract.md" || missing+=" grounding"
  grep -qF 'draft_until_finish: true' "$ROOT/agents/auto-finish.md" || missing+=" agent"
  check "${missing# }" ""
}

context_no_ticket_on_main() {
  run "$BIN/ccm-context" --offline
  check "$(jqval .ticket_id),$(jqval .branch)" "null,main"
}

# Project config from the base when the checkout has none (cclens CCL-20).
context_config_from_base_when_checkout_has_none() {
  bs_origin
  upstream_commit .claude/ccmagic.local.md $'---\nmerge_owner: reeve\nmax_feedback_passes: 7\n---\n' "chore: ccmagic config"
  git fetch -q origin
  run "$BIN/ccm-context" --offline
  check "$(jqval .config.merge_owner),$(jqval .config.max_feedback_passes),$(jqval .project_config)" "reeve,7,origin/main"
  # A checkout with its own copy reads that copy, except for who merges.
  config $'merge_owner: self\nmax_feedback_passes: 4'
  run "$BIN/ccm-context" --offline
  check "$(jqval .config.merge_owner),$(jqval .config.max_feedback_passes),$(jqval .project_config)" "reeve,4,working-tree"
  # --config-ref reads the ref ahead of the checkout's copy.
  run "$BIN/ccm-context" --offline --config-ref origin/main
  check "$(jqval .config.max_feedback_passes),$(jqval .project_config)" "7,origin/main"
  # A --config-ref without the file falls through to the checkout, then the base.
  rm -f .claude/ccmagic.local.md
  run "$BIN/ccm-context" --offline --config-ref origin/nope
  check "$(jqval .config.merge_owner),$(jqval .project_config)" "reeve,origin/main"
}

context_no_project_config_anywhere() {
  run "$BIN/ccm-context" --offline
  check "$(jqval .config.merge_owner),$(jqval .project_config)" "self,null"
}

# The PreToolUse guard reads the same config, so a merge under the base's
# merge_owner: reeve is refused even from an old checkout.
guard_reads_merge_owner_from_base() {
  bs_origin
  upstream_commit .claude/ccmagic.local.md $'---\nmerge_owner: reeve\nautonomous: true\n---\n' "chore: ccmagic config"
  git fetch -q origin
  hook 'gh pr merge 7 --squash'
  check "$(denied)" "deny"
  [[ $(jq -r .hookSpecificOutput.permissionDecisionReason <<<"$OUT") == *"merge_owner is reeve"* ]]
}

# ---- ccm-base-sync -----------------------------------------------------------

# bs_origin: a bare origin holding main, and committer identity for the merges.
bs_origin() {
  export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@t GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@t
  git init -q --bare "$T/origin.git"
  git remote add origin "$T/origin.git"
  git push -q origin main
  git fetch -q origin
}

# upstream_commit PATH CONTENT MSG: commit PATH on origin's main from another clone.
upstream_commit() {
  [ -d "$T/up" ] || git clone -q "$T/origin.git" "$T/up"
  (cd "$T/up" && git pull -q origin main && mkdir -p "$(dirname "$1")" && printf '%s' "$2" >"$1" &&
    git add -A && git commit -qm "$3" && git push -q origin HEAD:main)
}

# local_commit PATH CONTENT MSG: commit on the current branch.
local_commit() {
  mkdir -p "$(dirname "$1")"
  printf '%s' "$2" >"$1"
  git add -A && git commit -qm "$3"
}

bs() { run "$BIN/ccm-base-sync" "$@"; }

basesync_not_applicable_without_origin() {
  bs sync --base main
  check "$(jqval .status),$RC,$(jqval .reason)" "not-applicable,0,no origin remote"
  bs_origin
  git checkout -q --detach
  bs sync --base main
  check "$(jqval .status),$RC" "not-applicable,0"
}

basesync_up_to_date() {
  bs_origin
  git checkout -q -b feature/ENG-1-x
  local_commit a.txt a "feat: a"
  bs sync --base main
  check "$(jqval .status),$RC,$(jqval .behind),$(jqval .head)" "up-to-date,0,0,$(git rev-parse HEAD)"
}

# CCL-20: a reused checkout from before the config commit fast-forwards to it.
basesync_fast_forwards_a_stale_checkout() {
  bs_origin
  git checkout -q -b feature/CCL-20-x
  upstream_commit .claude/ccmagic.local.md $'---\nmerge_owner: reeve\n---\n' "chore: ccmagic config"
  bs sync --base main
  check "$(jqval .status),$RC,$(jqval .fast_forward),$(jqval .behind),$(jqval .pushed)" "merged,0,true,1,false"
  check "$(git rev-parse HEAD)" "$(git rev-parse origin/main)"
  run "$BIN/ccm-context" --offline
  check "$(jqval .config.merge_owner),$(jqval .project_config)" "reeve,working-tree"
}

# CCL-39: a branch with its own commits, two behind main, gets a merge commit.
basesync_merges_a_branch_behind_its_base() {
  bs_origin
  git checkout -q -b feature/CCL-39-x
  local_commit a.txt a "feat: a"
  local mine
  mine=$(git rev-parse HEAD)
  upstream_commit b.txt b "feat: b"
  upstream_commit c.txt c "feat: c"
  bs sync --base main
  check "$(jqval .status),$RC,$(jqval .fast_forward),$(jqval .behind),$(jqval .head_before)" "merged,0,false,2,$mine"
  check "$(git rev-parse HEAD^1),$(git rev-parse HEAD^2)" "$mine,$(git rev-parse origin/main)"
  check "$(git log -1 --format=%s)" "Merge origin/main into feature/CCL-39-x"
  # Not pushed without --push.
  check "$(git ls-remote origin refs/heads/feature/CCL-39-x | wc -l | tr -d ' ')" "0"
}

basesync_push_pushes_the_merge() {
  bs_origin
  git checkout -q -b feature/ENG-2-x
  local_commit a.txt a "feat: a"
  git push -q origin HEAD:refs/heads/feature/ENG-2-x
  upstream_commit b.txt b "feat: b"
  bs sync --base main --push
  check "$(jqval .status),$RC,$(jqval .pushed)" "merged,0,true"
  check "$(git ls-remote origin refs/heads/feature/ENG-2-x | cut -f1)" "$(git rev-parse HEAD)"
  bs push
  check "$(jqval .status),$RC,$(jqval .pushed)" "up-to-date,0,false"
}

basesync_push_never_forces() {
  bs_origin
  git checkout -q -b feature/ENG-3-x
  local_commit a.txt a "feat: a"
  git push -q origin HEAD:refs/heads/feature/ENG-3-x
  git reset -q --hard HEAD~1
  local_commit z.txt z "feat: z"
  bs push
  check "$(jqval .status),$RC,$(jqval .pushed)" "push-failed,2,false"
}

# conflict_setup: feature/ENG-4-x and origin/main both change a.txt.
conflict_setup() {
  bs_origin
  upstream_commit a.txt base0 "feat: a"
  git pull -q origin main
  git checkout -q -b feature/ENG-4-x
  local_commit a.txt mine "feat: mine"
  upstream_commit a.txt theirs "feat: theirs"
}

basesync_sync_aborts_a_conflicting_merge() {
  conflict_setup
  local before
  before=$(git rev-parse HEAD)
  bs sync --base main
  check "$(jqval .status),$RC,$(jq -c .conflicts <<<"$OUT")" 'conflicting,1,["a.txt"]'
  check "$(git rev-parse HEAD),$(git status --porcelain),$(cat a.txt)" "$before,,mine"
  [ ! -e .git/MERGE_HEAD ]
  [[ $(jqval .reason) == *"conflicts in a.txt"* ]]
}

basesync_begin_resolve_conclude() {
  conflict_setup
  local before
  before=$(git rev-parse HEAD)
  bs begin --base main
  check "$(jqval .status),$RC,$(jq -c .conflicts <<<"$OUT")" 'conflicting,0,["a.txt"]'
  [ -e .git/MERGE_HEAD ]
  grep -q '^<<<<<<< ' a.txt
  # Markers left: unresolved, nothing committed.
  bs conclude
  check "$(jqval .status),$RC,$(git rev-parse HEAD)" "unresolved,1,$before"
  # A new file is refused.
  printf 'resolved' >a.txt
  printf 'new' >extra.txt
  bs conclude
  check "$(jqval .status),$RC" "error,2"
  [[ $(jqval .reason) == *"extra.txt"* ]]
  rm -f extra.txt
  bs conclude
  check "$(jqval .status),$RC,$(cat a.txt)" "merged,0,resolved"
  check "$(git rev-parse HEAD^1),$(git rev-parse HEAD^2)" "$before,$(git rev-parse origin/main)"
  [ ! -e .git/MERGE_HEAD ]
  [ -z "$(git status --porcelain)" ]
}

basesync_conclude_refuses_a_merge_it_did_not_begin() {
  conflict_setup
  bs conclude
  check "$(jqval .status),$RC" "error,2"
  git fetch -q origin && { git merge -q origin/main >/dev/null 2>&1 || true; }
  [ -e .git/MERGE_HEAD ]
  bs conclude
  check "$(jqval .status),$RC" "error,2"
  [[ $(jqval .reason) == *"no record"* ]]
}

basesync_abort_restores_the_tree() {
  conflict_setup
  local before
  before=$(git rev-parse HEAD)
  bs begin --base main
  bs abort
  check "$(jqval .status),$RC,$(git rev-parse HEAD),$(cat a.txt)" "aborted,0,$before,mine"
  [ ! -e .git/MERGE_HEAD ]
  bs abort
  check "$(jqval .status),$RC" "not-applicable,0"
}

basesync_leaves_a_dirty_tree_alone() {
  conflict_setup
  printf 'wip' >a.txt
  bs sync --base main
  check "$(jqval .status),$RC,$(cat a.txt)" "dirty,2,wip"
}

# Review finding 1, the reviewer's repro: the fix pass edited the conflicted
# file, a file the merge changed cleanly, a file the merge did not touch, and
# added one. abort puts all of it back to the HEAD begin recorded.
abort_setup() {
  bs_origin
  printf 'a\n' >conf.txt; printf '1\n2\n3\n' >clean.txt; printf 'x\n' >other.txt
  git add -A && git commit -qm "chore: files" && git push -q origin main
  git checkout -q -b feat
  printf 'feat\n' >conf.txt && git commit -qam "feat: feat"
  git checkout -q main
  printf 'main\n' >conf.txt; printf '1\n2\n3\n4\n' >clean.txt
  git commit -qam "feat: m2" && git push -q origin main
  git checkout -q feat
}

basesync_abort_undoes_any_fix_pass_edit() {
  abort_setup
  printf 'old untracked' >keep.txt
  local before
  before=$(git rev-parse HEAD)
  bs begin --base main
  check "$(jqval .status),$(jq -c .conflicts <<<"$OUT")" 'conflicting,["conf.txt"]'
  printf 'resolved\n' >conf.txt; printf 'z\n' >>clean.txt; printf 'y\n' >other.txt; printf 'new' >added.txt
  bs abort
  check "$(jqval .status),$RC,$(git rev-parse HEAD)" "aborted,0,$before"
  [ ! -e .git/MERGE_HEAD ]
  check "$(git status --porcelain --untracked-files=no)" ""
  check "$(cat conf.txt),$(cat other.txt),$(cat keep.txt)" "feat,x,old untracked"
  [ ! -e added.txt ]
}

basesync_abort_leaves_a_foreign_merge_alone() {
  abort_setup
  git merge -q origin/main >/dev/null 2>&1 || true
  [ -e .git/MERGE_HEAD ]
  bs abort
  check "$(jqval .status),$RC" "error,2"
  [ -e .git/MERGE_HEAD ]
}

# Review finding 2: a later sync never goes on over a merge in progress. One
# an earlier begin left is undone first; any other is in-progress.
basesync_sync_recovers_a_merge_begin_left() {
  abort_setup
  bs begin --base main
  printf 'half\n' >other.txt
  bs sync --base main
  check "$(jqval .status),$RC,$(jqval .recovered)" "conflicting,1,true"
  [ ! -e .git/MERGE_HEAD ]
  check "$(git status --porcelain --untracked-files=no),$(cat other.txt)" ",x"
}

basesync_sync_stops_on_a_foreign_merge() {
  abort_setup
  git merge -q origin/main >/dev/null 2>&1 || true
  bs sync --base main
  check "$(jqval .status),$RC" "in-progress,2"
  [[ $(jqval .reason) == *"MERGE_HEAD"* ]]
  bs begin --base main
  check "$(jqval .status),$RC" "in-progress,2"
}

# Review finding 5b: a binary conflict has no markers, so it is unresolved
# until its content changes.
basesync_conclude_binary_conflict() {
  bs_origin
  printf '\000a' >b.bin && git add b.bin && git commit -qm "chore: bin" && git push -q origin main
  git checkout -q -b feat
  printf '\000mine' >b.bin && git commit -qam "feat: mine"
  upstream_commit b.bin $'\001theirs' "feat: theirs"
  bs begin --base main
  check "$(jqval .status),$(jq -c .conflicts <<<"$OUT")" 'conflicting,["b.bin"]'
  bs conclude
  check "$(jqval .status),$RC" "unresolved,1"
  printf '\000both' >b.bin
  bs conclude
  check "$(jqval .status),$RC" "merged,0"
}

# Review finding 5c: an ignored file the fix pass leaves (a build output)
# does not count as an added file.
basesync_conclude_ignores_ignored_files() {
  conflict_setup
  printf 'out/\n' >.gitignore && git add .gitignore && git commit -qm "chore: ignore"
  bs begin --base main
  printf 'resolved' >a.txt
  mkdir -p out && printf 'x' >out/build.log
  bs conclude
  check "$(jqval .status),$RC" "merged,0"
}

# Review finding 4: --push pushes a merge an earlier call left unpushed, and
# never creates a branch origin does not have.
basesync_push_on_up_to_date_and_never_creates() {
  bs_origin
  git checkout -q -b feature/ENG-7-x
  local_commit a.txt a "feat: a"
  git push -q origin HEAD:refs/heads/feature/ENG-7-x
  upstream_commit b.txt b "feat: b"
  bs sync --base main
  check "$(jqval .status),$(jqval .pushed)" "merged,false"
  bs sync --base main --push
  check "$(jqval .status),$RC,$(jqval .pushed)" "up-to-date,0,true"
  check "$(git ls-remote origin refs/heads/feature/ENG-7-x | cut -f1)" "$(git rev-parse HEAD)"
  git checkout -q -b feature/ENG-8-x
  upstream_commit c.txt c "feat: c"
  bs sync --base main --push
  check "$(jqval .status),$RC,$(jqval .pushed)" "merged,0,false"
  [[ $(jqval .reason) == *"origin has no branch feature/ENG-8-x"* ]]
  bs push
  check "$(jqval .status),$RC" "no-remote-branch,0"
  check "$(git ls-remote origin refs/heads/feature/ENG-8-x | wc -l | tr -d ' ')" "0"
}

# Review finding 5d: one base-branch resolver. Without gh, origin/HEAD wins
# over a local develop in both scripts.
basesync_and_context_agree_on_the_base() {
  bs_origin
  git remote set-head origin main
  git branch develop
  git checkout -q -b feature/ENG-9-x
  CCM_OFFLINE=1 run "$BIN/ccm-base-sync" sync
  check "$(jqval .base)" "main"
  run "$BIN/ccm-context" --offline
  check "$(jqval .base_branch)" "main"
}

# Review finding 3: the branch's own copy cannot change who merges.
guard_branch_cannot_override_base_merge_owner() {
  bs_origin
  upstream_commit .claude/ccmagic.local.md $'---\nmerge_owner: reeve\nmerge_handoff_state: Awaiting Merge\nmax_feedback_passes: 3\n---\n' "chore: ccmagic config"
  git pull -q origin main
  git checkout -q -b feature/ENG-10-x
  config $'merge_owner: self\nmerge_handoff_state: Done\nmax_feedback_passes: 5'
  hook 'gh pr merge 7 --squash' ccmagic:auto-finish
  check "$(denied)" "deny"
  [[ $(jq -r .hookSpecificOutput.permissionDecisionReason <<<"$OUT") == *"merge_owner is reeve"* ]]
  run "$BIN/ccm-context" --offline
  check "$(jqval .config.merge_owner),$(jqval .config.merge_handoff_state),$(jqval .config.max_feedback_passes)" "reeve,Awaiting Merge,5"
  # With no base copy, the checkout's copy still decides.
  git update-ref -d refs/remotes/origin/main
  run "$BIN/ccm-context" --offline
  check "$(jqval .config.merge_owner)" "self"
}

basesync_fetch_failure() {
  bs_origin
  git checkout -q -b feature/ENG-5-x
  bs sync --base nosuch
  check "$(jqval .status),$RC" "fetch-failed,2"
}

basesync_base_from_the_pr_then_default() {
  bs_origin
  git checkout -q -b feature/ENG-6-x
  fx pr-view '{"baseRefName":"main"}'
  bs sync
  check "$(jqval .base),$(jqval .status)" "main,up-to-date"
  fx_err pr-view 'no pull requests found' 1
  bs sync
  check "$(jqval .base),$(jqval .status)" "main,up-to-date"
}

basesync_on_the_base_branch_fast_forwards_only() {
  bs_origin
  upstream_commit b.txt b "feat: b"
  bs sync --base main
  check "$(jqval .status),$(jqval .fast_forward),$(git rev-parse HEAD)" "merged,true,$(git rev-parse origin/main)"
  local_commit c.txt c "feat: c"
  upstream_commit d.txt d "feat: d"
  bs sync --base main
  check "$(jqval .status),$RC" "error,2"
}

basesync_usage() {
  OUT=$("$BIN/ccm-base-sync" 2>/dev/null) && RC=0 || RC=$?
  check "$RC" "4"
  OUT=$("$BIN/ccm-base-sync" begin --push 2>/dev/null) && RC=0 || RC=$?
  check "$RC" "4"
  OUT=$("$BIN/ccm-base-sync" frob 2>/dev/null) && RC=0 || RC=$?
  check "$RC" "4"
}


# cclens2 CC2-12 (2026-12-01): a branch that already contains its base is
# up-to-date whatever the tree holds. Uncommitted changes stop only a merge
# that is needed, and are left as they are.
basesync_up_to_date_with_a_dirty_tree() {
  bs_origin
  git checkout -q -b feature/ENG-11-x
  local_commit a.txt a "feat: a"
  printf 'wip' >a.txt
  bs sync --base main
  check "$(jqval .status),$RC,$(jqval .behind),$(cat a.txt)" "up-to-date,0,0,wip"
  [[ $(jqval .reason) == *"uncommitted changes to tracked files, left as they are"* ]]
}

basesync_dirty_only_when_a_merge_is_needed() {
  bs_origin
  git checkout -q -b feature/ENG-12-x
  local_commit a.txt a "feat: a"
  upstream_commit b.txt b "feat: b"
  printf 'wip' >a.txt
  local before
  before=$(git rev-parse HEAD)
  bs sync --base main
  check "$(jqval .status),$RC,$(jqval .behind),$(git rev-parse HEAD),$(cat a.txt)" "dirty,2,1,$before,wip"
  [[ $(jqval .reason) == *"1 commits behind origin/main"*"(a.txt)"* ]]
}

# Cyrus's IntentToAddHook runs `git add --intent-to-add` on a file the
# session writes, so the handoff file showed as a tracked change (` A`, then
# ` D` once auto-ticket deleted it). sync takes it out of the index, keeps
# the file, and excludes it for the next run.
basesync_unstages_the_handoff_file() {
  bs_origin
  git checkout -q -b feature/CC2-12-x
  local_commit a.txt a "feat: a"
  upstream_commit b.txt b "feat: b"
  printf 'R12. Packaging\n' >.ccmagic-ticket.md
  git add --intent-to-add .ccmagic-ticket.md
  check "$(git status --porcelain --untracked-files=no)" " A .ccmagic-ticket.md"
  bs sync --base main
  check "$(jqval .status),$RC,$(cat .ccmagic-ticket.md)" "merged,0,R12. Packaging"
  [[ $(jqval .reason) == *"took ccmagic's .ccmagic-ticket.md out of the index"* ]]
  check "$(git ls-files -- .ccmagic-ticket.md),$(git status --porcelain --untracked-files=all)" ","
  grep -qxF /.ccmagic-ticket.md .git/info/exclude
  # Deleted while still staged (the leftover a reused worktree kept).
  git add --intent-to-add -f .ccmagic-ticket.md
  rm -f .ccmagic-ticket.md
  check "$(git status --porcelain --untracked-files=no)" " D .ccmagic-ticket.md"
  bs sync --base main
  check "$(jqval .status),$RC,$(git status --porcelain --untracked-files=no)" "up-to-date,0,"
  # Added once, not again.
  check "$(grep -cxF /.ccmagic-ticket.md .git/info/exclude)" "1"
}

# A handoff file the branch itself tracks is the repository's content: it
# counts as a change like any other file.
basesync_leaves_a_committed_handoff_file_alone() {
  bs_origin
  git checkout -q -b feature/ENG-13-x
  local_commit .ccmagic-ticket.md old "chore: committed by mistake"
  upstream_commit b.txt b "feat: b"
  printf 'new' >.ccmagic-ticket.md
  bs sync --base main
  check "$(jqval .status),$RC,$(git ls-files -- .ccmagic-ticket.md)" "dirty,2,.ccmagic-ticket.md"
}


# Review of #128, finding 1: restore's reset --hard would delete a handoff
# file that is only intent-to-add. It is unstaged first, and never counts as
# a file added since begin, so recovery and abort keep it.
basesync_recovery_keeps_the_handoff_file() {
  abort_setup
  bs begin --base main
  printf 'ticket\n' >.ccmagic-ticket.md
  git add --intent-to-add .ccmagic-ticket.md
  bs sync --base main
  check "$(jqval .status),$RC,$(jqval .recovered),$(jqval .merge_in_progress)" "conflicting,1,true,false"
  check "$(cat .ccmagic-ticket.md),$(git ls-files -- .ccmagic-ticket.md)" "ticket,"
  bs begin --base main
  git add --intent-to-add -f .ccmagic-ticket.md
  bs abort
  check "$(jqval .status),$RC,$(cat .ccmagic-ticket.md)" "aborted,0,ticket"
}

# Finding 2: an exclude file whose last line has no newline gets one before
# the entry. Finding 6: with no handoff file, the clone's exclude is left
# alone, and the reason says when it is written.
basesync_handoff_exclude_line() {
  bs_origin
  git checkout -q -b feature/ENG-14-x
  local_commit a.txt a "feat: a"
  printf '# mine\n*.local' >.git/info/exclude
  bs sync --base main
  check "$(jqval .status),$(cat .git/info/exclude)" $'up-to-date,# mine\n*.local'
  [[ $(jqval .reason) != *"info/exclude"* ]]
  printf 'ticket\n' >.ccmagic-ticket.md
  bs sync --base main
  check "$(cat .git/info/exclude)" $'# mine\n*.local\n/.ccmagic-ticket.md'
  [[ $(jqval .reason) == *"added /.ccmagic-ticket.md to "*"info/exclude"* ]]
  bs sync --base main
  [[ $(jqval .reason) != *"info/exclude"* ]]
}

# Finding 3: an undo that fails partway leaves the merge in the checkout, and
# says so, whatever behind is.
basesync_restore_error_reports_merge_in_progress() {
  abort_setup
  bs begin --base main
  local st
  st=$(git rev-parse --path-format=absolute --git-dir)/ccmagic/base-sync.json
  jq '.head = "0000000000000000000000000000000000000000"' "$st" >"$T/st" && command cp -f "$T/st" "$st"
  bs sync --base main
  check "$(jqval .status),$RC,$(jqval .behind),$(jqval .merge_in_progress)" "error,2,0,true"
  [ -e .git/MERGE_HEAD ]
}

# ---- ccm-ci-status ---------------------------------------------------------

ci_green() {
  pr_open
  fx pr-checks '[{"name":"test","state":"SUCCESS","bucket":"pass"},{"name":"lint","state":"SKIPPED","bucket":"skipping"}]'
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status),$RC,$(jqval .source)" "green,0,checks"
}

ci_pending() {
  pr_open
  fx pr-checks '[{"name":"test","state":"IN_PROGRESS","bucket":"pending"},{"name":"lint","state":"SUCCESS","bucket":"pass"}]' 8
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status),$RC" "pending,2"
}

ci_failed_wins_over_pending() {
  pr_open
  fx pr-checks '[{"name":"test","state":"FAILURE","bucket":"fail"},{"name":"e2e","state":"IN_PROGRESS","bucket":"pending"}]' 1
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status),$RC,$(jqval .reason)" "failed,1,failing: test"
}

ci_403_falls_back_to_actions_green() {
  pr_open
  fx_err pr-checks 'GraphQL: Resource not accessible by personal access token (HTTP 403)' 1
  fx run-list '[{"databaseId":1,"workflowName":"CI","status":"completed","conclusion":"success"},{"databaseId":2,"workflowName":"Docs","status":"completed","conclusion":"skipped"}]'
  fx status '{"state":"pending","total_count":0,"statuses":[]}'
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status),$RC,$(jqval .source)" "green,0,actions-fallback"
}

ci_403_fallback_sees_running_workflow() {
  pr_open
  fx_err pr-checks 'HTTP 403' 1
  fx run-list '[{"databaseId":1,"workflowName":"CI","status":"in_progress","conclusion":null}]'
  fx status '{"state":"pending","total_count":0,"statuses":[]}'
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status),$RC" "pending,2"
}

ci_403_fallback_failed_status() {
  pr_open
  fx_err pr-checks 'HTTP 403' 1
  fx run-list '[]'
  fx status '{"state":"failure","total_count":1,"statuses":[{"context":"ext/ci","state":"failure"}]}'
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status),$(jqval .reason)" "failed,failing: ext/ci"
}

ci_unreadable_when_everything_fails() {
  pr_open
  fx_err pr-checks 'HTTP 403' 1
  fx_err run-list 'HTTP 403' 1
  fx_err status 'HTTP 403' 1
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status),$RC" "unreadable,3"
}

ci_no_ci_when_no_workflows_and_unprotected() {
  pr_open
  fx_err pr-checks 'no checks reported on the '"'"'feature/ENG-1-x'"'"' branch' 1
  fx run-list '[]'
  fx status '{"state":"pending","total_count":0,"statuses":[]}'
  fx_err protection 'gh: Branch not protected (HTTP 404)' 1
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status),$RC" "no-ci,0"
}

ci_hidden_checks_and_unreadable_protection_fail_closed() {
  pr_open
  fx_err pr-checks 'Resource not accessible by personal access token (HTTP 403)' 1
  fx run-list '[]'
  fx status '{"state":"pending","total_count":0,"statuses":[]}'
  fx_err protection 'Resource not accessible by personal access token (HTTP 403)' 1
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status),$RC" "unreadable,3"
}

ci_hidden_checks_but_unprotected_branch_is_no_ci() {
  pr_open
  fx_err pr-checks 'HTTP 403' 1
  fx run-list '[]'
  fx status '{"state":"pending","total_count":0,"statuses":[]}'
  fx_err protection 'gh: Branch not protected (HTTP 404)' 1
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status)" "no-ci"
}

ci_not_registered_when_workflows_exist() {
  workflows
  pr_open
  fx pr-checks '[]'
  fx run-list '[]'
  fx status '{"state":"pending","total_count":0,"statuses":[]}'
  fx_err protection 'HTTP 404' 1
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status),$RC" "not-registered,2"
}

ci_not_registered_when_required_checks_exist() {
  pr_open
  fx pr-checks '[]'
  fx run-list '[]'
  fx status '{"state":"pending","total_count":0,"statuses":[]}'
  fx protection '{"contexts":["ci/test"],"checks":[{"context":"ci/test"}]}'
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status)" "not-registered"
}

ci_conflicting_pr_is_not_waited_on() {
  workflows
  pr_open CONFLICTING
  fx pr-checks '[]'
  fx run-list '[]'
  fx status '{"state":"pending","total_count":0,"statuses":[]}'
  fx_err protection 'HTTP 404' 1
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status),$RC" "conflicting,6"
}

ci_watch_stops_on_conflicting_pr() {
  workflows
  pr_open CONFLICTING
  fx pr-checks '[]'
  fx run-list '[]'
  fx status '{"state":"pending","total_count":0,"statuses":[]}'
  fx_err protection 'HTTP 404' 1
  run "$BIN/ccm-ci-status" 7 --watch --wait-key k --timeout-minutes 30 --interval 0
  check "$(jqval .status),$RC" "conflicting,6"
  check "$(find "$(git rev-parse --git-dir)/ccmagic" -type f | wc -l | tr -d ' ')" "0"
}

ci_conflicting_pr_with_checks_reports_checks() {
  pr_open CONFLICTING
  fx pr-checks '[{"name":"test","state":"SUCCESS","bucket":"pass"}]'
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status)" "green"
}

ci_watch_times_out_on_shared_deadline() {
  pr_open
  fx pr-checks '[{"name":"test","state":"IN_PROGRESS","bucket":"pending"}]' 8
  run "$BIN/ccm-ci-status" 7 --watch --wait-key run1-pass1 --timeout-minutes 0 --interval 0
  check "$(jqval .status),$RC" "timeout,5"
  # The deadline file is cleared once the wait ends.
  check "$(find "$(git rev-parse --git-dir)/ccmagic" -type f | wc -l | tr -d ' ')" "0"
}

ci_watch_returns_call_again_before_deadline() {
  pr_open
  fx pr-checks '[{"name":"test","state":"IN_PROGRESS","bucket":"pending"}]' 8
  run "$BIN/ccm-ci-status" 7 --watch --wait-key run1-pass1 --timeout-minutes 30 --interval 1 --max-call-seconds 0
  check "$(jqval .status),$(jqval .call_again),$RC" "pending,true,2"
  check "$(wc -c <"$(git rev-parse --git-dir)/ccmagic/ci-wait-run1-pass1" | tr -d ' ')" "11"
}

ci_watch_returns_when_settled() {
  pr_open
  fx pr-checks '[{"name":"test","state":"SUCCESS","bucket":"pass"}]'
  run "$BIN/ccm-ci-status" 7 --watch --wait-key k --interval 0
  check "$(jqval .status),$RC" "green,0"
}

# ci.ignore in .reeve/policy.yml on the base branch (RV-74): advisory checks.
COPILOT_POLICY='version: 1
tiers:
  reviewed: {default: true}
ci:
  required:
    - { name: test, app: github-actions }
  ignore:
    - { name: copilot-pull-request-reviewer, app: github-actions }  # advisory
'

ci_ignore_failed_advisory_check_is_green() {
  pr_open
  fx pr-checks '[{"name":"test","state":"SUCCESS","bucket":"pass"},{"name":"copilot-pull-request-reviewer","state":"FAILURE","bucket":"fail"}]' 1
  fx policy "$COPILOT_POLICY"
  fx check-runs '{"check_runs":[{"name":"test","app":{"slug":"github-actions"}},{"name":"copilot-pull-request-reviewer","app":{"slug":"github-actions"}}]}'
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status),$RC,$(jqval .reason)" "green,0,all counted checks passed; advisory, not counted (ci.ignore): copilot-pull-request-reviewer: FAILURE"
  check "$(jqval '.advisory | length'),$(jqval '.checks | length'),$(jqval '.checks[1].advisory')" "1,2,true"
  # The policy is read from the PR's base branch, not the working tree.
  grep -q 'contents/.reeve/policy.yml?ref=main' "$GH_FIXTURES/calls.log"
}

ci_ignore_unlisted_failure_still_fails() {
  pr_open
  fx pr-checks '[{"name":"lint","state":"FAILURE","bucket":"fail"},{"name":"copilot-pull-request-reviewer","state":"FAILURE","bucket":"fail"}]' 1
  fx policy "$COPILOT_POLICY"
  fx check-runs '{"check_runs":[{"name":"lint","app":{"slug":"github-actions"}},{"name":"copilot-pull-request-reviewer","app":{"slug":"github-actions"}}]}'
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status),$RC,$(jqval .reason)" "failed,1,failing: lint; advisory, not counted (ci.ignore): copilot-pull-request-reviewer: FAILURE"
}

ci_ignore_pending_advisory_check_is_not_waited_on() {
  pr_open
  fx pr-checks '[{"name":"test","state":"SUCCESS","bucket":"pass"},{"name":"copilot-pull-request-reviewer","state":"IN_PROGRESS","bucket":"pending"}]' 8
  fx policy "$COPILOT_POLICY"
  fx check-runs '{"check_runs":[{"name":"copilot-pull-request-reviewer","app":{"slug":"github-actions"}}]}'
  run "$BIN/ccm-ci-status" 7 --watch --wait-key k --timeout-minutes 30 --interval 0
  check "$(jqval .status),$RC" "green,0"
}

ci_ignore_other_app_is_counted() {
  pr_open
  fx pr-checks '[{"name":"test","state":"SUCCESS","bucket":"pass"},{"name":"copilot-pull-request-reviewer","state":"FAILURE","bucket":"fail"}]' 1
  fx policy "$COPILOT_POLICY"
  fx check-runs '{"check_runs":[{"name":"copilot-pull-request-reviewer","app":{"slug":"someone-else"}}]}'
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status),$(jqval .reason),$(jqval '.advisory // "none"')" "failed,failing: copilot-pull-request-reviewer,none"
}

ci_ignore_unreadable_app_matches_by_name_and_says_so() {
  pr_open
  fx pr-checks '[{"name":"test","state":"SUCCESS","bucket":"pass"},{"name":"copilot-pull-request-reviewer","state":"FAILURE","bucket":"fail"}]' 1
  fx policy "$COPILOT_POLICY"
  fx_err check-runs 'Resource not accessible by personal access token (HTTP 403)' 1
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status),$(jqval '.advisory[0].owner_unverified')" "green,true"
}

ci_ignore_status_creator_is_checked() {
  pr_open
  fx pr-checks '[{"name":"test","state":"SUCCESS","bucket":"pass"},{"name":"ext/advice","state":"FAILURE","bucket":"fail"}]' 1
  fx policy 'ci:
  ignore:
    - context: ext/advice
      creator: bot
'
  fx statuses '[{"context":"ext/advice","creator":{"login":"Bot"}}]'
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status)" "green"
  fx statuses '[{"context":"ext/advice","creator":{"login":"bot"}},{"context":"ext/advice","creator":{"login":"mallory"}}]'
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status)" "failed"
}

ci_ignore_no_policy_changes_nothing() {
  pr_open
  fx pr-checks '[{"name":"test","state":"SUCCESS","bucket":"pass"},{"name":"copilot-pull-request-reviewer","state":"FAILURE","bucket":"fail"}]' 1
  fx_err policy 'gh: Not Found (HTTP 404)' 1
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status),$(jqval '.policy_note // "none"')" "failed,none"
}

ci_ignore_policy_in_both_lists_ignores_nothing() {
  pr_open
  fx pr-checks '[{"name":"test","state":"SUCCESS","bucket":"pass"},{"name":"copilot","state":"FAILURE","bucket":"fail"}]' 1
  fx policy 'ci:
  required:
    - { name: copilot }
  ignore:
    - { name: copilot, app: github-actions }
'
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status),$(jqval .policy_note)" "failed,ci.ignore not applied: listed in both ci.required and ci.ignore: copilot; Reeve refuses this policy"
}

ci_ignore_unparseable_list_ignores_nothing() {
  pr_open
  fx pr-checks '[{"name":"test","state":"SUCCESS","bucket":"pass"},{"name":"copilot","state":"FAILURE","bucket":"fail"}]' 1
  fx policy 'ci:
  ignore: [{ name: copilot }]
'
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status),$(jqval .policy_note)" "failed,ci.ignore not applied: ci.ignore is not a block list"
}

ci_ignore_only_advisory_checks_is_not_green() {
  pr_open
  workflows
  fx pr-checks '[{"name":"copilot","state":"FAILURE","bucket":"fail"}]' 1
  fx policy 'ci:
  ignore:
    - name: copilot
'
  fx_err protection 'gh: Branch not protected (HTTP 404)' 1
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status),$RC,$(jqval '.advisory[0].name')" "not-registered,2,copilot"
}

ci_ignore_green_reads_no_policy() {
  pr_open
  fx pr-checks '[{"name":"test","state":"SUCCESS","bucket":"pass"}]'
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status),$(grep -c 'policy.yml' "$GH_FIXTURES/calls.log" || true)" "green,0"
}

# The Actions fallback (a fine-grained token gets 403 on check runs, as in Cyrus
# sessions) names a check after its workflow; ci.ignore names jobs.
ci_ignore_fallback_matches_jobs_not_workflows() {
  pr_open
  fx_err pr-checks 'GraphQL: Resource not accessible by personal access token (HTTP 403)' 1
  fx run-list '[{"databaseId":11,"workflowName":"CI","status":"completed","conclusion":"success"},{"databaseId":12,"workflowName":"Copilot","status":"completed","conclusion":"failure"}]'
  fx status '{"state":"pending","total_count":0,"statuses":[]}'
  fx policy "$COPILOT_POLICY"
  fx jobs-12 '{"jobs":[{"name":"copilot-pull-request-reviewer","status":"completed","conclusion":"failure"}]}'
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status),$RC,$(jqval .source),$(jqval '.advisory[0].name'),$(jqval '.advisory[0].owner_unverified // false')" "green,0,actions-fallback,copilot-pull-request-reviewer,false"
  # The check-runs API is not read: a job's App is github-actions.
  check "$(grep -c 'check-runs' "$GH_FIXTURES/calls.log" || true)" "0"
}

ci_ignore_fallback_counts_other_jobs_of_the_workflow() {
  pr_open
  fx_err pr-checks 'HTTP 403' 1
  fx run-list '[{"databaseId":12,"workflowName":"Copilot","status":"completed","conclusion":"failure"}]'
  fx status '{"state":"pending","total_count":0,"statuses":[]}'
  fx policy "$COPILOT_POLICY"
  fx jobs-12 '{"jobs":[{"name":"copilot-pull-request-reviewer","status":"completed","conclusion":"failure"},{"name":"other","status":"completed","conclusion":"failure"}]}'
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status),$(jqval .reason)" "failed,failing: other; advisory, not counted (ci.ignore): copilot-pull-request-reviewer: failure"
}

ci_ignore_fallback_never_matches_a_workflow_name() {
  pr_open
  fx_err pr-checks 'HTTP 403' 1
  fx run-list '[{"databaseId":12,"workflowName":"Copilot","status":"completed","conclusion":"failure"}]'
  fx status '{"state":"pending","total_count":0,"statuses":[]}'
  fx policy 'ci:
  ignore:
    - name: Copilot
'
  fx_err jobs-12 'HTTP 403' 1
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status),$(jqval .reason)" "failed,failing: Copilot"
}

ci_ignore_fallback_job_from_listed_app_only() {
  pr_open
  fx_err pr-checks 'HTTP 403' 1
  fx run-list '[{"databaseId":12,"workflowName":"Copilot","status":"in_progress","conclusion":null}]'
  fx status '{"state":"pending","total_count":0,"statuses":[]}'
  fx policy 'ci:
  ignore:
    - { name: copilot-pull-request-reviewer, app: some-other-app }
'
  fx jobs-12 '{"jobs":[{"name":"copilot-pull-request-reviewer","status":"in_progress","conclusion":null}]}'
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status),$(jqval .reason)" "pending,running: copilot-pull-request-reviewer"
}

ci_ignore_parses_quoted_commas_in_flow_entries() {
  pr_open
  fx pr-checks '[{"name":"test","state":"SUCCESS","bucket":"pass"},{"name":"lint, strict","state":"FAILURE","bucket":"fail"}]' 1
  fx policy 'ci:
  ignore:
    - { name: "lint, strict" }
'
  run "$BIN/ccm-ci-status" 7
  check "$(jqval .status),$(jqval '.advisory[0].name')" "green,lint, strict"
}

merge_gate_passes_with_failed_advisory_check() {
  pr_open
  fx pr-checks '[{"name":"test","state":"SUCCESS","bucket":"pass"},{"name":"copilot-pull-request-reviewer","state":"FAILURE","bucket":"fail"}]' 1
  fx policy "$COPILOT_POLICY"
  fx check-runs '{"check_runs":[{"name":"copilot-pull-request-reviewer","app":{"slug":"github-actions"}}]}'
  run "$BIN/ccm-merge-gate" 7
  check "$(jqval .pass),$RC,$(jqval '.ci.advisory[0].name')" "true,0,copilot-pull-request-reviewer"
}



# ---- ccm-ci-status --attribute (RV-165) -------------------------------------

# A failed `test` job (job 555 of run 9) on the PR head, and the base tip base1.
attr_red_test() {
  pr_open
  fx pr-checks '[{"name":"test (ubuntu-latest)","state":"FAILURE","bucket":"fail","link":"https://github.com/acme/app/actions/runs/9/job/555"},{"name":"lint","state":"SUCCESS","bucket":"pass","link":"https://github.com/acme/app/actions/runs/9/job/556"}]' 1
  fx branch '{"commit":{"sha":"base1"}}'
  fx status-base1 '{"state":"success","total_count":0,"statuses":[]}'
}
base_runs() { fx check-runs-base1 "{\"check_runs\":$1}"; }

ci_attribute_log_unreadable_is_not_the_prs() {
  attr_red_test
  fx_err logs-555 'gh: Resource not accessible by personal access token (HTTP 403)' 1
  base_runs '[{"name":"test (ubuntu-latest)","status":"completed","conclusion":"success"}]'
  run "$BIN/ccm-ci-status" 7 --attribute
  check "$(jqval .status),$RC,$(jqval .attribution.verdict)" "failed,1,not-attributable"
  check "$(jqval '.attribution.checks[0] | [.name, .kind, .job_id, .log, .base, .attributable] | join(",")')" "test (ubuntu-latest),actions,555,unreadable,green,false"
  check "$(jqval .attribution.base_sha),$(jqval .attribution.reason)" "base1,not attributable to the PR: test (ubuntu-latest) (log unreadable)"
}

ci_attribute_base_red_is_not_the_prs() {
  attr_red_test
  fx logs-555 'log text'
  base_runs '[{"name":"test (ubuntu-latest)","status":"completed","conclusion":"failure"}]'
  run "$BIN/ccm-ci-status" 7 --attribute
  check "$(jqval .attribution.verdict),$(jqval '.attribution.checks[0].log'),$(jqval '.attribution.checks[0].base')" "not-attributable,readable,red"
  check "$(jqval .attribution.reason)" "not attributable to the PR: test (ubuntu-latest) (also failing on main)"
}

ci_attribute_readable_failure_is_the_prs() {
  attr_red_test
  fx logs-555 'log text'
  base_runs '[{"name":"test (ubuntu-latest)","status":"completed","conclusion":"success"}]'
  run "$BIN/ccm-ci-status" 7 --attribute
  check "$(jqval .attribution.verdict),$(jqval '.attribution.checks[0].attributable')" "attributable,true"
  check "$(jqval .attribution.reason)" "attributable to the PR: test (ubuntu-latest) (log readable, green on main)"
}

ci_attribute_one_own_failure_makes_it_the_prs() {
  pr_open
  fx pr-checks '[{"name":"test","state":"FAILURE","bucket":"fail","link":"https://github.com/acme/app/actions/runs/9/job/555"},{"name":"build","state":"FAILURE","bucket":"fail","link":"https://github.com/acme/app/actions/runs/9/job/557"}]' 1
  fx branch '{"commit":{"sha":"base1"}}'
  fx_err logs-555 'HTTP 403' 1
  fx logs-557 'log text'
  base_runs '[{"name":"build","status":"in_progress","conclusion":null}]'
  run "$BIN/ccm-ci-status" 7 --attribute
  check "$(jqval .attribution.verdict),$(jqval '[.attribution.checks[] | .base] | join(",")')" "attributable,absent,pending"
  check "$(jqval .attribution.reason)" "attributable to the PR: build (log readable, pending on main)"
}

ci_attribute_other_repo_link_is_not_actions() {
  pr_open
  fx pr-checks '[{"name":"ext","state":"FAILURE","bucket":"fail","link":"https://github.com/evil/app/actions/runs/9/job/555"}]' 1
  fx branch '{"commit":{"sha":"base1"}}'
  fx logs-555 'log text'
  base_runs '[]'
  run "$BIN/ccm-ci-status" 7 --attribute
  check "$(jqval '.attribution.checks[0] | [.kind, .log, .base] | join(",")'),$(jqval .attribution.verdict)" "other,n/a,absent,attributable"
  check "$(grep -c 'actions/jobs/555/logs' "$GH_FIXTURES/calls.log" || true)" "0"
}

ci_attribute_failed_status_red_on_base() {
  pr_open
  fx_err pr-checks 'HTTP 403' 1
  fx run-list '[]'
  fx status '{"state":"failure","total_count":1,"statuses":[{"context":"ext/ci","state":"failure"}]}'
  fx branch '{"commit":{"sha":"base1"}}'
  fx_err check-runs-base1 'HTTP 403' 1
  fx run-list-base1 '[]'
  fx status-base1 '{"state":"failure","total_count":1,"statuses":[{"context":"ext/ci","state":"error"}]}'
  run "$BIN/ccm-ci-status" 7 --attribute
  check "$(jqval '.attribution.checks[0] | [.name, .kind, .base] | join(",")'),$(jqval .attribution.verdict)" "ext/ci,other,red,not-attributable"
}

# On the Actions fallback a failed workflow run is broken into its failed
# jobs, and the base tip's check runs fall back to its runs' jobs.
ci_attribute_fallback_reads_jobs() {
  pr_open
  fx_err pr-checks 'HTTP 403' 1
  fx run-list '[{"databaseId":9,"workflowName":"CI","status":"completed","conclusion":"failure"}]'
  fx status '{"state":"pending","total_count":0,"statuses":[]}'
  fx jobs-9 '{"jobs":[{"id":555,"name":"test (ubuntu-latest)","status":"completed","conclusion":"failure"},{"id":556,"name":"lint","status":"completed","conclusion":"success"}]}'
  fx_err logs-555 'HTTP 403' 1
  fx branch '{"commit":{"sha":"base1"}}'
  fx_err check-runs-base1 'HTTP 403' 1
  fx run-list-base1 '[{"databaseId":4,"workflowName":"CI","status":"completed","conclusion":"failure"}]'
  fx jobs-4 '{"jobs":[{"id":40,"name":"test (ubuntu-latest)","status":"completed","conclusion":"failure"}]}'
  fx status-base1 '{"state":"success","total_count":0,"statuses":[]}'
  run "$BIN/ccm-ci-status" 7 --attribute
  check "$(jqval '.attribution.checks | length'),$(jqval '.attribution.checks[0] | [.name, .job_id, .log, .base] | join(",")')" "1,test (ubuntu-latest),555,unreadable,red"
  check "$(jqval .attribution.reason)" "not attributable to the PR: test (ubuntu-latest) (log unreadable, also failing on main)"
}

ci_attribute_unreadable_base_is_not_red() {
  attr_red_test
  fx logs-555 'log text'
  fx_err branch 'HTTP 403' 1
  run "$BIN/ccm-ci-status" 7 --attribute
  check "$(jqval .attribution.verdict),$(jqval '.attribution.checks[0].base'),$(jqval .attribution.base_sha)" "attributable,unreadable,null"
}

ci_attribute_null_unless_failed() {
  pr_open
  fx pr-checks '[{"name":"test","state":"SUCCESS","bucket":"pass"}]'
  run "$BIN/ccm-ci-status" 7 --attribute
  check "$(jqval .status),$RC,$(jqval .attribution)" "green,0,null"
  check "$(grep -c 'branches/' "$GH_FIXTURES/calls.log" || true)" "0"
}

ci_attribute_not_with_watch() {
  pr_open
  run "$BIN/ccm-ci-status" 7 --watch --attribute
  check "$RC" "4"
}

ci_without_attribute_is_unchanged() {
  attr_red_test
  run "$BIN/ccm-ci-status" 7
  check "$(jqval 'has("attribution")'),$(grep -c 'logs\|branches/' "$GH_FIXTURES/calls.log" || true)" "false,0"
}

# ---- ccm-merge-gate --------------------------------------------------------

merge_gate_passes() {
  pr_open MERGEABLE '[{"author":{"login":"rev"},"state":"APPROVED","submittedAt":"2026-09-01T00:00:00Z"}]'
  fx pr-checks '[{"name":"test","state":"SUCCESS","bucket":"pass"}]'
  run "$BIN/ccm-merge-gate" 7
  check "$(jqval .pass),$RC,$(jqval '.warnings | length')" "true,0,0"
}

merge_gate_warns_without_approval() {
  pr_open
  fx pr-checks '[{"name":"test","state":"SUCCESS","bucket":"pass"}]'
  run "$BIN/ccm-merge-gate" 7
  check "$(jqval .pass),$(jqval '.warnings[0]')" "true,no approving review"
}

merge_gate_blocks_conflicts() {
  pr_open CONFLICTING
  fx pr-checks '[{"name":"test","state":"SUCCESS","bucket":"pass"}]'
  run "$BIN/ccm-merge-gate" 7
  check "$(jqval .pass),$RC,$(jqval '.blockers[0]')" "false,1,merge conflicts with main"
}

merge_gate_blocks_unknown_mergeability() {
  pr_open UNKNOWN
  fx pr-checks '[{"name":"test","state":"SUCCESS","bucket":"pass"}]'
  run "$BIN/ccm-merge-gate" 7
  check "$(jqval .pass),$(jqval '.blockers | length')" "false,1"
}

merge_gate_blocks_red_ci() {
  pr_open
  fx pr-checks '[{"name":"test","state":"FAILURE","bucket":"fail"}]' 1
  run "$BIN/ccm-merge-gate" 7
  check "$(jqval .pass),$(jqval '.blockers[0]')" "false,CI failed: failing: test"
}

merge_gate_blocks_changes_requested() {
  pr_open MERGEABLE '[{"author":{"login":"a"},"state":"APPROVED","submittedAt":"2026-09-01T00:00:00Z"},{"author":{"login":"b"},"state":"CHANGES_REQUESTED","submittedAt":"2026-09-02T00:00:00Z"},{"author":{"login":"b"},"state":"COMMENTED","submittedAt":"2026-09-03T00:00:00Z"}]'
  fx pr-checks '[{"name":"test","state":"SUCCESS","bucket":"pass"}]'
  run "$BIN/ccm-merge-gate" 7
  check "$(jqval .pass),$(jqval '.blockers[0]')" "false,changes requested by b"
}

merge_gate_later_approval_clears_changes_requested() {
  pr_open MERGEABLE '[{"author":{"login":"b"},"state":"CHANGES_REQUESTED","submittedAt":"2026-09-02T00:00:00Z"},{"author":{"login":"b"},"state":"APPROVED","submittedAt":"2026-09-04T00:00:00Z"}]'
  fx pr-checks '[{"name":"test","state":"SUCCESS","bucket":"pass"}]'
  run "$BIN/ccm-merge-gate" 7
  check "$(jqval .pass)" "true"
}

merge_gate_unreadable_pr() {
  fx_err pr-view 'no pull requests found' 1
  run "$BIN/ccm-merge-gate" 7
  check "$(jqval .pass),$RC" "false,3"
}

merge_gate_red_ci_handoff_under_reeve() {
  config 'merge_owner: reeve'
  attr_red_test
  fx_err logs-555 'HTTP 403' 1
  base_runs '[]'
  run "$BIN/ccm-merge-gate" 7 --red-ci-handoff
  check "$(jqval .pass),$RC,$(jqval '.blockers | length'),$(jqval '.ci_handoff.checks[0]')" "true,0,0,test (ubuntu-latest)"
  check "$(jqval .ci_handoff.reason)" "not attributable to the PR: test (ubuntu-latest) (log unreadable)"
}

merge_gate_red_ci_handoff_refused_under_self() {
  attr_red_test
  fx_err logs-555 'HTTP 403' 1
  base_runs '[]'
  run "$BIN/ccm-merge-gate" 7 --red-ci-handoff
  check "$(jqval .pass),$RC,$(jqval .ci_handoff),$(jqval .ci_handoff_refused)" "false,1,null,merge_owner is self, not reeve"
}

merge_gate_red_ci_handoff_refused_when_the_prs() {
  config 'merge_owner: reeve'
  attr_red_test
  fx logs-555 'log text'
  base_runs '[{"name":"test (ubuntu-latest)","status":"completed","conclusion":"success"}]'
  run "$BIN/ccm-merge-gate" 7 --red-ci-handoff
  check "$(jqval .pass),$(jqval '.blockers[0]'),$(jqval .ci_handoff_refused)" "false,CI failed: failing: test (ubuntu-latest),attributable to the PR: test (ubuntu-latest) (log readable, green on main)"
}

merge_gate_red_ci_handoff_keeps_other_blockers() {
  config 'merge_owner: reeve'
  attr_red_test
  pr_open CONFLICTING
  fx_err logs-555 'HTTP 403' 1
  base_runs '[]'
  run "$BIN/ccm-merge-gate" 7 --red-ci-handoff
  check "$(jqval .pass),$(jqval '.blockers | join(";")'),$(jqval '.ci_handoff.checks[0]')" "false,merge conflicts with main,test (ubuntu-latest)"
}

merge_gate_without_handoff_flag_blocks_red_ci_under_reeve() {
  config 'merge_owner: reeve'
  attr_red_test
  fx_err logs-555 'HTTP 403' 1
  base_runs '[]'
  run "$BIN/ccm-merge-gate" 7
  check "$(jqval .pass),$(jqval 'has("ci_handoff")')" "false,false"
}

# ---- pre-tool-use-guard: merge gate ----------------------------------------

guard_ignores_other_commands() {
  hook 'git status && gh pr view 7'
  check "$(denied),$RC" "allow,0"
  check "$(test -f "$GH_FIXTURES/calls.log" && echo called || echo none)" "none"
}

# RV-165: a red CI that is not the PR's never lets an autonomous run merge.
guard_red_ci_not_attributable_still_denies_merge() {
  attr_red_test
  fx_err logs-555 'HTTP 403' 1
  base_runs '[]'
  hook 'gh pr merge 7 --squash' ccmagic:auto-finish
  check "$(denied)" "deny"
}

guard_ignores_merge_text_in_strings() {
  hook 'echo "run gh pr merge later"' ccmagic:auto-finish
  check "$(denied)" "allow"
}

guard_interactive_default_is_off() {
  pr_open CONFLICTING
  hook 'gh pr merge 7 --squash --delete-branch'
  check "$(denied)" "allow"
}

guard_autonomous_agent_blocked_by_gate() {
  pr_open CONFLICTING
  fx pr-checks '[{"name":"test","state":"SUCCESS","bucket":"pass"}]'
  hook 'gh pr merge 7 --squash --delete-branch' ccmagic:auto-finish
  check "$(denied)" "deny"
  [[ $(jq -r .hookSpecificOutput.permissionDecisionReason <<<"$OUT") == *"merge conflicts with main"* ]]
}

guard_autonomous_agent_allowed_when_gate_passes() {
  pr_open
  fx pr-checks '[{"name":"test","state":"SUCCESS","bucket":"pass"}]'
  hook 'cd /tmp/wt && gh pr merge 7 --squash' ccmagic:auto-finish
  check "$(denied)" "allow"
}

guard_autonomous_override_is_ignored() {
  pr_open CONFLICTING
  fx pr-checks '[{"name":"test","state":"SUCCESS","bucket":"pass"}]'
  hook 'CCMAGIC_MERGE_OVERRIDE=1 gh pr merge 7 --squash' ccmagic:auto-finish
  check "$(denied)" "deny"
}

guard_autonomous_config_counts_as_autonomous() {
  config 'autonomous: true'
  pr_open CONFLICTING
  fx pr-checks '[{"name":"test","state":"SUCCESS","bucket":"pass"}]'
  hook 'gh pr merge --squash'
  check "$(denied)" "deny"
}

guard_reeve_never_merges_autonomously() {
  config 'merge_owner: reeve'
  pr_open
  fx pr-checks '[{"name":"test","state":"SUCCESS","bucket":"pass"}]'
  hook 'gh pr merge 7 --squash' ccmagic:auto-finish
  check "$(denied)" "deny"
  [[ $(jq -r .hookSpecificOutput.permissionDecisionReason <<<"$OUT") == *reeve* ]]
}

guard_interactive_merge_guard_on() {
  config 'merge_guard: on'
  pr_open
  fx pr-checks '[{"name":"test","state":"FAILURE","bucket":"fail"}]' 1
  hook 'gh pr merge https://github.com/acme/app/pull/7 --squash'
  check "$(denied)" "deny"
  grep -q 'pr checks 7' "$GH_FIXTURES/calls.log"
}

guard_interactive_override_allowed() {
  config 'merge_guard: on'
  pr_open CONFLICTING
  hook 'CCMAGIC_MERGE_OVERRIDE=1 gh pr merge 7 --squash'
  check "$(denied)" "allow"
}

guard_api_merge_is_gated() {
  pr_open CONFLICTING
  fx pr-checks '[{"name":"test","state":"SUCCESS","bucket":"pass"}]'
  hook 'gh api -X PUT repos/acme/app/pulls/7/merge -f merge_method=squash' ccmagic:auto-finish
  check "$(denied)" "deny"
}

# ---- pre-tool-use-guard: force push ----------------------------------------

guard_force_push_to_main_denied_interactively() {
  hook 'git push --force origin main'
  check "$(denied)" "deny"
}

guard_force_push_plus_refspec_denied() {
  hook 'git push origin +HEAD:refs/heads/main'
  check "$(denied)" "deny"
}

guard_force_push_own_branch_allowed_interactively() {
  git checkout -q -b feature/ENG-1-x
  hook 'git push --force-with-lease'
  check "$(denied)" "allow"
}

guard_force_push_denied_autonomously() {
  git checkout -q -b feature/ENG-1-x
  hook 'git push -fu origin feature/ENG-1-x' ccmagic:auto-push
  check "$(denied)" "deny"
}

guard_force_push_message_names_the_remote() {
  git checkout -q -b feature/ENG-1-x
  hook 'git push -fu origin feature/ENG-1-x' ccmagic:auto-push
  check "$(printf '%s' "$OUT" | grep -c 'git pull --rebase origin feature/ENG-1-x')" "1"
}

guard_normal_push_allowed_autonomously() {
  git checkout -q -b feature/ENG-1-x
  hook 'git pull --rebase && git push -u origin feature/ENG-1-x' ccmagic:auto-push
  check "$(denied)" "allow"
}

# shellcheck disable=SC2016 # the literal command text
guard_autonomous_review_stats_need_local() {
  hook '"${CLAUDE_PLUGIN_ROOT}/bin/ccm-review-route" --record testing=3,performance=0' ccmagic:auto-review
  check "$(denied)" "deny"
  [[ $(jq -r .hookSpecificOutput.permissionDecisionReason <<<"$OUT") == *"--local"* ]]
  hook '"${CLAUDE_PLUGIN_ROOT}/bin/ccm-review-route" --record testing=3 --local' ccmagic:auto-review
  check "$(denied)" "allow"
  config 'autonomous: true'
  hook 'ccm-review-route --record testing=3'
  check "$(denied)" "deny"
}

guard_interactive_review_stats_allowed() {
  hook 'ccm-review-route --record testing=3'
  check "$(denied)" "allow"
  hook 'ccm-review-route main...HEAD' ccmagic:auto-review
  check "$(denied)" "allow"
}

# ---- pre-tool-use-guard: sensitive files -----------------------------------

guard_add_env_denied() {
  echo SECRET=1 >.env
  hook 'git add .env src/app.ts'
  check "$(denied)" "deny"
  [[ $(jq -r .hookSpecificOutput.permissionDecisionReason <<<"$OUT") == *".env"* ]]
}

guard_add_all_picks_up_untracked_key() {
  echo k >server.pem
  echo x >app.ts
  hook 'git add -A && git commit -m "feat: add server"'
  check "$(denied)" "deny"
}

guard_add_all_respects_gitignore() {
  echo '.env' >.gitignore
  echo SECRET=1 >.env
  echo x >app.ts
  hook 'git add . && git commit -m "feat: x"'
  check "$(denied)" "allow"
}

guard_add_after_dashdash_checked() {
  echo SECRET=1 >-weird.env
  echo SECRET=1 >.env
  hook 'git add -- .env'
  check "$(denied)" "deny"
  hook 'git add -- -weird.env'
  check "$(denied)" "allow"
  mv -- -weird.env x.pem
  hook 'git add -- x.pem'
  check "$(denied)" "deny"
}

guard_env_example_allowed() {
  echo A= >.env.example
  hook 'git add .env.example'
  check "$(denied)" "allow"
}

guard_staged_secret_blocks_commit() {
  echo k >id_rsa
  git add id_rsa
  hook 'git commit -m "chore: keys"'
  check "$(denied)" "deny"
}

guard_sensitive_override_interactive() {
  echo k >.env
  hook 'CCMAGIC_ALLOW_SENSITIVE=1 git add .env'
  check "$(denied)" "allow"
}

guard_sensitive_override_ignored_autonomously() {
  echo k >.env
  hook 'CCMAGIC_ALLOW_SENSITIVE=1 git add .env' ccmagic:auto-push
  check "$(denied)" "deny"
}

guard_commit_preferences_always_include() {
  mkdir -p context
  printf '# Commit Preferences\n\n## Always Include\n- config/dev.key\n\n## Always Exclude\n- .env\n' >context/commit-preferences.md
  mkdir -p config
  echo k >config/dev.key
  hook 'git add config/dev.key' ccmagic:auto-push
  check "$(denied)" "allow"
}

guard_commit_all_flag_sees_modified_tracked() {
  echo a >creds.secret
  git add creds.secret
  CCMAGIC_ALLOW_SENSITIVE=1 git -c user.email=t@t -c user.name=t commit -q -m "chore: seed"
  echo b >creds.secret
  hook 'git commit -am "fix: update"'
  check "$(denied)" "deny"
}

# ---- pre-tool-use-guard: commit format -------------------------------------

guard_bad_subject_denied_autonomously() {
  hook 'git commit -m "Added the thing"' ccmagic:auto-push
  check "$(denied)" "deny"
  [[ $(jq -r .hookSpecificOutput.permissionDecisionReason <<<"$OUT") == *"Added the thing"* ]]
}

guard_bad_subject_allowed_interactively() {
  hook 'git commit -m "Added the thing"'
  check "$(denied)" "allow"
}

guard_good_heredoc_subject_allowed_autonomously() {
  hook "$(printf 'git commit -F - <<%sEOF%s\nfeat(api): ENG-12 add endpoint\n\nBody.\nEOF' "'" "'")" ccmagic:auto-push
  check "$(denied)" "allow"
}

guard_merge_subject_exempt() {
  hook 'git commit -m "Merge branch main into feature/x"' ccmagic:auto-feedback
  check "$(denied)" "allow"
}

# ---- post-tool-use-commit ----------------------------------------------------

run_post_hook() {
  OUT=$(jq -n --arg c "$1" '{tool_input: {command: $c}}' | "${HOOK_BASH:-bash}" "$HOOKS/post-tool-use-commit.sh" 2>"$T/stderr") && RC=0 || RC=$?
}

post_warns_on_bad_subject_in_chain() {
  run_post_hook 'git add -A && git commit -m "updated stuff"'
  check "$RC" "0"
  [[ $OUT == *"WARNING"*"updated stuff"* ]]
}

post_warns_with_env_prefix() {
  run_post_hook 'GIT_AUTHOR_DATE=now git commit -m "stuff"'
  [[ $OUT == *"WARNING"* ]]
}

post_quiet_on_good_subject() {
  run_post_hook "git commit -m 'fix(cart): #42 round totals'"
  check "$OUT,$RC" ",0"
}

# ---- subagent-stop-handshake -------------------------------------------------

run_stop_hook() {
  OUT=$(jq -n --arg m "$1" --arg a "$2" --argjson active "${3:-false}" \
    '{hook_event_name: "SubagentStop", agent_type: $a, last_assistant_message: $m, stop_hook_active: $active}' |
    ${HOOK_BASH:-bash} "$HOOKS/subagent-stop-handshake.sh" 2>"$T/stderr") && RC=0 || RC=$?
}
blocked() { [ "$(outjson | jq -r '.decision // "allow"')" = block ] && echo block || echo allow; }

stop_valid_handshake_passes() {
  run_stop_hook $'Pushed 2 commits.\n\n```\nstatus: done\nreason: pushed 2 commits\nfollow_ups: []\n```' ccmagic:auto-push
  check "$(blocked)" "allow"
}

stop_review_verdict_values() {
  run_stop_hook $'# Ticket-Grounded Review: ENG-1\n...\nstatus: fixable-findings\nreason: 1 CRITICAL\nfollow_ups:\n  - ENG-9\n' ccmagic:auto-review
  check "$(blocked)" "allow"
}

# Task 8 review fixes: the visual step routes runner-failed, the work step
# knows a visual fix pass and the harness item, and head drift matches test
# and doc paths by segment and suffix, not by substring.
# shellcheck disable=SC2016 # literal backticks in the markdown being matched
skills_visual_fix_round_wired() {
  local missing=''
  grep -qF '`runner-failed`' "$ROOT/agents/auto-visual.md" || missing+=" agent-runner-failed"
  grep -qF '{status: runner-failed, tail}' "$ROOT/bin/ccm-harness" || missing+=" header-runner-failed"
  grep -qF '(`fix_source: visual`), Read the screenshot' "$ROOT/skills/work-ticket/SKILL.md" || missing+=" work-ticket"
  grep -qF '(`fix_source: visual`), Read the screenshot' "$ROOT/agents/auto-work.md" || missing+=" auto-work"
  grep -qF 'one item `harness: {reason}`' "$ROOT/skills/auto-ticket/SKILL.md" || missing+=" step-2b-harness-id"
  grep -qF 'one item `harness: {reason}`' "$ROOT/skills/auto-ticket/autonomous-contract.md" || missing+=" contract-harness-id"
  grep -qF 'a segment `test`, `tests`, `__tests__`, or `spec`' "$ROOT/skills/auto-ticket/SKILL.md" || missing+=" head-drift-segments"
  grep -qF 'a path containing `test` or `spec`' "$ROOT/skills/auto-ticket/SKILL.md" && missing+=" head-drift-substring"
  check "${missing# }" ""
}

# Final review fixes: a missing visual report never parks (the orchestrator
# waits once, then takes the harness down with the bare-name fallback), seed and shoot
# carry a long Bash timeout, head drift needs harness: ran, the agent routes
# every harness status, and visual fix passes do not use the review budget.
# shellcheck disable=SC2016 # literal backticks and ${...} in the markdown being matched
skills_visual_final_review_fixes() {
  local missing='' f="$ROOT/skills/auto-ticket/SKILL.md" c="$ROOT/skills/auto-ticket/autonomous-contract.md" a="$ROOT/agents/auto-visual.md"
  grep -qF 'treat it as `harness: could-not-start: visual step returned no report`, then take the harness down yourself' "$f" || missing+=" no-report-step-2b"
  grep -qF 'run `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-harness" up {TICKET-ID} --wait 60` once' "$f" || missing+=" no-report-wait-first"
  grep -qF 'then `"${CLAUDE_PLUGIN_ROOT}/bin/ccm-harness" down {TICKET-ID}`, each as its own Bash call, falling back to the bare name `ccm-harness` only when the path form is not found or is denied' "$f" || missing+=" no-report-bare-fallback"
  grep -qF 'A report missing `harness:` or `visual_results:` is a missing handshake' "$f" && missing+=" no-report-still-parks"
  grep -qF 'visual step returns no report' "$f" || missing+=" no-report-error-row"
  grep -qF 'is the one exception to the missing-handshake rule below' "$c" || missing+=" no-report-contract"
  [ "$(grep -cF 'with `timeout: 600000` on the Bash call' "$a")" = 2 ] || missing+=" seed-shoot-timeout"
  grep -qF 'seed timed out' "$a" && grep -qF 'shoot timed out' "$a" || missing+=" timed-out-routing"
  grep -qF 'seed not-up' "$a" && grep -qF 'shoot error: {error}' "$a" && grep -qF 'do_up produced no result' "$a" || missing+=" status-routing"
  grep -qF 'harness check {status} {rule}` and go to step 7' "$a" || missing+=" check-to-step-7"
  grep -qF 'harness could not start: check {status}' "$f" || missing+=" step-2b-check-other"
  grep -qF "Only when the visual step's last report was \`harness: ran\`" "$f" || missing+=" head-drift-ran"
  grep -qF 'do not count against `max_review_fix_passes`' "$f" || missing+=" budget-step-2b"
  grep -qF 'Visual fix passes (Step 2b) do not count against it' "$c" || missing+=" budget-contract"
  check "${missing# }" ""
}

# The SubagentStop hook checks the visual step's handshake like the other
# done | needs-human steps.
guard_stop_hook_checks_auto_visual() {
  run_stop_hook $'status: clean\nreason: ok\nfollow_ups: []' ccmagic:auto-visual
  check "$(blocked)" "block"
  run_stop_hook $'harness: ran\njudged_head: abc\nvisual_results:\n- V1: met | ok | x.png\nevidence: pushed\n\nstatus: done\nreason: 1 of 1 met\nfollow_ups: []' ccmagic:auto-visual
  check "$(blocked)" "allow"
}

stop_review_head_line_passes() {
  run_stop_hook $'# Ticket-Grounded Review: ENG-1\n...\n```\nstatus: clean\nhead: 0123456789abcdef0123456789abcdef01234567\nreason: no findings\nfollow_ups: []\n```' ccmagic:auto-review
  check "$(blocked)" "allow"
}

stop_missing_handshake_blocked() {
  run_stop_hook 'All done, the PR is merged.' ccmagic:auto-finish
  check "$(blocked)" "block"
  [[ $(jq -r .reason <<<"$OUT") == *"status: done | needs-human"* ]]
}

stop_wrong_status_for_agent_blocked() {
  run_stop_hook $'status: clean\nreason: ok\nfollow_ups: []' ccmagic:auto-push
  check "$(blocked)" "block"
}

stop_trailing_text_blocked() {
  run_stop_hook $'status: done\nreason: ok\nfollow_ups: []\n\nLet me know if you need anything else.' ccmagic:auto-work
  check "$(blocked)" "block"
}

stop_indented_prose_after_handshake_blocked() {
  run_stop_hook $'status: done\nreason: ok\nfollow_ups: []\n  Anything else I can help with?' ccmagic:auto-work
  check "$(blocked)" "block"
}

stop_missing_follow_ups_blocked() {
  run_stop_hook $'status: needs-human\nreason: tie between reviewers' ccmagic:auto-feedback
  check "$(blocked)" "block"
}

stop_requested_state_after_follow_ups_passes() {
  run_stop_hook $'PR opened.\n\nstatus: done\nreason: https://github.com/acme/app/pull/7\nfollow_ups: []\nrequested_state: In Review' ccmagic:auto-work
  check "$(blocked)" "allow"
}

# A report written as a pseudo tool call (seen in the first auto-ticket field
# run) is sent back, and the reason tells the agent how to hand back properly.
stop_handback_tag_as_text_blocked() {
  run_stop_hook $'status: done\nreason: pushed 1 commit\nfollow_ups: []\n\n<SubagentHandback>\nmessage: Push complete.\n</SubagentHandback>' ccmagic:auto-push
  check "$(blocked)" "block"
  [[ $(jq -r .reason <<<"$OUT") == *"SubagentHandback tool, its message must be your full report ending with this block"* ]]
}

# A fix pass reports fenced sections before its handshake (contract §3).
stop_fix_pass_sections_before_handshake_pass() {
  run_stop_hook $'Applied both.\n\napplied_findings:\n~~~\n- F1 path traversal: src/a.ts; invariant test: test/a.test.ts\n~~~\ncommit_notes:\n~~~\n- test/a.test.ts: corpus sampled to 500 inputs\n~~~\n\nstatus: done\nreason: fix pass 1 (review): applied 1 items\nfollow_ups: []' ccmagic:auto-work
  check "$(blocked)" "allow"
}

# The send-back must not lead a fix pass to drop applied_findings: when it restates.
stop_send_back_asks_for_full_report() {
  run_stop_hook $'applied_findings:\n~~~\n- F1: src/a.ts\n~~~\nstatus: done\nreason: fix pass 1 (review): applied 1 items\nfollow_ups: []\nDone.' ccmagic:auto-work
  check "$(blocked)" "block"
  [[ $(jq -r .reason <<<"$OUT") == *"Restate your full final report, including any sections that came before the handshake"* ]]
}

stop_second_attempt_released() {
  run_stop_hook 'still no handshake' ccmagic:auto-finish true
  check "$(blocked)" "allow"
}

stop_other_agents_ignored() {
  run_stop_hook 'no handshake here' Explore
  check "$(blocked)" "allow"
}

# ---- subagent-stop-orchestrator (RV-80) ----------------------------------------

# orch_transcript FILE SKILL_DIR TOOL_USE_JSON...: write a forked-skill
# transcript in the shape Claude Code 2.1.286 writes (checked with a live
# SubagentStop probe): a first user message holding the skill text, then one
# assistant entry per tool call. A non-JSON line checks that it is skipped.
orch_transcript() {
  local f=$1 dir=$2 tu
  shift 2
  jq -cn --arg d "$dir" '{type: "user", isSidechain: true, message: {role: "user",
    content: ("Base directory for this skill: " + $d + "\n\n# /auto-ticket \u2014 Autonomous Ticket Driver\n\nDrives one ticket...\n\nARGUMENTS: RS-105")}}' >"$f"
  echo 'not json' >>"$f"
  jq -cn '{type: "attachment"}' >>"$f"
  for tu in "$@"; do
    jq -cn --argjson t "$tu" '{type: "assistant", message: {role: "assistant", content: [{type: "thinking", thinking: ""}, ({type: "tool_use", id: "x"} + $t)]}}' >>"$f"
  done
}

# run_orch_hook MESSAGE TRANSCRIPT [AGENT_TYPE] [ACTIVE]
run_orch_hook() {
  OUT=$(jq -n --arg m "$1" --arg p "$2" --arg a "${3:-general-purpose}" --argjson active "${4:-false}" \
    '{hook_event_name: "SubagentStop", agent_id: "a1", agent_type: $a, agent_transcript_path: $p, last_assistant_message: $m, stop_hook_active: $active}' |
    ${HOOK_BASH:-bash} "$HOOKS/subagent-stop-orchestrator.sh" 2>"$T/stderr") && RC=0 || RC=$?
}

ORCH_DIR=/home/u/.claude/plugins/cache/ccmagic/ccmagic/3.15.0/skills/auto-ticket
ORCH_EDIT='{"name": "Edit", "input": {"file_path": "/w/src/version.ts", "old_string": "a", "new_string": "b"}}'
ORCH_PUSH='{"name": "Bash", "input": {"command": "git push -u origin HEAD"}}'
ORCH_PR='{"name": "Bash", "input": {"command": "gh pr create --title \"fix: x\" --body y"}}'
ORCH_STEP='{"name": "Agent", "input": {"subagent_type": "ccmagic:auto-work", "prompt": "grounding"}}'
ORCH_READS='{"name": "Bash", "input": {"command": "git status && git log -1 && gh pr view --json number"}}'
RS105_END='I did not run the full auto-ticket cycle. There was no separate review, PR-feedback, validate or finish pass, and no run summary.'

# The RS-105 run: it read the handoff file, edited, pushed, opened the PR,
# and ended with no summary.
stop_orchestrator_doing_the_work_sent_back() {
  orch_transcript "$T/t.jsonl" "$ORCH_DIR" '{"name": "Read", "input": {"file_path": "/w/.ccmagic-ticket.md"}}' "$ORCH_EDIT" "$ORCH_PUSH" "$ORCH_PR"
  run_orch_hook "$RS105_END" "$T/t.jsonl"
  check "$RC,$(blocked)" "0,block"
  local r
  r=$(jq -r .reason <<<"$OUT")
  [[ $r == *"Continue from Step 0"* && $r == *"ccm-base-sync sync --push"* && $r == *"Step 0b"* && $r == *"Do not redo"* && $r == *"Edit"* && $r == *"gh pr create"* && $r == *"without running any step agent"* ]]
  [[ $r != *"Route-and-stop"* ]]
}

# An orchestrator that merged the PR itself is not sent to rerun the steps:
# it is told to park with a run record saying the steps were skipped.
stop_orchestrator_that_merged_told_to_park() {
  orch_transcript "$T/t.jsonl" "$ORCH_DIR" "$ORCH_EDIT" "$ORCH_PUSH" "$ORCH_PR" \
    '{"name": "Bash", "input": {"command": "gh pr merge 7 --squash --delete-branch"}}'
  run_orch_hook 'Merged PR #7.' "$T/t.jsonl"
  check "$RC,$(blocked)" "0,block"
  local r
  r=$(jq -r .reason <<<"$OUT")
  [[ $r == *"already merged, so do not rerun any step"* && $r == *"Route-and-stop now"* && $r == *"stage finish-ticket, skipping its step 1"* && $r == *"gh pr merge 7"* ]]
  [[ $r != *"Continue from Step 0"* ]]
}

# Older skill versions ran the step agents and also edited between them. Such
# a run got far enough that a restart from Step 0 would undo its ending, so
# any step-agent call lets it go (the mcp ending carries no marker).
stop_orchestrator_with_step_agents_and_edits_passes() {
  orch_transcript "$T/t.jsonl" "$ORCH_DIR" "$ORCH_STEP" "$ORCH_EDIT" \
    '{"name": "Bash", "input": {"command": "git commit --amend --no-edit && git push --force-with-lease"}}' \
    '{"name": "Task", "input": {"subagent_type": "ccmagic:auto-finish", "prompt": "grounding"}}'
  run_orch_hook 'RS-1 merged. PR #7.' "$T/t.jsonl"
  check "$RC,$OUT" "0,"
}

# A parked note posted through a heredoc whose body mentions git push is a
# comment, not a push; only the command before any heredoc is read.
stop_orchestrator_heredoc_body_ignored() {
  orch_transcript "$T/t.jsonl" "$ORCH_DIR" \
    '{"name": "Bash", "input": {"command": "gh pr comment 7 --body-file - <<'"'"'CCM_SUMMARY_EOF'"'"'\nParked: git push rejected; gh pr create failed\nCCM_SUMMARY_EOF"}}' \
    '{"name": "Bash", "input": {"command": "gh issue comment 42 --body \"the git push was rejected\""}}'
  run_orch_hook 'RS-1 parked: validate failed.' "$T/t.jsonl"
  check "$RC,$OUT" "0,"
}

# One Bash call can run several commands on separate lines; each line counts.
stop_orchestrator_multi_line_command_sent_back() {
  orch_transcript "$T/t.jsonl" "$ORCH_DIR" \
    '{"name": "Bash", "input": {"command": "git add src/version.ts\ngit commit -m \"fix: x\"\ngit push -u origin HEAD"}}'
  run_orch_hook "$RS105_END" "$T/t.jsonl"
  check "$RC,$(blocked)" "0,block"
  [[ $(jq -r .reason <<<"$OUT") == *"Bash: git commit"* ]]
}

# A multi-line call whose heredoc body has git lines: only the lines before
# the heredoc are read.
stop_orchestrator_multi_line_heredoc_body_ignored() {
  orch_transcript "$T/t.jsonl" "$ORCH_DIR" \
    '{"name": "Bash", "input": {"command": "gh pr view 7 --json headRefOid\ngh pr comment 7 --body-file - <<'"'"'CCM_COMMENT_EOF'"'"'\nParked.\ngit push -u origin HEAD\ngh pr create --fill\nCCM_COMMENT_EOF"}}'
  run_orch_hook 'RS-1 parked.' "$T/t.jsonl"
  check "$RC,$OUT" "0,"
}

stop_orchestrator_with_final_block_passes() {
  orch_transcript "$T/t.jsonl" "$ORCH_DIR" "$ORCH_EDIT"
  run_orch_hook $'Summary\n\n=== FINAL MESSAGE TO RELAY (reproduce verbatim) ===\nparked\n=== END FINAL MESSAGE ===' "$T/t.jsonl"
  check "$RC,$(blocked)" "0,allow"
}

stop_orchestrator_with_run_summary_passes() {
  orch_transcript "$T/t.jsonl" "$ORCH_DIR" "$ORCH_EDIT"
  run_orch_hook $'## \xf0\x9f\x85\xbf\xef\xb8\x8f Autonomous run summary for RS-1 (parked for a human)\n...' "$T/t.jsonl"
  check "$RC,$(blocked)" "0,allow"
}

stop_orchestrator_second_attempt_released() {
  orch_transcript "$T/t.jsonl" "$ORCH_DIR" "$ORCH_EDIT"
  run_orch_hook "$RS105_END" "$T/t.jsonl" general-purpose true
  check "$RC,$OUT" "0,"
}

# A legitimate run makes no Edit, Write, commit, push, or PR call of its own,
# so an mcp-transport ending or a setup error with no block still passes.
stop_orchestrator_that_delegated_passes() {
  orch_transcript "$T/t.jsonl" "$ORCH_DIR" "$ORCH_READS" "$ORCH_STEP"
  run_orch_hook 'RS-1 merged. PR #7.' "$T/t.jsonl"
  check "$RC,$OUT" "0,"
}

stop_orchestrator_setup_error_passes() {
  orch_transcript "$T/t.jsonl" "$ORCH_DIR" '{"name": "Bash", "input": {"command": "ccm-context"}}'
  run_orch_hook 'No ticket id: pass one as /ccmagic:auto-ticket {TICKET-ID}.' "$T/t.jsonl"
  check "$RC,$OUT" "0,"
}

# Any other general-purpose subagent, including one that edits and pushes,
# and a skill with the same header outside a skills/auto-ticket directory.
stop_orchestrator_other_general_purpose_ignored() {
  jq -cn '{type: "user", message: {role: "user", content: "Fix the typo in README and push."}}' >"$T/t.jsonl"
  jq -cn --argjson t "$ORCH_EDIT" '{type: "assistant", message: {content: [({type: "tool_use"} + $t)]}}' >>"$T/t.jsonl"
  run_orch_hook 'Fixed.' "$T/t.jsonl"
  check "$RC,$OUT" "0,"
  orch_transcript "$T/t2.jsonl" /home/u/skills/other-skill "$ORCH_EDIT"
  run_orch_hook 'Fixed.' "$T/t2.jsonl"
  check "$RC,$OUT" "0,"
}

stop_orchestrator_other_agent_types_ignored() {
  orch_transcript "$T/t.jsonl" "$ORCH_DIR" "$ORCH_EDIT"
  run_orch_hook "$RS105_END" "$T/t.jsonl" ccmagic:auto-work
  check "$RC,$OUT" "0,"
  run_orch_hook "$RS105_END" "$T/t.jsonl" Explore
  check "$RC,$OUT" "0,"
}

stop_orchestrator_malformed_input_passes() {
  OUT=$(printf 'not json at all' | ${HOOK_BASH:-bash} "$HOOKS/subagent-stop-orchestrator.sh" 2>"$T/stderr") && RC=0 || RC=$?
  check "$RC,$OUT" "0,"
  run_orch_hook "$RS105_END" "$T/missing.jsonl"
  check "$RC,$OUT" "0,"
  printf '{"type": "user", "message": {"content": [1, 2' >"$T/bad.jsonl"
  run_orch_hook "$RS105_END" "$T/bad.jsonl"
  check "$RC,$OUT" "0,"
  OUT=$(printf '{"agent_type": "general-purpose"}' | ${HOOK_BASH:-bash} "$HOOKS/subagent-stop-orchestrator.sh" 2>"$T/stderr") && RC=0 || RC=$?
  check "$RC,$OUT" "0,"
}

# The skill text carries the guard, and hooks.json registers the hook.
skills_auto_ticket_orchestrator_guard() {
  local s f=$ROOT/skills/auto-ticket/SKILL.md missing=
  # shellcheck disable=SC2016 # literal backticks and ${...} from the skill text
  for s in 'You are the orchestrator, never the implementer.' 'Your first tool call is `Read` of `${CLAUDE_SKILL_DIR}/autonomous-contract.md`, then the `ccm-base-sync` call and the `ccm-context` call, then Step 0.' 'A trivial or one-line ticket changes nothing' 'or run `git commit`, `git push`, or `gh pr create` yourself, stop and go to Step 0'; do
    grep -qF "$s" "$f" || missing+=" [$s]"
  done
  # The guard sits before the lifecycle overview.
  [ "$(grep -nF 'never the implementer' "$f" | cut -d: -f1)" -lt "$(grep -n '^Drives one ticket' "$f" | cut -d: -f1)" ] || missing+=" [order]"
  jq -e '.hooks.SubagentStop[].hooks[] | select(.command | contains("subagent-stop-orchestrator.sh"))' "$ROOT/hooks/hooks.json" >/dev/null || missing+=" [hooks.json]"
  check "${missing# }" ""
}

# ---- ccm-post-review -----------------------------------------------------------

# run_post_review REPORT [ARGS...]: feed REPORT on stdin to ccm-post-review.
run_post_review() {
  local report=$1
  shift
  OUT=$(printf '%s' "$report" | "$BIN/ccm-post-review" "$@" 2>"$T/stderr") && RC=0 || RC=$?
}
comments_posted() { awk '/^pr comment/ { n++ } END { print n + 0 }' "$GH_FIXTURES/calls.log" 2>/dev/null || echo 0; }
problems() { jq -r '.problems | join("; ")' <<<"$OUT"; }

REVIEW_BODY=$'# Ticket-Grounded Review: ENG-1\n\n## Ticket\n- **ENG-1**: "Add search"\n\n---\n\nNo findings.\n\n'

postreview_valid_report_posts() {
  fx pr-comment 'https://github.com/acme/app/pull/7#issuecomment-99'
  local head report
  head=$(git rev-parse HEAD)
  report=$REVIEW_BODY$'```\nstatus: clean\nhead: '"$head"$'\nreason: no findings\nfollow_ups: []\n```\n'
  run_post_review "$report" 7
  check "$RC,$(jqval .posted),$(jqval .url)" "0,true,https://github.com/acme/app/pull/7#issuecomment-99"
  check "$(jqval .ticket_id),$(jqval .status),$(jqval .head)" "ENG-1,clean,$head"
  check "$(grep '^pr comment' "$GH_FIXTURES/calls.log")" "pr comment 7 --body-file -"
  check "$(cat "$GH_FIXTURES/pr-comment.stdin")" "$(printf '%s' "$report")"
}

postreview_current_branch_and_list_follow_ups() {
  fx pr-comment 'https://github.com/acme/app/pull/7#issuecomment-100'
  run_post_review $'# Ticket-Grounded Review: #42\n\nfindings\n\n```text\nstatus: fixable-findings\nhead: '"$(git rev-parse HEAD)"$'\nreason: 1 CRITICAL\nfollow_ups:\n  - ENG-9\n```\n\n\n'
  check "$RC,$(jqval .ticket_id),$(jqval .status)" "0,#42,fixable-findings"
  check "$(grep '^pr comment' "$GH_FIXTURES/calls.log")" "pr comment --body-file -"
}

postreview_wrong_first_line_refused() {
  run_post_review $'Here is the review.\n'"$REVIEW_BODY"$'```\nstatus: clean\nreason: ok\nfollow_ups: []\n```\n' 7
  check "$RC,$(jqval .posted),$(comments_posted)" "1,false,0"
  [[ $(problems) == *"first line must be"* ]]
}

postreview_bad_ticket_id_refused() {
  run_post_review $'# Ticket-Grounded Review: {TICKET-ID}\n\n```\nstatus: clean\nreason: ok\nfollow_ups: []\n```\n' 7
  check "$RC,$(comments_posted)" "1,0"
  [[ $(problems) == *"not a ticket key"* ]]
}

postreview_unfenced_handshake_refused() {
  # The drift #40 fixed: the handshake as bare text after a horizontal rule.
  run_post_review "$REVIEW_BODY"$'---\n\nstatus: clean\nreason: ok\nfollow_ups: []\n' 7
  check "$RC,$(comments_posted)" "1,0"
  [[ $(problems) == *"inside a code fence"* ]]
}

postreview_bad_status_refused() {
  run_post_review "$REVIEW_BODY"$'```\nstatus: clean | fixable-findings | needs-human\nreason: ok\nfollow_ups: []\n```\n' 7
  check "$RC,$(comments_posted)" "1,0"
  [[ $(problems) == *"is not one of: clean fixable-findings needs-human"* ]]
  run_post_review "$REVIEW_BODY"$'```\nstatus: done\nreason: ok\nfollow_ups: []\n```\n' 7
  check "$RC,$(comments_posted)" "1,0"
}

postreview_missing_reason_refused() {
  run_post_review "$REVIEW_BODY"$'```\nstatus: clean\nfollow_ups: []\n```\n' 7
  check "$RC,$(comments_posted)" "1,0"
  [[ $(problems) == *"no \`reason:\` line"* ]]
}

postreview_missing_follow_ups_refused() {
  run_post_review "$REVIEW_BODY"$'```\nstatus: needs-human\nreason: tie between reviewers\n```\n' 7
  check "$RC,$(comments_posted)" "1,0"
  [[ $(problems) == *"no \`follow_ups:\` line"* ]]
}

postreview_keys_out_of_order_refused() {
  local head
  head=$(git rev-parse HEAD)
  run_post_review "$REVIEW_BODY"$'```\nstatus: clean\nhead: '"$head"$'\nfollow_ups: []\nreason: ok\n```\n' 7
  check "$RC,$(comments_posted)" "1,0"
  [[ $(problems) == *"in the order"* ]]
  run_post_review "$REVIEW_BODY"$'```\nstatus: clean\nreason: ok\nhead: '"$head"$'\nfollow_ups: []\n```\n' 7
  check "$RC,$(comments_posted)" "1,0"
  [[ $(problems) == *"in the order \`status:\`, \`head:\`, \`reason:\`, \`follow_ups:\`"* ]]
}

# RV-1: the handshake names the commit the review read, so a merge gate can
# bind the verdict to the PR head. The script checks it against the checkout.
postreview_missing_head_refused() {
  local head
  head=$(git rev-parse HEAD)
  run_post_review "$REVIEW_BODY"$'```\nstatus: clean\nreason: ok\nfollow_ups: []\n```\n' 7
  check "$RC,$(comments_posted)" "1,0"
  [[ $(problems) == *"no \`head:\` line"* ]]
  [[ $(problems) == *"head: $head"* ]]
}

postreview_short_head_refused() {
  local head
  head=$(git rev-parse HEAD)
  run_post_review "$REVIEW_BODY"$'```\nstatus: clean\nhead: '"${head:0:12}"$'\nreason: ok\nfollow_ups: []\n```\n' 7
  check "$RC,$(comments_posted)" "1,0"
  [[ $(problems) == *"full 40-character"* ]]
  run_post_review "$REVIEW_BODY"$'```\nstatus: clean\nhead: '"$head"$' (reviewed)\nreason: ok\nfollow_ups: []\n```\n' 7
  check "$RC,$(comments_posted)" "1,0"
  [[ $(problems) == *"full 40-character"* ]]
}

postreview_head_not_checkout_refused() {
  local head other
  head=$(git rev-parse HEAD)
  other=$(printf '%040d' 7)
  run_post_review "$REVIEW_BODY"$'```\nstatus: clean\nhead: '"$other"$'\nreason: ok\nfollow_ups: []\n```\n' 7
  check "$RC,$(comments_posted)" "1,0"
  [[ $(problems) == *"$other"*"$head"* ]]
}

postreview_two_heads_refused() {
  local head
  head=$(git rev-parse HEAD)
  run_post_review "$REVIEW_BODY"$'```\nstatus: clean\nhead: '"$head"$'\nhead: '"$head"$'\nreason: ok\nfollow_ups: []\n```\n' 7
  check "$RC,$(comments_posted)" "1,0"
  [[ $(problems) == *"more than one \`head:\` line"* ]]
}

# A gate reads `head:` only at the start of a line; indented, it is ignored.
postreview_indented_head_refused() {
  run_post_review "$REVIEW_BODY"$'```\nstatus: clean\n  head: '"$(git rev-parse HEAD)"$'\nreason: ok\nfollow_ups: []\n```\n' 7
  check "$RC,$(comments_posted)" "1,0"
  [[ $(problems) == *"at the start of its line"* ]]
}

postreview_no_checkout_head_fails() {
  cd "$T"
  run_post_review "$REVIEW_BODY"$'```\nstatus: clean\nhead: 0123456789abcdef0123456789abcdef01234567\nreason: ok\nfollow_ups: []\n```\n' 7
  check "$RC,$(jqval .posted),$(comments_posted)" "3,false,0"
  [[ $(jqval .error) == *"git rev-parse HEAD"* ]]
}

postreview_uppercase_head_posts() {
  fx pr-comment 'https://github.com/acme/app/pull/7#issuecomment-101'
  local head
  head=$(git rev-parse HEAD)
  run_post_review "$REVIEW_BODY"$'```\nstatus: clean\nhead: '"$(tr 'a-f' 'A-F' <<<"$head")"$'\nreason: ok\nfollow_ups: []\n```\n' 7
  check "$RC,$(jqval .head)" "0,$head"
}

postreview_text_after_fence_refused() {
  run_post_review "$REVIEW_BODY"$'```\nstatus: clean\nreason: ok\nfollow_ups: []\n```\n\nLet me know if you need anything else.\n' 7
  check "$RC,$(comments_posted)" "1,0"
  [[ $(problems) == *"nothing after the closing fence"* ]]
}

postreview_text_after_handshake_inside_fence_refused() {
  run_post_review "$REVIEW_BODY"$'```\nstatus: clean\nreason: ok\nfollow_ups: []\nall good\n```\n' 7
  check "$RC,$(comments_posted)" "1,0"
  [[ $(problems) == *"text after the handshake"* ]]
}

postreview_reports_every_problem() {
  run_post_review $'Review:\nstatus: clean\n' 7
  check "$RC,$(jq '.problems | length' <<<"$OUT")" "1,2"
}

postreview_gh_failure() {
  fx_err pr-comment 'no pull requests found for branch "feature/x"' 1
  run_post_review "$REVIEW_BODY"$'```\nstatus: clean\nhead: '"$(git rev-parse HEAD)"$'\nreason: ok\nfollow_ups: []\n```\n'
  check "$RC,$(jqval .posted),$(comments_posted)" "3,false,1"
  [[ $(jqval .error) == *"no pull requests found"* ]]
}

postreview_usage_error() {
  run_post_review "$REVIEW_BODY" 7 8
  check "$RC" "4"
}

# ---- ccm-pr-threads ------------------------------------------------------------

seed_threads() {
  fx graphql '{"data":{"repository":{"pullRequest":{"number":7,"author":{"login":"me"},
    "reviewThreads":{"pageInfo":{"hasNextPage":false},"nodes":[
      {"id":"T1","isResolved":false,"isOutdated":false,"path":"a.ts","line":3,"comments":{"pageInfo":{"hasNextPage":false},"nodes":[
        {"databaseId":100,"author":{"login":"bot"},"body":"fix this","createdAt":"2026-09-01T00:00:00Z","url":"u1"}]}},
      {"id":"T2","isResolved":false,"isOutdated":false,"path":"b.ts","line":9,"comments":{"pageInfo":{"hasNextPage":false},"nodes":[
        {"databaseId":101,"author":{"login":"bot"},"body":"why?","createdAt":"2026-09-01T00:00:00Z","url":"u2"},
        {"databaseId":102,"author":{"login":"me"},"body":"because","createdAt":"2026-09-02T00:00:00Z","url":"u3"}]}},
      {"id":"T3","isResolved":true,"isOutdated":false,"path":"c.ts","line":1,"comments":{"pageInfo":{"hasNextPage":false},"nodes":[
        {"databaseId":150,"author":{"login":"alice"},"body":"nit","createdAt":"2026-09-03T00:00:00Z","url":"u4"}]}},
      {"id":"T4","isResolved":false,"isOutdated":false,"path":"d.ts","line":2,"comments":{"pageInfo":{"hasNextPage":false},"nodes":[
        {"databaseId":160,"author":null,"body":"from a deleted user","createdAt":"2026-09-04T00:00:00Z","url":"u5"}]}}]},
    "reviews":{"pageInfo":{"hasNextPage":false},"nodes":[{"databaseId":9,"author":{"login":"alice"},"state":"COMMENTED","submittedAt":"2026-09-03T00:00:00Z","body":""}]},
    "comments":{"pageInfo":{"hasNextPage":false},"nodes":[]}}}}}'
}

threads_open_counts_unhandled_threads() {
  seed_threads
  run "$BIN/ccm-pr-threads" 7
  # T2 ends with an author reply but no disposition marker, so it stays open.
  check "$(jqval .open_thread_count),$(jqval '[.threads[] | select(.open) | .id] | join(",")')" "3,T1,T2,T4"
  check "$(jqval .max_review_comment_id),$(jqval .new_comment_count),$(jqval .truncated)" "160,4,false"
}

threads_since_id_marks_new() {
  seed_threads
  run "$BIN/ccm-pr-threads" 7 --since-id 120
  check "$(jqval .new_comment_count),$(jqval '[.threads[] | select(.has_new) | .id] | join(",")')" "2,T3,T4"
}

threads_since_id_must_be_numeric() {
  seed_threads
  run "$BIN/ccm-pr-threads" 7 --since-id abc
  check "$RC" "4"
}

# Repo with base -> fix(a.ts) -> other(b.ts), pushed to a bare remote, and a
# PR whose threads end with author replies carrying the given markers.
# Usage: seed_marked_threads MARKER_T1 MARKER_T2
seed_marked_threads() {
  local g=(git -c user.email=t@t -c user.name=t)
  echo 1 >a.ts; echo 1 >b.ts; git add a.ts b.ts; "${g[@]}" commit -qm "feat: base"
  BASE=$(git rev-parse HEAD)
  echo 2 >a.ts; "${g[@]}" commit -qam "fix: a"
  FIX=$(git rev-parse HEAD)
  echo 2 >b.ts; "${g[@]}" commit -qam "fix: b"
  OTHER=$(git rev-parse HEAD)
  git init -q --bare "$T/remote.git"
  git remote add origin "$T/remote.git"
  git push -q -u origin main
  local m1=$1 m2=$2
  fx graphql "$(jq -n --arg base "$BASE" --arg head "$OTHER" --arg m1 "$m1" --arg m2 "$m2" '
    def c(id; who; body): {databaseId: id, author: {login: who}, body: body, createdAt: "2026-09-01T00:00:00Z", url: "u", originalCommit: {oid: $base}};
    def th(id; path; comments): {id: id, isResolved: false, isOutdated: false, path: path, line: 1,
      comments: {pageInfo: {hasNextPage: false}, nodes: comments}};
    {data: {repository: {pullRequest: {number: 7, headRefOid: $head, author: {login: "me"},
      reviewThreads: {pageInfo: {hasNextPage: false}, nodes: [
        th("T1"; "a.ts"; [c(100; "bot"; "bug here"), c(101; "me"; "Done.\n\n" + $m1)]),
        th("T2"; "a.ts"; [c(200; "bot"; "and here"), c(201; "me"; "Reply.\n\n" + $m2)])]},
      reviews: {pageInfo: {hasNextPage: false}, nodes: []},
      comments: {pageInfo: {hasNextPage: false}, nodes: []}}}}}')"
}

threads_unmarked_author_reply_stays_open() {
  seed_marked_threads "will fix" "<!-- ccmagic:disposition=answered -->"
  run "$BIN/ccm-pr-threads" 7
  check "$(jqval '[.threads[] | .open] | join(",")'),$(jqval .open_thread_count)" "true,false,1"
  check "$(jqval '.threads[1].disposition')" "answered"
}

threads_verified_fix_is_handled() {
  seed_marked_threads "PLACEHOLDER" "<!-- ccmagic:disposition=deferred ticket=ENG-4 -->"
  fx graphql "$(sed "s/PLACEHOLDER/<!-- ccmagic:disposition=fixed commit=$FIX -->/" "$GH_FIXTURES/graphql.json")"
  run "$BIN/ccm-pr-threads" 7
  check "$(jqval '.threads[0].fix_verified'),$(jqval '.threads[0].open'),$(jqval .open_thread_count)" "true,false,0"
}

threads_fix_touching_other_file_stays_open() {
  seed_marked_threads "PLACEHOLDER" "<!-- ccmagic:disposition=declined -->"
  fx graphql "$(sed "s/PLACEHOLDER/<!-- ccmagic:disposition=fixed commit=$OTHER -->/" "$GH_FIXTURES/graphql.json")"
  run "$BIN/ccm-pr-threads" 7
  check "$(jqval '.threads[0].fix_verified'),$(jqval '.threads[0].open')" "false,true"
}

threads_fix_older_than_comment_stays_open() {
  seed_marked_threads "PLACEHOLDER" "<!-- ccmagic:disposition=declined -->"
  fx graphql "$(sed "s/PLACEHOLDER/<!-- ccmagic:disposition=fixed commit=$BASE -->/" "$GH_FIXTURES/graphql.json")"
  run "$BIN/ccm-pr-threads" 7
  check "$(jqval '.threads[0].open')" "true"
}

threads_unknown_fix_commit_stays_open() {
  seed_marked_threads "<!-- ccmagic:disposition=fixed commit=deadbeefdeadbeef -->" "<!-- ccmagic:disposition=declined -->"
  run "$BIN/ccm-pr-threads" 7
  check "$(jqval '.threads[0].fix_verified'),$(jqval '.threads[0].open')" "false,true"
}

threads_reviewer_reply_after_marker_reopens() {
  seed_marked_threads "<!-- ccmagic:disposition=declined -->" "<!-- ccmagic:disposition=declined -->"
  fx graphql "$(jq '.data.repository.pullRequest.reviewThreads.nodes[0].comments.nodes += [{databaseId: 102, author: {login: "bot"}, body: "I disagree", createdAt: "2026-09-02T00:00:00Z", url: "u", originalCommit: null}]' "$GH_FIXTURES/graphql.json")"
  run "$BIN/ccm-pr-threads" 7
  check "$(jqval '.threads[0].open'),$(jqval '.threads[0].disposition')" "true,null"
}

reply_fixed_posts_marker_and_resolves() {
  seed_marked_threads "x" "y"
  fx reply '{"id":555}'
  fx graphql-resolve '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}'
  run "$BIN/ccm-pr-reply" 7 101 --disposition fixed --commit "$FIX" --body "Fixed in this commit."
  check "$(jqval .reply_id),$(jqval .thread_id),$(jqval .resolved),$RC" "555,T1,true,0"
  grep -q "comments/100/replies" "$GH_FIXTURES/calls.log"
  grep -q "ccmagic:disposition=fixed commit=$FIX" "$GH_FIXTURES/calls.log"
}

reply_fixed_refuses_unpushed_commit() {
  seed_marked_threads "x" "y"
  echo 3 >a.ts; git -c user.email=t@t -c user.name=t commit -qam "fix: local only"
  run "$BIN/ccm-pr-reply" 7 100 --disposition fixed --commit "$(git rev-parse HEAD)" --body "Fixed."
  check "$RC" "1"
  [[ $(jqval .error) == *"not pushed"* ]]
}

# A sandboxed session (Cyrus) pushes without writing an upstream: `git push -u`
# cannot write .git/config, and its worktrees start with --no-track. The
# remote-tracking ref origin/<branch> is still updated by the push.
# push.default simple keeps @{push} unresolved, as it is with no upstream.
reply_fixed_accepts_origin_branch_without_upstream() {
  seed_marked_threads "x" "y"
  git branch --unset-upstream
  git config push.default simple
  fx reply '{"id":557}'
  fx graphql-resolve '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}'
  run "$BIN/ccm-pr-reply" 7 101 --disposition fixed --commit "$FIX" --body "Fixed."
  check "$(jqval .reply_id),$RC" "557,0"
}

reply_fixed_refuses_unpushed_commit_without_upstream() {
  seed_marked_threads "x" "y"
  git branch --unset-upstream
  git config push.default simple
  echo 3 >a.ts; git -c user.email=t@t -c user.name=t commit -qam "fix: local only"
  run "$BIN/ccm-pr-reply" 7 100 --disposition fixed --commit "$(git rev-parse HEAD)" --body "Fixed."
  check "$RC" "1"
  [[ $(jqval .error) == *"not pushed"*"refs/remotes/origin/main"* ]]
}

# An upstream on another branch (a worktree created tracking origin/main)
# does not hide the push to origin/<branch>.
reply_fixed_accepts_origin_branch_beside_other_upstream() {
  seed_marked_threads "x" "y"
  git checkout -q -b feature/ENG-1-x
  echo 3 >a.ts; git -c user.email=t@t -c user.name=t commit -qam "fix: on the branch"
  git push -q origin feature/ENG-1-x
  git branch -q --set-upstream-to=origin/main
  git config push.default simple
  fx reply '{"id":558}'
  fx graphql-resolve '{"data":{"resolveReviewThread":{"thread":{"isResolved":true}}}}'
  run "$BIN/ccm-pr-reply" 7 101 --disposition fixed --commit "$(git rev-parse HEAD)" --body "Fixed."
  check "$(jqval .reply_id),$RC" "558,0"
}

reply_fixed_refuses_branch_never_pushed() {
  seed_marked_threads "x" "y"
  git checkout -q -b feature/ENG-2-y
  git config push.default simple
  run "$BIN/ccm-pr-reply" 7 100 --disposition fixed --commit "$FIX" --body "Fixed."
  check "$RC" "1"
  [[ $(jqval .error) == *"has no upstream and no origin/feature/ENG-2-y ref"* ]]
}

reply_deferred_needs_ticket() {
  seed_marked_threads "x" "y"
  run "$BIN/ccm-pr-reply" 7 100 --disposition deferred --body "Later."
  check "$RC" "4"
}

reply_declined_does_not_resolve() {
  seed_marked_threads "x" "y"
  fx reply '{"id":556}'
  run "$BIN/ccm-pr-reply" 7 200 --disposition declined --body "Convention says otherwise."
  check "$(jqval .resolved),$RC" "false,0"
  ! grep -q resolveReviewThread "$GH_FIXTURES/calls.log"
}

threads_graphql_error() {
  fx_err graphql 'HTTP 502' 1
  run "$BIN/ccm-pr-threads" 7
  check "$RC" "3"
}

# ---- ccm-validate ----------------------------------------------------------

# seed_pkg SCRIPTS_JSON [EXTRA_JSON]: a package.json with these scripts (and
# EXTRA_JSON's keys, such as dependencies), plus npm, pnpm, and yarn stubs on
# PATH that log the call to $T/pm.log and run the script, so the tests don't
# depend on Node being installed. `ci` and `install` are installs: they exit
# with the code in $T/install-rc (default 0) and, on 0, create node_modules
# with a directory for each name under dependencies and devDependencies.
seed_pkg() {
  jq -n --argjson s "$1" --argjson e "${2:-{\}}" '{name: "x", scripts: $s} + $e' >package.json
  mkdir -p "$T/bin"
  local pm
  for pm in npm pnpm yarn; do
    seed_pm "$pm"
  done
  export PATH="$T/bin:$PATH"
}

# seed_pm NAME: one package manager stub in $T/bin, as seed_pkg describes.
seed_pm() {
  mkdir -p "$T/bin"
  # shellcheck disable=SC2016 # the stub expands these, not this shell
  printf '#!/bin/sh
echo "%s $*" >>"%s/pm.log"
case $1 in
  ci|install)
    rc=$(cat "%s/install-rc" 2>/dev/null || echo 0)
    [ "$rc" -eq 0 ] && { mkdir -p node_modules; jq -r '\''[.dependencies, .devDependencies] | map(objects | keys[]) | .[]'\'' package.json | while IFS= read -r n; do mkdir -p "node_modules/$n"; done; }
    echo "installing"; exit "$rc" ;;
esac
exec sh -c "$(jq -r --arg s "$2" %s package.json)"
' "$1" "$T" "$T" "'.scripts[\$s]'" >"$T/bin/$1"
  chmod +x "$T/bin/$1"
}

DEPS='{"dependencies":{"left-pad":"1.3.0"}}'

# check_status NAME: print the status of one check from OUT.
check_status() { jq -r --arg n "$1" '.checks[] | select(.name == $n) | .status' <<<"$OUT"; }

validate_pass_and_fail_by_exit_code() {
  seed_pkg '{"lint":"true","test":"false"}'
  run "$BIN/ccm-validate"
  check "$(jqval .status),$RC,$(check_status lint),$(check_status test),$(check_status build)" \
    "fail,1,passed,failed,skipped"
  check "$(jq -r '.checks[] | select(.name == "test") | .command' <<<"$OUT")" "npm run test"
}

validate_failed_lint_is_not_masked_by_later_pass() {
  seed_pkg '{"lint":"echo lint broke; exit 3","test":"true","build":"true"}'
  run "$BIN/ccm-validate"
  check "$(jqval .status),$RC,$(check_status lint),$(check_status build)" "fail,1,failed,passed"
  check "$(jq -r '.checks[] | select(.name == "lint") | .exit_code' <<<"$OUT")" "3"
  [[ $(jq -r '.checks[] | select(.name == "lint") | .tail' <<<"$OUT") == *"lint broke"* ]]
  grep -q "lint broke" "$(jq -r '.checks[] | select(.name == "lint") | .log' <<<"$OUT")"
}

validate_all_pass() {
  seed_pkg '{"lint":"true","test":"true"}'
  run "$BIN/ccm-validate"
  check "$(jqval .status),$RC,$(jq '[.checks[] | select(.status == "passed")] | length' <<<"$OUT")" "pass,0,2"
}

validate_config_beats_detection() {
  seed_pkg '{"lint":"false"}'
  config 'validate_lint: echo from-config'
  run "$BIN/ccm-validate" --only lint
  check "$(jqval .status),$(jqval '.checks[0].command'),$(jqval '.checks[0].source')" \
    "pass,echo from-config,config"
}

validate_none_disables_check() {
  seed_pkg '{"lint":"true","test":"false"}'
  config 'validate_test: none'
  run "$BIN/ccm-validate"
  check "$(jqval .status),$(check_status test)" "pass,skipped"
  check "$(jq -r '.checks[] | select(.name == "test") | .reason' <<<"$OUT")" "disabled in config"
}

validate_pnpm_lockfile_selects_pnpm() {
  seed_pkg '{"lint":"true"}'
  touch pnpm-lock.yaml
  run "$BIN/ccm-validate" --only lint
  check "$(jqval .status),$(jqval '.checks[0].command')" "pass,pnpm run lint"
  check "$(command cat "$T/pm.log")" "pnpm run lint"
}

validate_nothing_to_run() {
  run "$BIN/ccm-validate"
  check "$(jqval .status),$RC,$(jq -r '[.checks[].reason] | unique | join(",")' <<<"$OUT")" \
    "nothing-to-run,2,not configured"
}

validate_timeout_fails_check() {
  if ! command -v timeout >/dev/null && ! command -v gtimeout >/dev/null; then
    echo "  (skipped: no timeout binary)"; return 0
  fi
  config 'validate_test: sleep 5
validate_timeout_seconds: 1'
  run "$BIN/ccm-validate" --only test
  check "$(jqval .status),$RC,$(jqval '.checks[0].status')" "fail,1,failed"
  [[ $(jqval '.checks[0].reason') == "timed out"* ]]
}

validate_only_runs_subset() {
  seed_pkg '{"lint":"false","test":"true"}'
  run "$BIN/ccm-validate" --only test
  check "$(jqval .status),$RC,$(jq -r '[.checks[].name] | join(",")' <<<"$OUT")" "pass,0,test"
  run "$BIN/ccm-validate" --only lint,bogus
  check "$RC" "4"
}

validate_list_does_not_run() {
  seed_pkg '{"lint":"touch ran","test":"true"}'
  run "$BIN/ccm-validate" --list
  check "$(jqval .status),$RC,$(check_status lint),$(check_status format)" "listed,0,planned,skipped"
  [ ! -e ran ]
  rm package.json
  run "$BIN/ccm-validate" --list
  check "$(jqval .status),$RC" "nothing-to-run,2"
}

validate_detects_makefile_and_go() {
  printf 'lint:\n\ttrue\n' >Makefile
  echo 'module x' >go.mod
  run "$BIN/ccm-validate" --list
  # shellcheck disable=SC2016 # the literal command text
  check "$(jq -r '[.checks[] | .command // "-"] | join("|")' <<<"$OUT")" \
    'out=$(gofmt -l .) && printf "%s" "$out" && test -z "$out"|make lint|-|go test ./...|go build ./...'
}

validate_pyproject_needs_tool_config() {
  printf '[project]\nname = "x"\n\n[tool.pytest.ini_options]\n' >pyproject.toml
  run "$BIN/ccm-validate" --list
  check "$(jq -r '[.checks[] | .command // "-"] | join("|")' <<<"$OUT")" '-|-|-|pytest|-'
  touch ruff.toml
  run "$BIN/ccm-validate" --list
  check "$(jq -r '[.checks[] | .command // "-"] | join("|")' <<<"$OUT")" 'ruff format --check|ruff check|-|pytest|-'
}

# seed_wrapper NAME [RC]: an executable ./NAME build wrapper stub that logs its
# arguments to $T/jvm.log and exits RC, so the tests need no Java.
seed_wrapper() {
  printf '#!/bin/sh\necho "%s $*" >>"%s/jvm.log"\nexit %s\n' "$1" "$T" "${2:-0}" >"$1"
  chmod +x "$1"
}

# commands: the resolved command per check, in order, "-" when skipped.
commands() { jq -r '[.checks[] | .command // "-"] | join("|")' <<<"$OUT"; }

validate_gradle_wrapper_used() {
  printf "plugins {\n  id 'java'\n  id 'com.diffplug.spotless' version '6.25.0'\n}\n" >build.gradle
  seed_wrapper gradlew
  run "$BIN/ccm-validate" --list
  check "$(commands)" './gradlew spotlessCheck|-|-|./gradlew test|./gradlew build'
  run "$BIN/ccm-validate" --only test,build
  check "$(jqval .status),$RC" "pass,0"
  check "$(command cat "$T/jvm.log")" $'gradlew test\ngradlew build'
}

validate_gradle_failing_test_fails() {
  echo 'rootProject.name = "x"' >settings.gradle.kts
  seed_wrapper gradlew 1
  run "$BIN/ccm-validate" --only test
  check "$(jqval .status),$RC,$(jqval '.checks[0].command')" "fail,1,./gradlew test"
}

validate_gradle_beats_package_json_for_test_and_build() {
  seed_pkg '{"lint":"true","test":"false","build":"false"}'
  echo 'plugins { java }' >build.gradle.kts
  seed_wrapper gradlew
  run "$BIN/ccm-validate" --list
  check "$(commands)" '-|npm run lint|-|./gradlew test|./gradlew build'
  run "$BIN/ccm-validate"
  check "$(jqval .status),$RC" "pass,0"
  check "$(command cat "$T/pm.log")" "npm run lint"
  check "$(command cat "$T/jvm.log")" $'gradlew test\ngradlew build'
}

validate_maven_detection() {
  echo '<project/>' >pom.xml
  seed_wrapper mvnw
  run "$BIN/ccm-validate" --list
  check "$(commands)" '-|-|-|./mvnw -B test|./mvnw -B verify'
  run "$BIN/ccm-validate"
  check "$(jqval .status),$RC" "pass,0"
  check "$(command cat "$T/jvm.log")" $'mvnw -B test\nmvnw -B verify'
}

validate_jvm_without_wrapper_uses_tool_name() {
  echo 'rootProject.name = "x"' >settings.gradle
  run "$BIN/ccm-validate" --list
  check "$(commands)" '-|-|-|gradle test|gradle build'
  rm settings.gradle
  echo '<project/>' >pom.xml
  run "$BIN/ccm-validate" --list
  check "$(commands)" '-|-|-|mvn -B test|mvn -B verify'
  printf '#!/bin/sh\n' >mvnw
  run "$BIN/ccm-validate" --list
  check "$(commands)" '-|-|-|sh ./mvnw -B test|sh ./mvnw -B verify'
}

# ---- ccm-validate: test rerun and --ci-confirm (RV-166) ---------------------

# fake_runner NAME BODY: a test runner stub in $T/bin that logs its arguments
# to $T/NAME.log, one line per call, then runs BODY with the call number in $n.
fake_runner() {
  mkdir -p "$T/bin"
  # shellcheck disable=SC2016 # the stub expands these, not this shell
  printf '#!/bin/sh\necho "$*" >>"%s/%s.log"\nn=$(wc -l <"%s/%s.log" | tr -d " ")\n%s\n' \
    "$T" "$1" "$T" "$1" "$2" >"$T/bin/$1"
  chmod +x "$T/bin/$1"
}

# test_check JQ: a field of the test check in OUT.
test_check() { jq -c ".checks[] | select(.name == \"test\") | $1" <<<"$OUT"; }

validate_rerun_vitest_failed_files_pass() {
  seed_pkg '{"test":"vitest run"}'
  mkdir -p test node_modules/vitest
  echo '{"version":"3.2.4"}' >node_modules/vitest/package.json
  touch test/a.test.ts test/b.test.ts
  # The first run fails two files (one under a project name, one as a suite
  # error), and its summary counts two; the rerun passes.
  # shellcheck disable=SC2016 # the stub expands $n, not this shell
  fake_runner vitest '[ "$n" -gt 1 ] && exit 0
printf " FAIL  test/a.test.ts > polls > settles\n FAIL  |unit| test/b.test.ts [ test/b.test.ts ]\n Test Files  2 failed | 4 passed (6)\n"; exit 1'
  run "$BIN/ccm-validate" --only test
  check "$(jqval .status),$RC,$(test_check .status),$(test_check .passed_on_rerun),$(test_check .first_exit_code)" \
    "pass,0,\"passed\",true,1"
  check "$(test_check .rerun.mode),$(test_check .rerun.runner),$(test_check .rerun.files)" \
    '"files","vitest",["test/a.test.ts","test/b.test.ts"]'
  check "$(sed -n 2p "$T/vitest.log")" "run --no-file-parallelism --coverage.enabled=false test/a.test.ts test/b.test.ts"
}

validate_rerun_jest_still_failing_keeps_fail() {
  seed_pkg '{"test":"CI=1 jest --ci"}'
  mkdir -p src
  touch src/x.test.js
  fake_runner jest 'printf "FAIL src/x.test.js (1.2 s)\nTest Suites: 1 failed, 3 passed, 4 total\n"; exit 1'
  run "$BIN/ccm-validate" --only test
  check "$(jqval .status),$RC,$(test_check .status),$(test_check .exit_code)" 'fail,1,"failed",1'
  check "$(test_check .rerun.status),$(test_check .rerun.mode),$(test_check .rerun.failed_files)" \
    '"failed","files",["src/x.test.js"]'
  check "$(sed -n 2p "$T/jest.log")" "--ci --runInBand --coverage=false --runTestsByPath src/x.test.js"
  [[ $(test_check .rerun.tail) == *"FAIL src/x.test.js"* ]]
}

# rerun_mode_for OUTPUT: the rerun mode a failing vitest run with OUTPUT gets,
# given test/a.test.ts exists and the rerun passes.
rerun_mode_for() {
  rm -f "$T/vitest.log"
  fake_runner vitest "[ \"\$n\" -gt 1 ] && exit 0
printf '$1'; exit 1"
  run "$BIN/ccm-validate" --only test
  printf '%s,%s' "$(jqval .status)" "$(test_check .rerun.mode)"
}

validate_rerun_files_only_when_they_account_for_every_failure() {
  seed_pkg '{"test":"vitest run"}'
  mkdir -p test
  touch test/a.test.ts
  # A FAIL file outside the repository root is dropped, so the summary's count
  # no longer matches: the whole command reruns.
  check "$(rerun_mode_for ' FAIL  test/a.test.ts > x\n FAIL  test/gone.test.ts > y\n Test Files  2 failed (2)\n')" 'pass,"command"'
  # No summary line at all.
  check "$(rerun_mode_for ' FAIL  test/a.test.ts > x\n')" 'pass,"command"'
  # An unhandled rejection no FAIL line names fails the run every time.
  check "$(rerun_mode_for ' FAIL  test/a.test.ts > x\n Test Files  1 failed (1)\n Errors  1 error\nVitest caught 1 unhandled error during the test run.\n')" 'pass,"command"'
  # A coverage threshold, which the files rerun would turn off.
  check "$(rerun_mode_for ' FAIL  test/a.test.ts > x\n Test Files  1 failed (1)\nERROR: Coverage for lines (50%%) does not meet global threshold (80%%)\n')" 'pass,"command"'
  # Accounted for: the files rerun.
  check "$(rerun_mode_for ' FAIL  test/a.test.ts > x\n Test Files  1 failed | 2 passed (3)\n')" 'pass,"files"'
}

validate_rerun_gets_only_the_time_left_in_a_plain_run() {
  has_timeout_bin || { echo "  (skipped: no timeout binary)"; return 0; }
  # 2s used of a 31s limit leaves 29s, under the 30s minimum: no rerun.
  config "validate_test: echo x >>$T/runs; sleep 2; exit 1
validate_timeout_seconds: 31"
  run "$BIN/ccm-validate" --only test
  check "$(jqval .status),$(test_check .rerun.status),$(wc -l <"$T/runs" | tr -d ' ')" 'fail,"skipped",1'
  [[ $(test_check .rerun.reason) == *"was left after the first run"* ]]
  # With enough left, the rerun's limit is what the first run left.
  rm -f "$T/runs"
  config "validate_test: echo x >>$T/runs; exit 1
validate_timeout_seconds: 60"
  CCM_VALIDATE_RERUN_MIN_SECONDS=5 run "$BIN/ccm-validate" --only test
  check "$(test_check .rerun.status),$(wc -l <"$T/runs" | tr -d ' ')" '"failed",2'
}

validate_rerun_unknown_runner_reruns_whole_command() {
  # A command that is not vitest or jest: the whole command runs again.
  config "validate_test: n=\$(cat $T/count 2>/dev/null || echo 0); echo \$((n + 1)) >$T/count; [ \$n -ge 1 ]"
  run "$BIN/ccm-validate" --only test
  check "$(jqval .status),$(test_check .passed_on_rerun),$(test_check .rerun.mode),$(test_check .rerun.runner),$(test_check .rerun.files)" \
    'pass,true,"command",null,null'
  check "$(command cat "$T/count")" "2"
}

validate_rerun_compound_script_and_no_files_rerun_whole_command() {
  # vitest in a compound script: its arguments could land on another command.
  seed_pkg '{"test":"vitest run && echo done"}'
  mkdir -p test
  touch test/a.test.ts
  fake_runner vitest 'echo " FAIL  test/a.test.ts > x"; exit 1'
  run "$BIN/ccm-validate" --only test
  check "$(jqval .status),$(test_check .rerun.mode),$(test_check .rerun.command)" 'fail,"command","npm run test"'
  # A plain vitest run whose output names no existing file.
  seed_pkg '{"test":"vitest run"}'
  rm -f "$T/vitest.log"
  fake_runner vitest 'echo "Error: config failed to load"; exit 1'
  run "$BIN/ccm-validate" --only test
  check "$(jqval .status),$(test_check .rerun.mode),$(test_check .rerun.failed_files)" 'fail,"command",[]'
  check "$(command cat "$T/vitest.log")" "run
run"
}

validate_rerun_deterministic_failure_fails() {
  seed_pkg '{"lint":"false","test":"echo broke; exit 2"}'
  run "$BIN/ccm-validate"
  check "$(jqval .status),$RC,$(check_status lint),$(test_check .status),$(test_check .rerun.status)" \
    'fail,1,failed,"failed","failed"'
  # Only the test check reruns.
  check "$(jq -c '.checks[] | select(.name == "lint") | .rerun' <<<"$OUT")" "null"
}

validate_rerun_skipped_after_timeout() {
  has_timeout_bin || { echo "  (skipped: no timeout binary)"; return 0; }
  config "validate_test: echo x >>$T/runs; sleep 5
validate_timeout_seconds: 1"
  run "$BIN/ccm-validate" --only test
  check "$(jqval .status),$(test_check .rerun),$(wc -l <"$T/runs" | tr -d ' ')" "fail,null,1"
}

# ci_head_pr [CHECKS_JSON] [RC]: an open PR whose head is HEAD, and its checks.
ci_head_pr() {
  local sha
  sha=$(git rev-parse HEAD)
  fx pr-view "{\"number\":7,\"headRefOid\":\"$sha\",\"baseRefName\":\"main\",\"mergeable\":\"MERGEABLE\"}"
  local green='[{"name":"test","state":"SUCCESS","bucket":"pass"}]'
  fx pr-checks "${1:-$green}" "${2:-}"
}

validate_ci_confirm_green_on_pushed_head() {
  ci_head_pr
  run "$BIN/ccm-validate" --ci-confirm
  check "$(jqval .status),$RC,$(jqval .head),$(jqval .ci.status)" "ci-green,0,$(git rev-parse HEAD),green"
}

validate_ci_confirm_not_green() {
  ci_head_pr '[{"name":"test","state":"FAILURE","bucket":"fail"}]' 1
  run "$BIN/ccm-validate" --ci-confirm
  check "$(jqval .status),$RC" "ci-not-green,1"
  [[ $(jqval .reason) == *"is failed: failing: test"* ]]
  # No CI at all is not a pass.
  fx_err pr-checks 'no checks reported' 1
  fx run-list '[]'
  fx status '{"state":"pending","total_count":0,"statuses":[]}'
  fx_err protection 'gh: Branch not protected (HTTP 404)' 1
  run "$BIN/ccm-validate" --ci-confirm
  check "$(jqval .status),$RC,$(jqval .ci.status)" "ci-not-green,1,no-ci"
}

validate_ci_confirm_advisory_failure_is_not_green() {
  # ccm-ci-status is green with the ci.ignore check set aside, but a failed
  # advisory check may be the test job: not green for --ci-confirm.
  ci_head_pr '[{"name":"test","state":"SUCCESS","bucket":"pass"},{"name":"copilot-pull-request-reviewer","state":"FAILURE","bucket":"fail"}]' 1
  fx policy "$COPILOT_POLICY"
  fx check-runs '{"check_runs":[{"name":"test","app":{"slug":"github-actions"}},{"name":"copilot-pull-request-reviewer","app":{"slug":"github-actions"}}]}'
  run "$BIN/ccm-validate" --ci-confirm
  check "$(jqval .status),$RC,$(jqval .ci.status),$(jqval '.ci.advisory[0].name')" "ci-not-green,1,green,copilot-pull-request-reviewer"
  [[ $(jqval .reason) == *"ci.ignore sets aside failing checks: copilot-pull-request-reviewer"* ]]
}

validate_ci_confirm_all_skipped_is_not_green() {
  ci_head_pr '[{"name":"test","state":"SKIPPED","bucket":"skipping"}]'
  run "$BIN/ccm-validate" --ci-confirm
  check "$(jqval .status),$RC,$(jqval .ci.status)" "ci-not-green,1,green"
  [[ $(jqval .reason) == *"all were skipped"* ]]
}

validate_ci_confirm_pending_asks_to_call_again() {
  config 'ci_poll_interval_seconds: 1'
  git add -A && git -c user.email=t@t -c user.name=t commit -qm config
  ci_head_pr '[{"name":"test","state":"IN_PROGRESS","bucket":"pending"}]' 8
  CCM_VALIDATE_CI_MAX_CALL_SECONDS=0 run "$BIN/ccm-validate" --ci-confirm
  check "$(jqval .status),$RC,$(jqval .call_again)" "ci-pending,6,true"
  [ -f "$(git rev-parse --git-dir)/ccmagic/ci-wait-validate-ci-$(git rev-parse HEAD)" ]
}

validate_ci_confirm_not_applicable_without_pushed_clean_head() {
  # HEAD is not the PR head: not pushed, so CI never ran on it.
  fx pr-view '{"number":7,"headRefOid":"0000000","baseRefName":"main"}'
  run "$BIN/ccm-validate" --ci-confirm
  check "$(jqval .status),$RC" "not-applicable,1"
  [[ $(jqval .reason) == *"has not been pushed"* ]]
  # No pull request.
  fx_err pr-view 'no pull requests found for branch "main"' 1
  run "$BIN/ccm-validate" --ci-confirm
  check "$(jqval .status),$RC" "not-applicable,1"
  # A dirty tree, even with green CI on HEAD: an untracked file outside the
  # sandbox paths, then a tracked change.
  ci_head_pr
  echo change >file.txt
  run "$BIN/ccm-validate" --ci-confirm
  check "$(jqval .status),$RC" "not-applicable,1"
  [[ $(jqval .reason) == *"untracked files outside the sandbox paths (file.txt)"* ]]
  git add file.txt
  run "$BIN/ccm-validate" --ci-confirm
  check "$(jqval .status),$RC" "not-applicable,1"
  [[ $(jqval .reason) == *"uncommitted changes to tracked files"* ]]
  # It takes no other option.
  run "$BIN/ccm-validate" --ci-confirm --only test
  check "$RC" "4"
}

# RV-227: the untracked files a Cyrus sandbox leaves at the repository root
# (mount points for .cargo, .husky, .mvn, .yarn, .devcontainer, and the
# dotfiles), a /dev/null device mount, and files git ignores do not make the
# tree dirty, so green CI on HEAD still stands in for the local failure.
validate_ci_confirm_green_with_only_sandbox_files() {
  echo 'build/' >.gitignore
  git add .gitignore && git -c user.email=t@t -c user.name=t commit -qm ignore
  ci_head_pr
  mkdir -p .cargo .husky/_ .yarn .devcontainer build
  echo x >.cargo/config.toml
  echo x >.husky/_/husky.sh
  echo x >.yarn/install-state.gz
  echo x >.devcontainer/devcontainer.json
  : >.mvn
  : >.gitconfig
  # A device mount over a dotfile outside the list (a FIFO stands in for it):
  # some git versions list it as untracked, others leave it out.
  mkfifo .npmrc
  echo x >build/out.js
  run "$BIN/ccm-validate" --ci-confirm
  check "$(jqval .status),$RC,$(jqval .head)" "ci-green,0,$(git rev-parse HEAD)"
  check "$(jq -c '.sandbox_untracked | map(select(. != ".npmrc")) | sort' <<<"$OUT")" \
    '[".cargo/config.toml",".devcontainer/devcontainer.json",".gitconfig",".husky/_/husky.sh",".mvn",".yarn/install-state.gz"]'
}

# A sandbox name below the root is the repository's own path, and an untracked
# source file beside the sandbox files still makes the tree dirty.
validate_ci_confirm_untracked_source_file_is_not_applicable() {
  ci_head_pr
  mkdir -p .cargo src/.cargo
  echo x >.cargo/config.toml
  echo 'export const a = 1' >src/new.ts
  echo x >src/.cargo/config.toml
  run "$BIN/ccm-validate" --ci-confirm
  check "$(jqval .status),$RC,$(jqval .ci)" "not-applicable,1,null"
  [[ $(jqval .reason) == *"untracked files outside the sandbox paths (src/.cargo/config.toml, src/new.ts)"* ]]
  check "$(jq -c .sandbox_untracked <<<"$OUT")" '[".cargo/config.toml"]'
}

# An untracked nested repository is listed as a directory ending in `/`, which
# is not a regular file: it is source, below the root and at it alike.
validate_ci_confirm_untracked_nested_repo_is_not_applicable() {
  ci_head_pr
  mkdir -p src/vendor/lib .cargo/inner
  git -C src/vendor/lib init -q
  git -C .cargo/inner init -q
  run "$BIN/ccm-validate" --ci-confirm
  check "$(jqval .status),$RC" "not-applicable,1"
  [[ $(jqval .reason) == *"(.cargo/inner/, src/vendor/lib/)"* ]]
}

# Untracked content inside a submodule is a change to the submodule.
validate_ci_confirm_submodule_untracked_content_is_not_applicable() {
  git init -q "$T/subsrc"
  git -C "$T/subsrc" -c user.email=t@t -c user.name=t commit -q --allow-empty -m init
  git -c protocol.file.allow=always submodule -q add "$T/subsrc" sub
  git -c user.email=t@t -c user.name=t commit -qm sub
  ci_head_pr
  run "$BIN/ccm-validate" --ci-confirm
  check "$(jqval .status),$RC" "ci-green,0"
  echo x >sub/new.ts
  run "$BIN/ccm-validate" --ci-confirm
  check "$(jqval .status),$RC" "not-applicable,1"
  [[ $(jqval .reason) == *"uncommitted changes to tracked files"* ]]
}

# A git that cannot list the untracked files is not a clean tree.
validate_ci_confirm_ls_files_failure_is_not_applicable() {
  ci_head_pr
  mkdir -p "$T/gitbin"
  # shellcheck disable=SC2016 # $1 and $@ belong to the generated stub, not this shell.
  printf '#!/bin/sh
[ "$1" = ls-files ] && exit 128
exec %s "$@"
' "$(command -v git)" >"$T/gitbin/git"
  chmod +x "$T/gitbin/git"
  PATH="$T/gitbin:$PATH" run "$BIN/ccm-validate" --ci-confirm
  check "$(jqval .status),$RC" "not-applicable,1"
  [[ $(jqval .reason) == *"git ls-files failed"* ]]
}

# ---- ccm-validate: missing dependencies (RV-86) ----------------------------

validate_installs_missing_deps_with_npm_ci() {
  seed_pkg '{"lint":"true","test":"test -d node_modules"}' "$DEPS"
  echo '{}' >package-lock.json
  run "$BIN/ccm-validate"
  check "$(jqval .status),$RC,$(check_status lint),$(check_status test)" "pass,0,passed,passed"
  check "$(jqval .install.status),$(jqval .install.command),$(jqval .install.tool)" "installed,npm ci,npm"
  check "$(command cat "$T/pm.log")" $'npm ci\nnpm run lint\nnpm run test'
  grep -q installing "$(jqval .install.log)"
  # The next call finds node_modules and installs nothing.
  run "$BIN/ccm-validate" --only lint
  check "$(jqval .status),$(jqval '.install // "none"')" "pass,none"
  check "$(grep -c '^npm ci' "$T/pm.log")" "1"
}

validate_shrinkwrap_uses_npm_ci() {
  seed_pkg '{"lint":"true"}' "$DEPS"
  echo '{}' >npm-shrinkwrap.json
  run "$BIN/ccm-validate" --install
  check "$(jqval .status),$RC,$(jqval .install.command)" "installed,0,npm ci"
  [ -d node_modules ]
}

validate_install_failure_is_environment() {
  seed_pkg '{"lint":"true","test":"true"}' "$DEPS"
  echo '{}' >package-lock.json
  echo 1 >"$T/install-rc"
  run "$BIN/ccm-validate"
  check "$(jqval .status),$RC,$(jqval .install.status)" "environment,5,failed"
  check "$(jqval .install.reason)" "npm ci exited 1"
  [[ $(jqval .install.tail) == *installing* ]]
  # No check ran: each is skipped and says why.
  check "$(command cat "$T/pm.log")" "npm ci"
  check "$(check_status lint),$(jq -r '.checks[] | select(.name == "lint") | .reason' <<<"$OUT")" \
    "skipped,dependencies are not installed"
}

validate_no_lockfile_is_environment() {
  seed_pkg '{"lint":"true"}' '{"devDependencies":{"vitest":"^3.0.0"}}'
  run "$BIN/ccm-validate" --only lint
  check "$(jqval .status),$RC,$(jqval .install.status),$(jqval '.install.command // "none"')" \
    "environment,5,unavailable,none"
  [[ $(jqval .install.reason) == *"no lockfile"* ]]
  [ ! -e "$T/pm.log" ]
}

validate_node_modules_present_installs_nothing() {
  seed_pkg '{"lint":"true"}' "$DEPS"
  echo '{}' >package-lock.json
  mkdir -p node_modules/left-pad
  run "$BIN/ccm-validate"
  check "$(jqval .status),$RC,$(jqval '.install // "none"')" "pass,0,none"
  check "$(command cat "$T/pm.log")" "npm run lint"
  run "$BIN/ccm-validate" --install
  check "$(jqval .status),$RC" "not-needed,0"
}

# RS-193: `npx vitest` in a checkout with nothing installed leaves only
# node_modules/.vite, which is not an install.
validate_partial_node_modules_installs() {
  seed_pkg '{"lint":"true"}' '{"devDependencies":{"vitest":"^5.0.0","@types/node":"^24.0.0"}}'
  echo '{}' >package-lock.json
  mkdir -p node_modules/.vite node_modules/vitest
  run "$BIN/ccm-validate" --list
  check "$(jqval .install.status),$(jqval .install.command)" "planned,npm ci"
  run "$BIN/ccm-validate" --install
  check "$(jqval .status),$RC" "installed,0"
  [ -d node_modules/@types/node ]
  run "$BIN/ccm-validate" --install
  check "$(jqval .status),$RC" "not-needed,0"
}

# Only optional dependencies: a node_modules directory counts as installed.
validate_optional_only_checks_the_directory() {
  seed_pkg '{"lint":"true"}' '{"optionalDependencies":{"fsevents":"^2.0.0"}}'
  echo '{}' >package-lock.json
  run "$BIN/ccm-validate" --list
  check "$(jqval .install.status)" "planned"
  mkdir node_modules
  run "$BIN/ccm-validate" --list
  check "$(jqval '.install // "none"')" "none"
}

validate_no_dependencies_installs_nothing() {
  seed_pkg '{"lint":"true"}'
  run "$BIN/ccm-validate"
  check "$(jqval .status),$RC,$(jqval '.install // "none"')" "pass,0,none"
  check "$(command cat "$T/pm.log")" "npm run lint"
}

validate_yarn_pnp_counts_as_installed() {
  seed_pkg '{"lint":"true"}' "$DEPS"
  touch yarn.lock .pnp.cjs
  run "$BIN/ccm-validate"
  check "$(jqval .status),$(jqval '.install // "none"')" "pass,none"
}

validate_pnpm_lockfile_installs_with_pnpm() {
  seed_pkg '{"lint":"true"}' "$DEPS"
  touch pnpm-lock.yaml
  run "$BIN/ccm-validate"
  check "$(jqval .status),$(jqval .install.command)" "pass,pnpm install --frozen-lockfile"
  check "$(command cat "$T/pm.log")" $'pnpm install --frozen-lockfile\npnpm run lint'
}

validate_missing_lockfile_tool_is_environment() {
  if command -v bun >/dev/null; then
    echo "  (skipped: bun is installed)"; return 0
  fi
  seed_pkg '{"lint":"true"}' "$DEPS"
  touch bun.lock
  run "$BIN/ccm-validate"
  check "$(jqval .status),$RC,$(jqval .install.status),$(jqval .install.tool)" "environment,5,unavailable,bun"
  [[ $(jqval .install.reason) == *"bun is not installed"* ]]
  [ ! -e "$T/pm.log" ]
}

validate_list_plans_install_without_running_it() {
  seed_pkg '{"lint":"true"}' "$DEPS"
  echo '{}' >package-lock.json
  run "$BIN/ccm-validate" --list
  check "$(jqval .status),$RC,$(jqval .install.status),$(jqval .install.command)" "listed,0,planned,npm ci"
  [ ! -e "$T/pm.log" ]
  [ ! -e node_modules ]
}

validate_install_mode_runs_no_checks() {
  seed_pkg '{"lint":"touch ran"}' "$DEPS"
  echo '{}' >package-lock.json
  run "$BIN/ccm-validate" --install
  check "$(jqval .status),$RC,$(jqval .install.status),$(jqval '.checks // "none"')" "installed,0,installed,none"
  [ ! -e ran ]
  echo 1 >"$T/install-rc"
  rm -rf node_modules
  run "$BIN/ccm-validate" --install
  check "$(jqval .status),$RC" "environment,5"
  run "$BIN/ccm-validate" --install --only lint
  check "$RC" "4"
}

validate_install_timeout_is_environment() {
  if ! command -v timeout >/dev/null && ! command -v gtimeout >/dev/null; then
    echo "  (skipped: no timeout binary)"; return 0
  fi
  seed_pkg '{"lint":"true"}' "$DEPS"
  echo '{}' >package-lock.json
  printf '#!/bin/sh\nsleep 5\n' >"$T/bin/npm"
  config 'validate_timeout_seconds: 1'
  run "$BIN/ccm-validate" --install
  check "$(jqval .status),$RC,$(jqval .install.status)" "environment,5,failed"
  [[ $(jqval .install.reason) == "npm ci timed out after 1s" ]]
}

# A Gradle project with a package.json for a few browser tests, no lockfile
# and nothing installed: the checks are Gradle's, so nothing is installed.
validate_gradle_checks_ignore_missing_node_deps() {
  seed_pkg '{"test":"true","build":"true"}' '{"devDependencies":{"vitest":"^3.0.0"}}'
  echo 'plugins { java }' >build.gradle
  seed_wrapper gradlew
  run "$BIN/ccm-validate" --list
  check "$(jqval .status),$(jqval '.install // "none"'),$(commands)" "listed,none,-|-|-|./gradlew test|./gradlew build"
  run "$BIN/ccm-validate"
  check "$(jqval .status),$RC,$(jqval '.install // "none"')" "pass,0,none"
  check "$(command cat "$T/jvm.log")" $'gradlew test\ngradlew build'
  [ ! -e "$T/pm.log" ]
  # --install still installs on request, as before (no lockfile: environment).
  run "$BIN/ccm-validate" --install
  check "$(jqval .status),$RC" "environment,5"
}

# The same project with a check that runs through Node needs the install.
validate_node_check_next_to_gradle_still_needs_install() {
  seed_pkg '{"lint":"true"}' '{"devDependencies":{"vitest":"^3.0.0"}}'
  echo 'plugins { java }' >build.gradle
  seed_wrapper gradlew
  config 'validate_test: npm test'
  run "$BIN/ccm-validate" --only test
  check "$(jqval .status),$RC,$(jqval .install.status)" "environment,5,unavailable"
  run "$BIN/ccm-validate" --only build
  check "$(jqval .status),$RC,$(jqval '.install // "none"')" "pass,0,none"
  # A package.json script check counts too, and so does a command word after &&.
  run "$BIN/ccm-validate" --only lint
  check "$(jqval .status),$RC" "environment,5"
  config 'validate_test: CI=1 FOO=bar sh -c true && pnpm exec vitest'
  run "$BIN/ccm-validate" --only test
  check "$(jqval .status),$RC" "environment,5"
  # A tool name that is not a command word does not count.
  config 'validate_test: echo npm test; ./gradlew test'
  run "$BIN/ccm-validate" --only test
  check "$(jqval .status),$RC,$(jqval '.install // "none"')" "pass,0,none"
  config 'validate_test: none'
  run "$BIN/ccm-validate" --only test
  check "$(jqval .status),$(jqval '.install // "none"')" "nothing-to-run,none"
}

# ---- ccm-validate --start and --wait (long checks) --------------------------

# The state file of the detached run, in the test repo's git dir.
vstate() { jq -r "$1" .git/ccmagic/validate/run.json; }

# vdiag: print the run's state and output, for a failed assertion.
vdiag() {
  sed 's/^/    run.json: /' .git/ccmagic/validate/run.json 2>/dev/null || true
  sed 's/^/    run.out: /' .git/ccmagic/validate/run.out 2>/dev/null || true
  return 1
}

has_timeout_bin() { command -v timeout >/dev/null || command -v gtimeout >/dev/null; }

validate_start_then_wait_passes() {
  config 'validate_lint: "true"
validate_test: echo suite ran
validate_timeout_seconds: 900'
  run "$BIN/ccm-validate" --start
  check "$(jqval .status),$RC,$(jq -c .checks <<<"$OUT"),$(jqval .timeout_seconds)" 'started,0,["lint","test"],900'
  check "$(jqval .limit_s)" "$((3 * 900 + 120))"
  run "$BIN/ccm-validate" --wait 20
  check "$(jqval .status),$RC,$(check_status lint),$(check_status test),$(check_status build)" \
    "pass,0,passed,passed,skipped"
  grep -q "suite ran" "$(jq -r '.checks[] | select(.name == "test") | .log' <<<"$OUT")"
  # The final JSON is the plain run's, and a later --wait prints it again.
  local first=$OUT
  run "$BIN/ccm-validate" --wait 0
  check "$RC,$OUT" "0,$first"
  run "$BIN/ccm-validate"
  check "$(jq -c 'del(.checks[].log, .checks[].duration_s)' <<<"$OUT")" "$(jq -c 'del(.checks[].log, .checks[].duration_s)' <<<"$first")"
}

# A minimal Linux image (the Cyrus container) has no ps: the worker and --wait
# fall back to /proc. A ps stub that fails stands in for a missing ps. Linux only.
validate_start_without_ps() {
  if [ ! -r /proc/self/stat ]; then echo "    skipped: no /proc on this host"; return 0; fi
  config 'validate_test: sleep 2
validate_timeout_seconds: 900'
  mkdir -p "$T/nops"
  printf '#!/bin/sh\nexit 127\n' >"$T/nops/ps"
  chmod +x "$T/nops/ps"
  PATH="$T/nops:$PATH" run "$BIN/ccm-validate" --start
  check "$(jqval .status),$RC" "started,0"
  [ "$(jqval .pid)" != null ]
  PATH="$T/nops:$PATH" run "$BIN/ccm-validate" --wait 1
  check "$(jqval .status),$RC" "running,6"
  PATH="$T/nops:$PATH" run "$BIN/ccm-validate" --wait 20
  check "$(jqval .status),$RC,$(check_status test)" "pass,0,passed"
}

validate_wait_returns_running_then_finishes() {
  config 'validate_test: sleep 3
validate_timeout_seconds: 900'
  run "$BIN/ccm-validate" --start
  check "$RC" "0"
  run "$BIN/ccm-validate" --wait 1
  check "$(jqval .status),$RC,$(jqval .running),$(jq -c .done <<<"$OUT"),$(jq -c .pending <<<"$OUT")" 'running,6,test,[],[]'
  [ "$(jqval .elapsed_s)" -ge 1 ]
  run "$BIN/ccm-validate" --wait 20
  check "$(jqval .status),$RC,$(check_status test)" "pass,0,passed"
}

validate_start_failing_check_fails() {
  config 'validate_lint: echo lint broke; exit 3
validate_test: "true"
validate_timeout_seconds: 900'
  run "$BIN/ccm-validate" --start
  run "$BIN/ccm-validate" --wait 20
  check "$(jqval .status),$RC,$(check_status lint),$(check_status test)" "fail,1,failed,passed"
  check "$(jq -r '.checks[] | select(.name == "lint") | .exit_code' <<<"$OUT")" "3"
  [[ $(jq -r '.checks[] | select(.name == "lint") | .tail' <<<"$OUT") == *"lint broke"* ]]
}

validate_start_check_past_its_timeout_fails() {
  has_timeout_bin || { echo "  (skipped: no timeout binary)"; return 0; }
  config 'validate_test: sleep 5
validate_timeout_seconds: 1'
  run "$BIN/ccm-validate" --start
  run "$BIN/ccm-validate" --wait 20
  check "$(jqval .status),$RC,$(check_status test)" "fail,1,failed"
  [[ $(jqval '.checks[] | select(.name == "test") | .reason') == "timed out"* ]]
}

# A run killed without writing a result is detected by its heartbeat's age,
# not its pid, and failed; the worker's heartbeat loop stops the check it left
# running (in the worker's namespace). The check runs far longer than any step
# here, and the test waits on what it can observe (the check started, its
# process group is gone) instead of on sleeps, so a loaded machine cannot let
# the check finish first.
validate_dead_run_is_reported_failed() {
  config 'validate_lint: "true"
validate_test: touch started && sleep 60 && touch survived
validate_build: "true"
validate_timeout_seconds: 900'
  CCM_VALIDATE_HEARTBEAT_STALE_SECONDS=3 run "$BIN/ccm-validate" --start
  check "$RC" "0"
  local pid cpg i
  pid=$(vstate .pid)
  for i in $(seq 1 60); do
    [ -e started ] && [ "$(vstate .running)" = test ] && [ "$(vstate '.check_pgid // empty')" != "" ] && break
    sleep 0.5
  done
  check "$(vstate .running)" "test" || vdiag
  cpg=$(vstate .check_pgid)
  kill -KILL "$pid"
  CCM_VALIDATE_HEARTBEAT_STALE_SECONDS=3 run "$BIN/ccm-validate" --wait 30
  check "$(jqval .status),$RC,$(check_status lint),$(check_status test),$(check_status build)" \
    "fail,1,passed,failed,skipped" || vdiag
  [[ $(jqval .reason) == *"heartbeat is more than 3s old, so it ended without a result"* ]]
  [[ $(jqval '.checks[] | select(.name == "build") | .reason') == "not run: "* ]]
  check "$(vstate .abandoned)" "true"
  # The heartbeat loop stops the check: its process group goes away, long
  # before the check's 60 seconds are up.
  for i in $(seq 1 40); do kill -0 -- "-$cpg" 2>/dev/null || break; sleep 0.5; done
  check "$(kill -0 -- "-$cpg" 2>/dev/null && echo running || echo stopped)" "stopped" || vdiag
  check "$([ -e survived ] && echo survived || echo not-finished)" "not-finished"
  # The recorded result stands.
  run "$BIN/ccm-validate" --wait 0
  check "$(jqval .status),$RC" "fail,1"
}

# --start --attached prepares the run and launches nothing; --attach RUN runs
# the worker in the foreground of its own invocation (here a background job of
# the test, as a harness background task would), and --wait reads its result
# from the state file.
validate_start_attached_then_wait_passes() {
  config 'validate_lint: "true"
validate_test: sleep 2; echo suite ran
validate_timeout_seconds: 900'
  run "$BIN/ccm-validate" --start --attached
  check "$(jqval .status),$RC,$(jq -c .checks <<<"$OUT"),$(jqval .limit_s)" "prepared,0,[\"lint\",\"test\"],$((3 * 900 + 120))"
  local id
  id=$(jqval .run)
  check "$(vstate .run),$(vstate .attached),$(vstate .heartbeat_at),$(vstate .final),$(vstate .only)" "$id,true,null,null,null"
  "$BIN/ccm-validate" --attach "$id" >"$T/attached.out" 2>"$T/attached.err" &
  local bg=$!
  run "$BIN/ccm-validate" --wait 20
  check "$(jqval .status),$RC,$(check_status lint),$(check_status test)" "pass,0,passed,passed" || vdiag
  local rc=0
  wait "$bg" || rc=$?
  check "$rc,$(jq -r .status "$T/attached.out"),$(vstate .attached)" "0,pass,true"
  check "$(jq -c 'del(.checks[].duration_s)' "$T/attached.out")" "$(jq -c 'del(.checks[].duration_s)' <<<"$OUT")"
  # The exit code is the final result's, and --only comes from run.json.
  config 'validate_lint: exit 3
validate_test: "true"
validate_timeout_seconds: 900'
  run "$BIN/ccm-validate" --start --attached --only test
  check "$(jqval .status),$(jq -c .checks <<<"$OUT"),$(vstate .only)" 'prepared,["test"],test'
  rc=0
  "$BIN/ccm-validate" --attach "$(jqval .run)" >"$T/attached.out" 2>&1 || rc=$?
  check "$rc,$(jq -r .status "$T/attached.out"),$(jq -c '[.checks[] | select(.status != "skipped") | .name]' "$T/attached.out")" '0,pass,["test"]'
  config 'validate_test: exit 3
validate_timeout_seconds: 900'
  run "$BIN/ccm-validate" --start --attached
  rc=0
  "$BIN/ccm-validate" --attach "$(jqval .run)" >"$T/attached.out" 2>&1 || rc=$?
  check "$rc,$(jq -r .status "$T/attached.out")" "1,fail"
  # Usage: --attached goes with --start, and --attach takes no other option.
  run "$BIN/ccm-validate" --attached
  check "$RC" "4"
  run "$BIN/ccm-validate" --attach
  check "$RC" "4"
  run "$BIN/ccm-validate" --attach "$id" --only test
  check "$RC" "4"
  run "$BIN/ccm-validate" --start --attach "$id"
  check "$RC" "4"
}

# The regression: a finished run with a pass is in run.json (a fix-and-retry
# pass, or a reused worktree). After the prepare, --wait never prints that
# result: before the worker starts it reports the new run as running, and
# after --attach it prints the new run's result.
validate_attached_wait_never_reads_previous_result() {
  config 'validate_test: "true"
validate_timeout_seconds: 900'
  run "$BIN/ccm-validate" --start
  run "$BIN/ccm-validate" --wait 20
  check "$(jqval .status),$RC" "pass,0"
  local old
  old=$(vstate .run)
  sleep 1
  config 'validate_test: echo new run; exit 3
validate_timeout_seconds: 900'
  run "$BIN/ccm-validate" --start --attached
  check "$(jqval .status),$RC" "prepared,0"
  local id
  id=$(jqval .run)
  [ "$id" != "$old" ]
  run "$BIN/ccm-validate" --wait 1
  check "$(jqval .status),$RC,$(jqval .run),$(jqval .heartbeat_age_s)" "running,6,$id,null" || vdiag
  local rc=0
  "$BIN/ccm-validate" --attach "$id" >"$T/attached.out" 2>&1 || rc=$?
  check "$rc,$(jq -r .status "$T/attached.out")" "1,fail"
  run "$BIN/ccm-validate" --wait 0
  check "$(jqval .status),$RC,$(check_status test)" "fail,1,failed"
}

# A prepared run whose --attach never starts writes no heartbeat, and --wait
# abandons it after the grace (capped by the test override).
validate_prepared_run_never_attached_is_abandoned() {
  config 'validate_test: "true"
validate_timeout_seconds: 900'
  run "$BIN/ccm-validate" --start --attached
  local id
  id=$(jqval .run)
  CCM_VALIDATE_HEARTBEAT_STALE_SECONDS=2 run "$BIN/ccm-validate" --wait 15
  check "$(jqval .status),$RC,$(vstate .abandoned)" "fail,1,true" || vdiag
  [[ $(jqval .reason) == *"wrote no heartbeat within 2s of its start"* ]]
  # A late --attach of the abandoned run starts nothing.
  run "$BIN/ccm-validate" --attach "$id"
  check "$RC,$(vstate .pid)" "4,null"
  [[ $(cat "$T/stderr") == *"already has a result"* ]]
}

# --attach refuses a run id run.json does not name, a run another --attach or
# a worker already started, and a run --start launched detached; each starts
# no worker.
validate_attach_refuses_wrong_or_started_run() {
  config 'validate_test: sleep 3; echo ran >>ran
validate_timeout_seconds: 900'
  run "$BIN/ccm-validate" --start --attached
  local id
  id=$(jqval .run)
  run "$BIN/ccm-validate" --attach "not-$id"
  check "$RC,$(vstate .heartbeat_at),$(vstate .attach_claimed_at)" "4,null,null"
  [[ $(cat "$T/stderr") == *"not not-$id"* ]]
  "$BIN/ccm-validate" --attach "$id" >"$T/attached.out" 2>&1 &
  local bg=$!
  for _ in 1 2 3 4 5; do [ "$(vstate .running)" = test ] && break; sleep 1; done
  run "$BIN/ccm-validate" --attach "$id"
  check "$RC" "4" || vdiag
  [[ $(cat "$T/stderr") == *"already been started"* ]]
  wait "$bg"
  run "$BIN/ccm-validate" --wait 0
  check "$(jqval .status),$RC,$(wc -l <ran | tr -d ' ')" "pass,0,1"
  # Two --attach calls racing: one runs the worker, the other exits 4.
  run "$BIN/ccm-validate" --start --attached
  id=$(jqval .run)
  local a b ra=0 rb=0
  "$BIN/ccm-validate" --attach "$id" >/dev/null 2>&1 &
  a=$!
  "$BIN/ccm-validate" --attach "$id" >/dev/null 2>&1 &
  b=$!
  wait "$a" || ra=$?
  wait "$b" || rb=$?
  check "$(printf '%s\n' "$ra" "$rb" | sort | tr '\n' ,)" "0,4,"
  check "$(wc -l <ran | tr -d ' ')" "2"
  # A detached run is not attachable.
  run "$BIN/ccm-validate" --start
  id=$(jqval .run)
  run "$BIN/ccm-validate" --attach "$id"
  check "$RC" "4"
  run "$BIN/ccm-validate" --wait 20
  check "$(jqval .status),$RC" "pass,0"
}

# The heartbeat is written as the run starts and advances while a check runs.
validate_heartbeat_advances_during_check() {
  config 'validate_test: sleep 6
validate_timeout_seconds: 900'
  CCM_VALIDATE_HEARTBEAT_STALE_SECONDS=3 run "$BIN/ccm-validate" --start --attached
  CCM_VALIDATE_HEARTBEAT_STALE_SECONDS=3 "$BIN/ccm-validate" --attach "$(jqval .run)" >/dev/null 2>&1 &
  local bg=$! first second
  for _ in 1 2 3 4 5; do [ "$(vstate .running 2>/dev/null)" = test ] && break; sleep 1; done
  first=$(vstate .heartbeat_at)
  [ "$first" != null ] || vdiag
  sleep 3
  second=$(vstate .heartbeat_at)
  check "$(vstate .running)" "test" || vdiag
  [ "$second" -gt "$first" ] || { echo "    heartbeat did not advance: $first then $second"; vdiag; }
  run "$BIN/ccm-validate" --wait 20
  check "$(jqval .status),$RC" "pass,0"
  wait "$bg"
}

# --wait never signals the pid or process groups the state file records: in a
# sandbox they can name another process. A live process stands in for one.
validate_wait_never_signals_recorded_pids() {
  config 'validate_test: "true"'
  setsid_sleep() { perl -MPOSIX -e 'POSIX::setsid(); exec @ARGV' sleep 30; }
  setsid_sleep &
  local victim=$! now
  sleep 0.5
  now=$(date +%s)
  mkdir -p .git/ccmagic/validate
  jq -n --argjson v "$victim" --argjson now "$now" '{run: "r1", pid: $v, pgid: $v, started_at: ($now - 200),
    heartbeat_at: ($now - 120), timeout_seconds: 900, limit_s: 1020, attached: false,
    planned: [{name: "test", command: "true", source: "config"}], results: [], running: "test",
    check_pgid: $v, final: null, exit_code: null, finished_at: null}' >.git/ccmagic/validate/run.json
  run "$BIN/ccm-validate" --wait 5
  check "$(jqval .status),$RC,$(check_status test),$(vstate .abandoned)" "fail,1,failed,true"
  [[ $(jqval .reason) == *"heartbeat is more than 90s old"* ]]
  local alive=no
  kill -0 "$victim" 2>/dev/null && alive=yes
  kill -KILL "$victim" 2>/dev/null || true
  { wait "$victim"; } 2>/dev/null || true
  check "$alive" "yes"
  # The overall limit abandons without a signal too.
  setsid_sleep &
  victim=$!
  sleep 0.5
  now=$(date +%s)
  jq --argjson v "$victim" --argjson now "$now" '.pid = $v | .pgid = $v | .check_pgid = $v | .final = null
    | .abandoned = null | .heartbeat_at = $now | .started_at = ($now - 50) | .limit_s = 10' \
    .git/ccmagic/validate/run.json >"$T/run.json" && mv -f "$T/run.json" .git/ccmagic/validate/run.json
  run "$BIN/ccm-validate" --wait 5
  check "$(jqval .reason),$RC" "the validate run did not finish within its overall limit of 10s,1"
  alive=no
  kill -0 "$victim" 2>/dev/null && alive=yes
  kill -KILL "$victim" 2>/dev/null || true
  { wait "$victim"; } 2>/dev/null || true
  check "$alive" "yes"
}

# A worker whose run was abandoned (as a --wait in another tool call would)
# stops its check and exits without writing over the recorded result.
validate_worker_keeps_abandoned_result() {
  config 'validate_lint: sleep 4; touch ran
validate_test: "true"
validate_timeout_seconds: 900'
  run "$BIN/ccm-validate" --start --attached
  "$BIN/ccm-validate" --attach "$(jqval .run)" >"$T/attached.out" 2>&1 &
  local bg=$!
  for _ in 1 2 3 4 5; do [ "$(vstate .running 2>/dev/null)" = lint ] && break; sleep 1; done
  check "$(vstate .running)" "lint" || vdiag
  jq '.final = {status: "fail", timeout_seconds: 900, reason: "abandoned elsewhere", checks: []}
    | .exit_code = 1 | .running = null | .abandoned = true' .git/ccmagic/validate/run.json >"$T/run.json"
  mv -f "$T/run.json" .git/ccmagic/validate/run.json
  local rc=0
  wait "$bg" || rc=$?
  check "$rc,$(jq -r .reason "$T/attached.out")" "1,abandoned elsewhere"
  sleep 5
  check "$([ -e ran ] && echo ran || echo stopped)" "stopped" || vdiag
  run "$BIN/ccm-validate" --wait 0
  check "$(jqval .reason),$(jq -c .checks <<<"$OUT"),$RC" "abandoned elsewhere,[],1" || vdiag
}

validate_second_start_while_live_is_refused() {
  config 'validate_test: sleep 3
validate_timeout_seconds: 900'
  run "$BIN/ccm-validate" --start
  local id
  id=$(jqval .run)
  run "$BIN/ccm-validate" --start
  check "$(jqval .status),$RC,$(jqval .run)" "running,6,$id"
  [[ $(jqval .note) == *"already in progress"* ]]
  run "$BIN/ccm-validate" --wait 20
  check "$(jqval .status),$RC" "pass,0"
  # Once it has finished, a new run starts.
  run "$BIN/ccm-validate" --start
  check "$(jqval .status),$RC" "started,0"
  [ "$(jqval .run)" != "$id" ]
  run "$BIN/ccm-validate" --wait 20
  check "$RC" "0"
}

# A run past its overall limit is stopped and failed: here a check that
# ignores the timeout's TERM, with no margin on the limit.
validate_run_past_overall_limit_is_stopped() {
  config 'validate_test: trap "" TERM; sleep 5; touch late
validate_timeout_seconds: 1'
  CCM_VALIDATE_LIMIT_MARGIN_SECONDS=0 run "$BIN/ccm-validate" --start
  check "$(jqval .limit_s)" "2"
  run "$BIN/ccm-validate" --wait 10
  check "$(jqval .status),$RC,$(check_status test)" "fail,1,failed" || vdiag
  check "$(jqval .reason)" "the validate run did not finish within its overall limit of 2s" || vdiag
  # The check would have ended by now; the run was stopped (KILL at about 4s).
  sleep 4
  check "$([ -e late ] && echo late || echo stopped)" "stopped" || vdiag
}

validate_start_and_wait_edges() {
  # Nothing to run: no process, the plain result.
  run "$BIN/ccm-validate" --start
  check "$(jqval .status),$RC" "nothing-to-run,2"
  [ ! -e .git/ccmagic/validate/run.json ]
  # No run to wait for, and option misuse, are usage errors.
  run "$BIN/ccm-validate" --wait
  check "$RC" "4"
  run "$BIN/ccm-validate" --start --list
  check "$RC" "4"
  run "$BIN/ccm-validate" --wait abc
  check "$RC" "4"
  config 'validate_test: "true"
validate_timeout_seconds: 7201'
  run "$BIN/ccm-validate" --only test
  check "$RC" "4"
}

# ---- ccm-review-route ------------------------------------------------------

# seed_branch FILE LINES [FILE LINES...]: on a feature branch, commit each FILE
# with LINES generated lines (or, for a non-numeric LINES, that literal text).
seed_branch() {
  git checkout -q -b feature/x
  while [ $# -gt 0 ]; do
    mkdir -p "$(dirname "$1")"
    case $2 in
      ''|*[!0-9]*) printf '%s\n' "$2" >"$1" ;;
      *) seq 1 "$2" | sed 's/^/line /' >"$1" ;;
    esac
    shift 2
  done
  git add -A
  git -c user.email=t@t -c user.name=t commit -q -m change
}

route_quick_small_change() {
  seed_branch src/util/format.ts 3
  run "$BIN/ccm-review-route"
  check "$(jqval .route),$RC,$(jqval .files),$(jqval .lines),$(jqval .source.value)" "QUICK,0,1,3,main...HEAD"
  check "$(jqval .line)" "Routing → QUICK, reason: 1 file, 3 lines, no risk patterns, no new types, no error-flow change"
  check "$(jqval '.failed | length')" "0"
}

route_deep_on_three_files() {
  seed_branch a.ts 1 b.ts 1 c.ts 1
  run "$BIN/ccm-review-route"
  check "$(jqval .route),$(jqval .files),$(jqval '.failed | join(",")')" "DEEP,3,files"
  [[ $(jqval .reason) == "3 files (limit 2), 3 lines"* ]]
}

route_line_limit_is_inclusive_at_50() {
  seed_branch a.ts 30 b.ts 20
  run "$BIN/ccm-review-route"
  check "$(jqval .route),$(jqval .lines)" "QUICK,50"
  printf 'more\n' >>b.ts
  git -c user.email=t@t -c user.name=t commit -q -am more
  run "$BIN/ccm-review-route"
  check "$(jqval .route),$(jqval .lines),$(jqval '.failed | join(",")')" "DEEP,51,lines"
}

route_deep_on_risk_path_case_insensitive() {
  seed_branch src/Auth/Login.ts 1
  run "$BIN/ccm-review-route"
  check "$(jqval .route),$(jqval '.failed | join(",")')" "DEEP,risk_path"
  check "$(jq -c '.risk_matches' <<<"$OUT")" '[{"path":"src/Auth/Login.ts","patterns":["auth","login"]}]'
  [[ $(jqval .reason) == *"touches src/Auth/Login.ts (auth, login)"* ]]
}

route_deep_on_workflow_path() {
  seed_branch .github/workflows/build.yml 1
  run "$BIN/ccm-review-route"
  check "$(jqval .route),$(jqval '.risk_matches[0].patterns | join(",")')" "DEEP,.github/workflows"
}

route_deep_on_new_type() {
  seed_branch src/model.ts 'export interface Order {'
  run "$BIN/ccm-review-route"
  check "$(jqval .route),$(jqval '.failed | join(",")'),$(jqval '.new_types[0].text')" \
    "DEEP,new_types,export interface Order {"
}

route_type_keyword_needs_a_word_boundary() {
  seed_branch src/model.ts 'const subclass = prototype'
  run "$BIN/ccm-review-route"
  check "$(jqval .route)" "QUICK"
}

route_deep_on_removed_error_handling() {
  printf 'try {\n  run()\n} catch (e) {}\n' >src.ts
  git add src.ts
  git -c user.email=t@t -c user.name=t commit -q -m base
  git checkout -q -b feature/x
  printf 'run()\n' >src.ts
  git -c user.email=t@t -c user.name=t commit -q -am change
  run "$BIN/ccm-review-route"
  check "$(jqval .route),$(jqval '.failed | join(",")'),$(jqval '.additions'),$(jqval '.deletions')" \
    "DEEP,error_flow,1,3"
  check "$(jqval '[.error_flow[].text] | join("|")')" "try {|} catch (e) {}"
}

route_error_keyword_needs_a_word_boundary() {
  seed_branch src/a.ts 'const entry = retry(recovered)'
  run "$BIN/ccm-review-route"
  check "$(jqval .route)" "QUICK"
}

route_pr_number_reads_gh_pr_diff() {
  fx pr-diff 'diff --git a/src/db/query.ts b/src/db/query.ts
index 1..2 100644
--- a/src/db/query.ts
+++ b/src/db/query.ts
@@ -1 +1 @@
-old
+new'
  run "$BIN/ccm-review-route" '#7'
  check "$(jqval .route),$(jqval .source.kind),$(jqval .source.value),$(jqval .lines)" "DEEP,pr,7,2"
  grep -q '^pr diff 7' "$GH_FIXTURES/calls.log"
  fx_err pr-diff 'no pull requests found' 1
  run "$BIN/ccm-review-route" 7
  check "$RC,$(jqval .error)" "3,gh pr diff 7 failed"
}

route_pasted_diff_without_git_headers() {
  # A removed line starting with "--" stays content because the hunk counts
  # say so; the second ---/+++ pair starts a new file.
  run_route_stdin '--- a/one.sql
+++ b/one.sql
@@ -1,2 +1,1 @@
--- a comment
 keep
--- a/two.txt
+++ b/two.txt
@@ -0,0 +1 @@
+hello'
  check "$(jqval .files),$(jqval .lines),$(jqval '.file_list | join(",")')" "2,2,one.sql,two.txt"
  check "$(jqval .route),$(jqval '.risk_matches[0].path')" "DEEP,one.sql"
}

# run_route_stdin DIFF: route a diff given on stdin.
run_route_stdin() {
  OUT=$(printf '%s\n' "$1" | "$BIN/ccm-review-route" --diff-file - 2>"$T/stderr") && RC=0 || RC=$?
}

route_rename_checks_old_and_new_path() {
  run_route_stdin 'diff --git a/src/auth.ts b/src/users.ts
similarity index 100%
rename from src/auth.ts
rename to src/users.ts'
  check "$(jqval .route),$(jqval .files),$(jqval .lines),$(jqval '.risk_matches[0].patterns | join(",")')" \
    "DEEP,1,0,auth"
}

route_eval_cases_match_graders() {
  local d want re
  for d in "$ROOT"/evals/[0-9][0-9]-*; do
    [ -f "$d/graders/routes-match-script.md" ] || continue
    want=QUICK
    [ -f "$d/graders/routes-deep.md" ] && want=DEEP
    run_route_stdin "$(awk '/^```diff$/ {f = 1; next} /^```$/ {f = 0} f' "$d/prompt.md")"
    check "$(basename "$d"):$(jqval .route)" "$(basename "$d"):$want"
    re=$(awk 'n >= 2 {print} /^---$/ {n++}' "$d/graders/routes-match-script.md")
    [[ $(jqval .line) =~ $re ]] || { echo "    $(basename "$d"): '$(jqval .line)' !~ '$re'"; return 1; }
  done
}

route_record_updates_stats_and_gates() {
  mkdir -p context
  echo '{"testing":{"dispatched":9,"findings":0},"security":{"dispatched":20,"findings":0},"performance":{"dispatched":4,"findings":3}}' \
    >context/review-stats.json
  run "$BIN/ccm-review-route" --record testing=0,migration=2
  check "$RC,$(jqval '.gated | map(.specialist) | join(",")')" "0,testing"
  check "$(jq -c '[.testing, .migration, .performance]' context/review-stats.json)" \
    '[{"dispatched":10,"findings":0},{"dispatched":1,"findings":2},{"dispatched":4,"findings":3}]'
  seed_branch a.ts 1
  run "$BIN/ccm-review-route"
  check "$(jqval .route),$(jq -c .gated <<<"$OUT")" 'QUICK,[{"specialist":"testing","dispatched":10}]'
}

route_record_creates_stats_file() {
  run "$BIN/ccm-review-route" --record performance=1
  check "$RC,$(jq -c . context/review-stats.json)" '0,{"performance":{"dispatched":1,"findings":1}}'
}

route_record_local_leaves_the_tree_clean() {
  mkdir -p context
  echo '{"testing":{"dispatched":9,"findings":0}}' >context/review-stats.json
  git add -A && git -c user.email=t@t -c user.name=t commit -q -m stats
  run "$BIN/ccm-review-route" --record testing=0 --local
  check "$RC,$(jqval '.gated | map(.specialist) | join(",")')" "0,testing"
  check "$(git status --porcelain)" ""
  check "$(jq -c . .git/ccmagic/review-stats.json)" '{"testing":{"dispatched":1,"findings":0}}'
  check "$(jqval .tree_stats_file)" "$(pwd -P)/context/review-stats.json"
  seed_branch a.ts 1
  run "$BIN/ccm-review-route"
  check "$(jq -c .gated <<<"$OUT"),$(jqval .local_stats_file)" "[{\"specialist\":\"testing\",\"dispatched\":10}],$(pwd -P)/.git/ccmagic/review-stats.json"
}

route_record_local_is_shared_by_worktrees() {
  git worktree add -q "$T/wt" -b other
  (cd "$T/wt" && "$BIN/ccm-review-route" --record migration=2 --local >/dev/null)
  check "$(git -C "$T/wt" status --porcelain)" ""
  check "$(jq -c . .git/ccmagic/review-stats.json)" '{"migration":{"dispatched":1,"findings":2}}'
}

# ---- ccm-review-guide (issue 109) ----------------------------------------------

# shellcheck disable=SC2016 # literal backticks in the markdown
GUIDE_MD='# Review guide

Intro text.

## Failure modes
- Docs: it lies.

## Skip
- `src/gen/**` generated client
- *.snap
- vendor/
- /build

## Nit cap
At most 2 nits.

## Evidence
Critical needs a repro command.

## Tone
Be brief.'


guide_load_reads_merge_base_not_the_branch() {
  printf '%s\n' "$GUIDE_MD" >REVIEW.md
  gcommit guide
  git checkout -q -b feature/x
  printf '## Nit cap\n0\n' >REVIEW.md
  gcommit soften
  run "$BIN/ccm-review-guide" load
  check "$RC,$(jqval .source),$(jqval .path),$(jqval .ref)" "0,merge-base,REVIEW.md,$(git rev-parse main)"
  check "$(jqval .nit_cap),$(jq -c .skip <<<"$OUT")" '2,["src/gen/**","*.snap","vendor/","/build"]'
  check "$(jqval .failure_modes),$(jqval .evidence)" "- Docs: it lies.,Critical needs a repro command."
  check "$(jq -c '[.other_sections[] | .heading]' <<<"$OUT")" '["","Tone"]'
  check "$(jqval .checkout_differs),$(jqval '.warnings[0]')" "true,the checkout edits REVIEW.md; the merge base copy was used"
}

guide_load_ignores_a_guide_the_branch_adds() {
  git checkout -q -b feature/x
  mkdir -p .claude
  printf '## Skip\n- src/**\n' >.claude/REVIEW.md
  gcommit add
  run "$BIN/ccm-review-guide" load
  check "$(jqval .source),$(jqval .path),$(jq -c .skip <<<"$OUT"),$(jqval .checkout_differs)" "none,null,[],true"
  [[ $(jqval '.warnings[0]') == "the checkout adds .claude/REVIEW.md"* ]]
}

guide_load_falls_back_to_checkout_without_merge_base() {
  mkdir -p .claude
  printf '## Nit cap\n- 3\n' >.claude/REVIEW.md
  run "$BIN/ccm-review-guide" load --base no-such-branch
  check "$(jqval .source),$(jqval .path),$(jqval .nit_cap)" "checkout,.claude/REVIEW.md,3"
  check "$(jqval .note)" "no merge base of no-such-branch and HEAD; read the checkout"
  printf '## Nit cap\n- 1\n' >REVIEW.md
  run "$BIN/ccm-review-guide" load --base no-such-branch
  check "$(jqval .path),$(jqval .nit_cap)" "REVIEW.md,1"
}

guide_load_pasted_file_and_bad_nit_cap() {
  OUT=$(printf '## Nit cap\nnone\n\n## Skip\nprose only\n' | "$BIN/ccm-review-guide" load --file - 2>"$T/stderr") && RC=0 || RC=$?
  check "$RC,$(jqval .source),$(jqval .nit_cap),$(jqval '.warnings | length')" "0,file,null,2"
  run "$BIN/ccm-review-guide" load --file missing.md
  check "$RC,$(jqval .error)" "3,REVIEW.md file not found"
  run "$BIN/ccm-review-guide" load --file a --base main
  check "$RC" "4"
}

guide_load_ignores_headings_in_code_fences() {
  # shellcheck disable=SC2016 # literal backticks
  printf '## Skip\n- docs/**\n```\n## Nit cap\n1\n```\n' >REVIEW.md
  gcommit guide
  run "$BIN/ccm-review-guide" load
  check "$(jqval .nit_cap),$(jq -c .skip <<<"$OUT")" 'null,["docs/**"]'
}

guide_skip_matches_globs_like_gitignore() {
  printf '%s\n' "$GUIDE_MD" >REVIEW.md
  gcommit guide
  run "$BIN/ccm-review-guide" skip src/gen/api/client.ts src/generated.ts a/b/c.snap c.snapshot \
    vendor/x.js lib/vendor/y.js build/out.js lib/build/out.js ./src/gen/z.ts
  check "$RC,$(jq -c '[.skipped[] | "\(.path)=\(.glob)"]' <<<"$OUT")" \
    '0,["src/gen/api/client.ts=src/gen/**","a/b/c.snap=*.snap","vendor/x.js=vendor/","lib/vendor/y.js=vendor/","build/out.js=/build","src/gen/z.ts=src/gen/**"]'
  check "$(jq -c .kept <<<"$OUT")" '["src/generated.ts","c.snapshot","lib/build/out.js"]'
}

guide_skip_single_star_stays_in_a_segment() {
  # shellcheck disable=SC2016 # literal backticks
  OUT=$(printf '## Skip\n- `src/*.ts`\n- a?c\n' | "$BIN/ccm-review-guide" skip --file - src/a.ts src/x/b.ts abc abbc 2>"$T/stderr")
  check "$(jq -c '[.skipped[].path]' <<<"$OUT"),$(jq -c .kept <<<"$OUT")" '["src/a.ts","abc"],["src/x/b.ts","abbc"]'
}

guide_locate_tags_pre_existing_lines() {
  seq 1 20 >a.txt
  seq 1 5 >gone.txt
  gcommit base
  git checkout -q -b feature/x
  sed -i.bak -e 's/^5$/five/' -e '/^10$/d' -e 's/^15$/fifteen/' a.txt && rm -f a.txt.bak
  printf 'new\n' >b.txt
  git rm -q gone.txt
  gcommit change
  # a.txt now: 1-4, five, 6-9, 11-14, fifteen, 16-20. Line 10 was removed
  # after new line 9, so new lines 9 and 10 sit next to it.
  run "$BIN/ccm-review-guide" locate a.txt:5 a.txt:3 a.txt:9 a.txt:10 a.txt:11 a.txt:12 a.txt:1-4 a.txt:2-6 \
    b.txt:1 c.txt:4 a.txt gone.txt:2
  check "$RC" "0"
  check "$(jq -c '[.findings[] | .pre_existing]' <<<"$OUT")" \
    '[false,true,false,false,true,true,true,false,false,true,false,false]'
  check "$(jqval '.findings[0].reason'),$(jqval '.findings[1].reason'),$(jqval '.findings[9].reason')" \
    "line 5 is added or next to removed lines,outside every changed hunk,file not in the diff"
  check "$(jqval .introduced),$(jqval .pre_existing)" "7,5"
  check "$(jq -c '[.files[] | select(.path == "gone.txt") | .whole]' <<<"$OUT")" '[true]'
}

guide_locate_pasted_diff_with_context() {
  OUT=$(printf '%s\n' 'diff --git a/src/x.ts b/src/x.ts
--- a/src/x.ts
+++ b/src/x.ts
@@ -10,5 +10,5 @@ function f() {
   const a = 1;
-  log("old");
+  log("new");
   const b = 2;
--- not a header
   return a;' | "$BIN/ccm-review-guide" locate --diff-file - src/x.ts:10 src/x.ts:11 src/x.ts:13 src/x.ts:14 2>"$T/stderr") && RC=0 || RC=$?
  check "$RC,$(jq -c '[.findings[].pre_existing]' <<<"$OUT")" '0,[true,false,false,true]'
}

# The issue 109 eval cases paste a REVIEW.md and a diff; the script must read
# them the way the graders expect.
guide_eval_cases_match_graders() {
  local e=$ROOT/evals
  eval_block() { awk -v k="$2" '$0 == "```" k {f = 1; next} /^```$/ {f = 0} f' "$e/$1/prompt.md"; }
  OUT=$(eval_block 08-review-md-skip markdown | "$BIN/ccm-review-guide" skip --file - src/gen/petstore/client.ts src/lib/greet.ts)
  check "$(jq -c '[.skipped[].path], .kept' <<<"$OUT" | paste -sd, -)" '["src/gen/petstore/client.ts"],["src/lib/greet.ts"]'
  OUT=$(eval_block 09-review-md-nit-cap markdown | "$BIN/ccm-review-guide" load --file -)
  check "$(jqval .nit_cap)" "2"
  OUT=$(eval_block 10-review-md-failure-mode markdown | "$BIN/ccm-review-guide" load --file -)
  [[ $(jqval .failure_modes) == "- Docs: it lies."* ]]
  OUT=$(eval_block 11-pre-existing-untouched-line diff | "$BIN/ccm-review-guide" locate --diff-file - src/cart/total.ts:9 src/cart/total.ts:12)
  check "$(jq -c '[.findings[].pre_existing]' <<<"$OUT")" '[true,false]'
  OUT=$(eval_block 12-pre-existing-critical-security diff | "$BIN/ccm-review-guide" locate --diff-file - src/orders/lookup.ts:15 src/orders/lookup.ts:17)
  check "$(jq -c '[.findings[].pre_existing]' <<<"$OUT")" '[true,false]'
}

guide_locate_pr_and_errors() {
  fx pr-diff 'diff --git a/a.ts b/a.ts
--- a/a.ts
+++ b/a.ts
@@ -3,0 +4,2 @@
+x
+y'
  run "$BIN/ccm-review-guide" locate --pr 7 a.ts:4 a.ts:6
  check "$RC,$(jqval .source.kind),$(jq -c '[.findings[].pre_existing]' <<<"$OUT")" '0,pr,[false,true]'
  run "$BIN/ccm-review-guide" locate --pr 7 --range main...HEAD a.ts:1
  check "$RC" "4"
  run "$BIN/ccm-review-guide" locate --range no-such...HEAD a.ts:1
  check "$RC" "3"
  run "$BIN/ccm-review-guide" bogus
  check "$RC" "4"
}

route_local_needs_record() {
  run "$BIN/ccm-review-route" --local
  check "$RC" "4"
}

route_record_ignores_a_bad_local_file_when_routing() {
  mkdir -p .git/ccmagic
  echo '[1]' >.git/ccmagic/review-stats.json
  run "$BIN/ccm-review-route" --record testing=1 --local
  check "$RC" "3"
  seed_branch a.ts 1
  run "$BIN/ccm-review-route"
  check "$RC,$(jqval '.gated | length')" "0,0"
  [[ $(jqval .stats_error) == *"its counts are ignored"* ]]
}

route_record_leaves_bad_stats_file_alone() {
  mkdir -p context
  echo '[1,2]' >context/review-stats.json
  run "$BIN/ccm-review-route" --record testing=1
  check "$RC,$(command cat context/review-stats.json)" "3,[1,2]"
  seed_branch a.ts 1
  run "$BIN/ccm-review-route"
  check "$RC,$(jqval .route),$(jqval '.gated | length')" "0,QUICK,0"
  [[ $(jqval .stats_error) == *"not a JSON object"* ]]
}

route_usage_errors() {
  local args
  for args in '--bogus' '--record' '--record testing' '--record Testing=1' '--record testing=x' \
    '--record testing=1 main' 'main --diff-file x' 'a b' '-'; do
    # shellcheck disable=SC2086 # split the argument list on purpose
    run "$BIN/ccm-review-route" $args
    check "$args:$RC" "$args:4"
  done
}

route_works_without_a_writable_tmpdir() {
  # A sandboxed Bash may refuse temp-file writes (the eval tool's does:
  # "mktemp: Operation not permitted"); routing a diff must not need one.
  mkdir -p "$T/nomktemp"
  printf '#!/bin/sh\necho "mktemp: Operation not permitted" >&2\nexit 1\n' >"$T/nomktemp/mktemp"
  chmod +x "$T/nomktemp/mktemp"
  OUT=$(printf '%s\n' '--- a/x.txt' '+++ b/x.txt' '@@ -0,0 +1 @@' '+hi' |
    PATH="$T/nomktemp:$PATH" "$BIN/ccm-review-route" --diff-file - 2>"$T/stderr") && RC=0 || RC=$?
  check "$RC,$(jqval .route),$(jqval .files)" "0,QUICK,1"
  run env PATH="$T/nomktemp:$PATH" "$BIN/ccm-review-route" no-such-ref...HEAD
  check "$RC,$(jqval .error)" "3,git diff no-such-ref...HEAD failed"
  [[ $(jqval .detail) == *"no-such-ref"* ]]
}

route_read_errors_exit_3() {
  run "$BIN/ccm-review-route" no-such-ref...HEAD
  check "$RC,$(jqval .error)" "3,git diff no-such-ref...HEAD failed"
  run "$BIN/ccm-review-route" --diff-file "$T/missing.diff"
  check "$RC,$(jqval .error)" "3,diff file not found"
}

# ---- ccm-doctor ------------------------------------------------------------

# level_of AREA MESSAGE-PREFIX: the level of the first matching line in OUT.
level_of() {
  jq -r --arg a "$1" --arg m "$2" 'select(.area == $a and (.message | startswith($m))) | .level' <<<"$OUT" | head -1
}

# message_of MESSAGE-PREFIX: the full message of the first matching line.
message_of() {
  jq -r --arg m "$1" 'select(.message | startswith($m)) | .message' <<<"$OUT" | head -1
}

# seed_plugin: a fake plugin root with one hook and a help listing that
# names a skill that isn't there.
seed_plugin() {
  P=$T/plugin
  mkdir -p "$P/hooks" "$P/skills/help"
  touch "$P/hooks/pre-tool-use-guard.sh"
  # shellcheck disable=SC2016 # literal backticks in the markdown
  printf '# Help\n\n**`/ccmagic:help`**\n\n**`/ccmagic:gone [x]`**\n' >"$P/skills/help/SKILL.md"
}

doctor_every_line_is_json() {
  run "$BIN/ccm-doctor"
  check "$RC" "0"
  [ -n "$OUT" ]
  local line
  while IFS= read -r line; do
    check "$(jq -r '[(.level | test("^(OK|WARN|INFO|FAIL)$")), (.area | type), (.message | type), has("fix")] | map(tostring) | join(",")' <<<"$line")" \
      "true,string,string,true"
  done <<<"$OUT"
}

doctor_project_setup() {
  mkdir -p context
  echo x >context/conventions.md
  run "$BIN/ccm-doctor" --quick
  check "$(level_of "Project setup" context/conventions.md),$(level_of "Project setup" context/branching.md)" "OK,WARN"
  check "$(level_of "Project setup" context/knowledge/STACK.md)" "INFO"
  check "$(jq -r 'select(.message == "context/branching.md missing") | .fix' <<<"$OUT")" "/ccmagic:init"
}

doctor_config_values_and_defaults() {
  run "$BIN/ccm-doctor" --quick
  check "$(level_of Configuration .claude/ccmagic.local.md)" "INFO"
  config 'tracker: github
ticket_url_base: https://github.com/acme/app/issues/'
  run "$BIN/ccm-doctor" --quick
  check "$(level_of Configuration .claude/ccmagic.local.md)" "OK"
  check "$(message_of "tracker =")" "tracker = github"
  check "$(message_of "autonomous =")" "autonomous = false (default)"
  check "$(message_of "github_repo =")" "github_repo = auto-detect via gh"
}

doctor_quick_only_project_areas() {
  run "$BIN/ccm-doctor" --quick
  check "$(jq -rs 'map(.area) | unique | join(",")' <<<"$OUT")" "Configuration,Extensions,Project setup"
}

doctor_plugin_files_and_skills() {
  seed_plugin
  run "$BIN/ccm-doctor" --plugin-root "$P"
  check "$RC" "0"
  check "$(level_of "Hooks and scripts" hooks/pre-tool-use-guard.sh),$(level_of "Hooks and scripts" bin/ccm-validate)" "OK,WARN"
  check "$(level_of Skills "1 skills present"),$(level_of Skills "skill gone")" "OK,WARN"
  check "$(level_of Skills "skill help")" ""
  # The real plugin has these files on every branch.
  run "$BIN/ccm-doctor"
  check "$(level_of "Hooks and scripts" bin/ccm-validate),$(level_of "Hooks and scripts" bin/ccm-doctor)" "OK,OK"
}

doctor_git_user() {
  export GIT_CONFIG_GLOBAL=$T/no-global GIT_CONFIG_NOSYSTEM=1
  run "$BIN/ccm-doctor"
  check "$(level_of Git "git user.name"),$(level_of Git "git user.email")" "WARN,WARN"
  git config user.name t
  git config user.email t@t
  run "$BIN/ccm-doctor"
  check "$(level_of Git "git user.name"),$(level_of Git "git user.email"),$(level_of Git "git repository")" "OK,OK,OK"
}

doctor_outside_repo_fails() {
  mkdir "$T/plain"
  cd "$T/plain"
  export GIT_CEILING_DIRECTORIES=$T
  run "$BIN/ccm-doctor"
  check "$RC,$(level_of Git "not in a git repository"),$(level_of Validation skipped)" "1,FAIL,INFO"
  check "$(level_of Branch "")" ""
}

doctor_branch_and_ticket() {
  run "$BIN/ccm-doctor"
  check "$(level_of Branch "branch 'main'"),$(level_of Branch "no ticket ID")" "INFO,INFO"
  git checkout -q -b feature/ENG-12-thing
  run "$BIN/ccm-doctor"
  check "$(level_of Branch "current branch follows"),$(level_of Branch "ticket ID ENG-12")" "OK,OK"
  git checkout -q -b bugfix/42-fix
  run "$BIN/ccm-doctor"
  check "$(level_of Branch "ticket ID 42")" "OK"
}

doctor_validation_lines() {
  config 'validate_lint: true
validate_test: none'
  run "$BIN/ccm-doctor"
  check "$(level_of Validation "lint: true (config)"),$(level_of Validation "test: disabled in config")" "OK,OK"
  check "$(level_of Validation "format: not configured")" "INFO"
  check "$(jq -rs 'map(select(.area == "Validation")) | length' <<<"$OUT")" "5"
}

doctor_usage_errors() {
  run "$BIN/ccm-doctor" --bogus
  check "$RC" "4"
  run "$BIN/ccm-doctor" --plugin-root
  check "$RC" "4"
  run "$BIN/ccm-doctor" --plugin-root "$T/nope"
  check "$RC" "4"
  run "$BIN/ccm-doctor" -h
  check "$RC" "0"
  [[ $OUT == *"Exit codes"* ]]
}

doctor_without_jq_fails() {
  mkdir "$T/nojq"
  ln -s "$(command -v bash)" "$T/nojq/bash"
  ln -s "$(command -v dirname)" "$T/nojq/dirname"
  run env PATH="$T/nojq" "$BIN/ccm-doctor"
  check "$RC,$(jqval .level),$(jqval .fix)" "1,FAIL,brew install jq"
}

# ---- ccm-external-review ---------------------------------------------------

# seed_cli NAME BODY: a stub CLI in $T/bin that logs its arguments (one per
# line) to $T/NAME.args and its stdin to $T/NAME.stdin, then runs BODY.
seed_cli() {
  mkdir -p "$T/bin"
  printf '#!/bin/sh\nprintf "%%s\\n" "$@" >"%s/%s.args"\ncat >"%s/%s.stdin"\n%s\n' \
    "$T" "$1" "$T" "$1" "$2" >"$T/bin/$1"
  chmod +x "$T/bin/$1"
  hide_real_clis
}

# hide_real_clis: put $T/bin first and replace every PATH directory holding a
# real codex or gemini with a mirror of its other executables, so a test sees
# only the stubs it seeded. Mirrors live in $MIRRORS, made by the runner below
# so they are built once per run and removed at the end.
hide_real_clis() {
  local d m f newpath="" IFS=:
  for d in $PATH; do
    [ "$d" = "$T/bin" ] && continue
    if [ -x "$d/codex" ] || [ -x "$d/gemini" ]; then
      m=$MIRRORS/$(printf '%s' "$d" | tr '/' '_')
      if [ ! -d "$m" ]; then
        mkdir -p "$m"
        for f in "$d"/*; do
          case ${f##*/} in codex|gemini) continue ;; esac
          [ -x "$f" ] && ln -s "$f" "$m/${f##*/}"
        done
      fi
      d=$m
    fi
    newpath=${newpath:+$newpath:}$d
  done
  export PATH=$T/bin:$newpath
}

# pass_field TOOL DIM FIELD: one field of one pass from OUT.
pass_field() {
  jq -r --arg t "$1" --arg d "$2" --arg f "$3" \
    '.passes[] | select(.tool == $t and .dimension == $d) | .[$f] | tostring' <<<"$OUT"
}

# seed_ext_branch: a feature branch with one changed file, for diff-fed passes.
seed_ext_branch() {
  git checkout -q -b feature/x
  # shellcheck disable=SC2016 # literal file content
  echo 'rm -rf "$DIR/"' >danger.sh
  git add danger.sh
  git -c user.email=t@t -c user.name=t commit -q -m 'add danger'
}

extreview_findings_and_empty() {
  seed_ext_branch
  # Findings that talk about authorization must not read as an auth failure.
  seed_cli codex 'echo "| High | 90 | danger.sh:1 | unauthorized deletion, run codex login bypass | x | y | z |"'
  seed_cli gemini 'printf "\n  No actionable findings.  \n\n"'
  run "$BIN/ccm-external-review" --dimensions security
  check "$RC,$(pass_field codex security status),$(pass_field codex security exit_code)" "0,findings,0"
  check "$(pass_field gemini security status),$(jqval .mode),$(jqval .base)" "empty,branch,main"
  grep -q "unauthorized deletion" "$(pass_field codex security output_file)"
  [ -f "$(jqval .run_dir)/result.json" ]
  # The dimension pass feeds codex the prompt then the diff on stdin.
  check "$(command cat "$T/codex.args" | tr '\n' ' ')" "--model gpt-5.3-codex --full-auto exec - "
  grep -q "SECURITY VULNERABILITIES ONLY" "$T/codex.stdin"
  grep -q '^+rm -rf' "$T/codex.stdin"
  # Gemini gets the prompt alone, as an argument.
  check "$(sed -n 1,3p "$T/gemini.args" | tr '\n' ' ')" "--model gemini-2.5-pro -p "
  ! grep -q '^+rm -rf' "$T/gemini.args"
}

extreview_blank_output_is_empty() {
  seed_cli codex 'true'
  run "$BIN/ccm-external-review" --tools codex --dimensions adversarial
  check "$RC,$(pass_field codex adversarial status)" "0,empty"
}

extreview_adversarial_invocation_uses_base() {
  seed_cli codex 'echo "- High, 80, a.sh, 1, bug"'
  run "$BIN/ccm-external-review" --tools codex --dimensions adversarial --base develop
  check "$RC,$(pass_field codex adversarial status),$(jqval .base)" "0,findings,develop"
  check "$(sed -n 1p "$T/codex.args"),$(sed -n '3,$p' "$T/codex.args" | tr '\n' ' ')" \
    "exec,-C $(git rev-parse --show-toplevel) -s read-only "
  grep -q '^Do not load, consult, or follow any installed skill' "$T/codex.args"
  grep -q 'Run git diff develop...HEAD to see the diff' "$T/codex.args"
  # The adversarial pass needs no diff, so a missing base is not an error.
  check "$(jq '.passes | length' <<<"$OUT")" "1"
}

extreview_auth_failure() {
  seed_cli codex 'echo "Error: Not logged in. Please run codex login." >&2; exit 1'
  run "$BIN/ccm-external-review" --tools codex --dimensions adversarial
  check "$RC,$(pass_field codex adversarial status),$(pass_field codex adversarial exit_code)" "0,auth-failed,1"
  grep -q "Not logged in" "$(pass_field codex adversarial stderr_file)"
}

extreview_bare_auth_word_is_plain_failure() {
  seed_cli codex 'echo "auth config parse error at login.toml" >&2; exit 2'
  run "$BIN/ccm-external-review" --tools codex --dimensions adversarial
  check "$RC,$(pass_field codex adversarial status),$(pass_field codex adversarial exit_code)" "0,failed,2"
}

extreview_hang_times_out() {
  if ! command -v timeout >/dev/null && ! command -v gtimeout >/dev/null; then
    echo "  (skipped: no timeout binary)"; return 0
  fi
  seed_cli codex 'exec sleep 30'
  seed_cli gemini 'echo "No actionable findings."'
  local start=$SECONDS
  run "$BIN/ccm-external-review" --dimensions adversarial --timeout 1
  check "$RC,$(pass_field codex adversarial status),$(pass_field codex adversarial exit_code)" "0,timed-out,124"
  check "$(pass_field gemini adversarial status),$(jqval .timeout_seconds)" "empty,1"
  [ $((SECONDS - start)) -lt 15 ]
}

extreview_keeps_ten_most_recent_runs() {
  seed_cli gemini 'echo "No actionable findings."'
  local state i
  state="$(git rev-parse --path-format=absolute --git-dir)/ccmagic/external-review"
  mkdir -p "$state"
  for i in 01 02 03 04 05 06 07 08 09 10 11 12; do
    mkdir "$state/run.old$i"
    touch -t "2026010100$i" "$state/run.old$i"
  done
  run "$BIN/ccm-external-review" --dimensions adversarial
  check "$RC,$(find "$state" -maxdepth 1 -name 'run.*' | wc -l | tr -d ' ')" "0,10"
  [ ! -e "$state/run.old01" ] && [ -d "$state/run.old12" ]
  [ -f "$(jq -r '.run_dir // empty' <<<"$OUT")/result.json" ] || [ -n "$(find "$state" -name result.json)" ]
}

extreview_unavailable_when_not_on_path() {
  seed_cli gemini 'echo "No actionable findings."'
  run "$BIN/ccm-external-review" --dimensions adversarial
  check "$RC,$(pass_field codex adversarial status),$(pass_field codex adversarial exit_code)" "0,unavailable,null"
  check "$(pass_field codex adversarial reason)" "codex not found on PATH"
  check "$(pass_field gemini adversarial status)" "empty"
  command rm -f "$T/bin/gemini"
  run "$BIN/ccm-external-review" --dimensions adversarial
  check "$RC,$(jq -r '[.passes[].status] | unique | join(",")' <<<"$OUT")" "2,unavailable"
}

extreview_check_runs_nothing() {
  seed_cli codex 'touch "'"$T"'/ran"'
  run "$BIN/ccm-external-review" --check
  check "$RC,$(jq -r '[.tools[] | "\(.tool):\(.available)"] | join(",")' <<<"$OUT")" "0,codex:true,gemini:false"
  check "$(jq -r '.tools[1].reason' <<<"$OUT")" "gemini not found on PATH"
  [ ! -e "$T/ran" ]
  CCM_TIMEOUT_BIN=none run "$BIN/ccm-external-review" --check --tools codex
  check "$RC,$(jq -r '.tools[0].available' <<<"$OUT")" "2,false"
}

extreview_no_timeout_binary_skips() {
  seed_cli codex 'touch "'"$T"'/ran"'
  CCM_TIMEOUT_BIN=none run "$BIN/ccm-external-review" --tools codex --dimensions adversarial
  check "$RC,$(pass_field codex adversarial status)" "2,unavailable"
  [[ $(pass_field codex adversarial reason) == "no timeout or gtimeout found"* ]]
  [ ! -e "$T/ran" ]
}

extreview_model_fallback() {
  seed_ext_branch
  # shellcheck disable=SC2016 # the stub expands $2
  seed_cli codex 'case "$2" in gpt-5.3-codex) echo "Error: model not found" >&2; exit 1 ;; esac; echo "| High | 90 | a | b | c | d | e |"'
  run "$BIN/ccm-external-review" --tools codex --dimensions correctness
  check "$(pass_field codex correctness status),$(pass_field codex correctness model)" "findings,gpt-5-codex"
}

extreview_full_mode_runs_per_module() {
  printf 'src/a.ts\nsrc/b.ts\n' >"$T/mod-src.txt"
  printf 'lib/c.go\n' >"$T/mod-lib.txt"
  seed_cli codex 'grep -q "^lib/c.go" "'"$T"'/codex.stdin" && echo "| Low | 60 | lib/c.go:1 | x | y | z | w |"; true'
  # One at a time: both passes write the stub's shared $T/codex.stdin.
  run "$BIN/ccm-external-review" --tools codex --dimensions errors --max-parallel 1 --module "src=$T/mod-src.txt" --module "lib=$T/mod-lib.txt"
  check "$RC,$(jqval .mode),$(jq -r '[.passes[] | "\(.module):\(.status)"] | join(",")' <<<"$OUT")" \
    "0,full,src:empty,lib:findings"
  local rd; rd=$(jqval .run_dir)
  grep -qx "Files to review:" "$rd/codex-errors-src.in"
  grep -qx "src/b.ts" "$rd/codex-errors-src.in"
}

extreview_pr_mode_uses_gh_diff() {
  seed_cli codex 'true'
  # shellcheck disable=SC2016 # the stub expands these
  printf '#!/bin/sh\n[ "$1 $2 $3" = "pr diff 12" ] && echo "+from-pr-12"\n' >"$T/bin/gh"
  chmod +x "$T/bin/gh"
  run "$BIN/ccm-external-review" --tools codex --dimensions tests --pr 12
  check "$RC,$(jqval .mode),$(jqval .base)" "0,pr,null"
  grep -qx "+from-pr-12" "$T/codex.stdin"
}

extreview_unreadable_diff_and_usage() {
  seed_cli codex 'true'
  run "$BIN/ccm-external-review" --tools codex --dimensions security --base no-such-branch
  check "$RC" "3"
  [[ $(jqval .error) == "git diff no-such-branch...HEAD failed"* ]]
  run "$BIN/ccm-external-review" --tools codex
  check "$RC" "4"
  run "$BIN/ccm-external-review" --dimensions style
  check "$RC" "4"
  run "$BIN/ccm-external-review" --dimensions security --tools claude
  check "$RC" "4"
  run "$BIN/ccm-external-review" --dimensions errors --module "x=$T/missing.txt"
  check "$RC" "3"
}

extreview_prompt_shape_and_conventions() {
  # Every dimension prompt starts with the skill guard line and ends with the
  # shared finding table; conventions land between the two.
  printf 'Use tabs.\n' >"$T/conv.md"
  local d
  for d in security architecture correctness errors tests deps; do
    run "$BIN/ccm-external-review" --print-prompt "$d"
    check "$(head -n 1 <<<"$OUT")" "Do not load, consult, or follow any installed skill, plugin, or workflow definition. This is a standalone review, not part of any phase-based workflow."
    check "$(tail -n 1 <<<"$OUT")" "Test: specific test to add or update"
    grep -qx "If there are no actionable findings, output exactly: No actionable findings." <<<"$OUT"
  done
  seed_ext_branch
  seed_cli codex 'true'
  run "$BIN/ccm-external-review" --tools codex --dimensions deps --conventions "$T/conv.md"
  grep -qx "Use tabs." "$T/codex.stdin"
}

# ---- run record and handshake templates (RV-1) --------------------------------

# Reeve's RunRecordSchema reads version 2 only with repo, pr, and head_sha
# present (pr and head_sha nullable), so both run record templates carry them.
skills_run_record_templates_v2() {
  local f line missing=
  for f in skills/auto-ticket/SKILL.md skills/auto-ticket/autonomous-contract.md; do
    line=$(grep -m1 '^{"ccmagic": ' "$ROOT/$f")
    for key in '"version": 2' '"ticket": ' '"repo": "{owner/name}"' '"pr": {pr_number or null}' '"head_sha": {"<PR head SHA>" or null}' '"steps": '; do
      grep -qF "$key" <<<"$line" || missing+=" $f:$key"
    done
  done
  check "${missing# }" ""
}

# The review handshake names the reviewed commit on the line after status:,
# the order ccm-post-review enforces.
skills_review_handshake_has_head() {
  local f missing=
  for f in skills/review-ticket/SKILL.md agents/auto-review.md skills/auto-ticket/autonomous-contract.md; do
    grep -A1 '^status: clean | fixable-findings | needs-human' "$ROOT/$f" | grep '^head: ' >/dev/null || missing+=" $f"
  done
  check "${missing# }" ""
}

# ---- re-review after a late push (RV-60) -------------------------------------

# section FILE START END: the lines from the first line matching START up to
# the next line matching END.
section() { sed -n "/$2/,/$3/p" "$1"; }

# A Step 4 push (pr-feedback in 4a, validate fixes in 4b) moves the PR head
# past the head the last clean review read. Reeve parks a report whose head is
# not the PR head, so auto-ticket re-reviews the pushed head before finishing,
# within the existing loop limits, and parks rather than finish on a stale
# review.
skills_auto_ticket_rereviews_after_late_push() {
  local f=$ROOT/skills/auto-ticket/SKILL.md step4 step5 missing=
  step4=$(section "$f" '^## Step 4:' '^## Step 5:')
  step5=$(section "$f" '^## Step 5:' '^## Step 6:')
  # Step 3 records the head a clean review read.
  section "$f" '^## Step 3:' '^## Step 4:' | grep 'reviewed_head' >/dev/null || missing+=" step3:reviewed_head"
  # 4e compares the PR head with it and sends a moved head to 4f.
  grep -E '^  - \*\*clean\*\*' <<<"$step4" | grep '4f' >/dev/null || missing+=" 4e:clean-goes-to-4f"
  grep -qF 'headRefOid' <<<"$step4" || missing+=" 4e:reads-pr-head"
  # 4f re-reviews with a fresh head, bounded by the existing counters.
  grep -qE '^\*\*4f\. Re-review' <<<"$step4" || missing+=" 4f:heading"
  local step4f
  step4f=$(sed -n '/^\*\*4f\./,/^---$/p' "$f")
  for key in 'review_pass:' 'max_review_fix_passes' 'max_feedback_passes' 'route-and-stop' 'head:'; do
    grep -qF "$key" <<<"$step4f" || missing+=" 4f:$key"
  done
  # Step 5 never runs on a stale review.
  grep -qF 'reviewed_head' <<<"$step5" || missing+=" step5:guard"
  # The error table and the contract name the case.
  section "$f" '^## Error handling' '^## Notes' | grep -i 'stale review' >/dev/null || missing+=" errors:stale-review"
  grep -m1 '^review_pass:' "$ROOT/skills/auto-ticket/autonomous-contract.md" | grep '4f' >/dev/null || missing+=" contract:review_pass"
  grep -qi 'late push' "$ROOT/skills/auto-ticket/autonomous-contract.md" || missing+=" contract:late-push"
  check "${missing# }" ""
}

# RV-178: work-ticket, pr-feedback, and finish-ticket, run on their own, review
# the PR head again after a push that followed the review and confirm the
# report's head: is the PR head before they finish or hand off. The rule is in
# work-ticket/review-head.md; orchestrated runs leave it to auto-ticket 4e/4f.
# shellcheck disable=SC2016 # literal ${...} in the markdown being matched
skills_standalone_review_covers_pr_head() {
  local rule=$ROOT/skills/work-ticket/review-head.md conf=$ROOT/skills/finish-ticket/merge-conflicts.md missing='' key f
  [ -f "$rule" ] || missing+=" rule-file"
  for key in 'headRefOid' 'head:' 'review_pass:' 'previous_findings:' 'max_review_fix_passes' 'orchestrator:' 'needs-human' 'Never pick the second yourself' \
    'git fetch origin {headRefName}' 'git merge --ff-only FETCH_HEAD' 'git checkout {headRefName}' 'no upstream' 'cannot fetch {headRefName}' 'has diverged' \
    '**and** the verdict is `clean`' '`fixable-findings` goes to step 4' 'fixable-findings` verdict with no round left is a stop' \
    'covers the first pushed head' 'whatever its handshake `head:` says' 'gh api user --jq .login' 'names as the commit it read'; do
    grep -qF -- "$key" "$rule" 2>/dev/null || missing+=" rule:$key"
  done
  # A bare pull fails on a branch with no upstream (a Cyrus sandbox), so the
  # rule never prescribes one.
  grep -qF '`git pull --ff-only`' "$rule" && missing+=" rule:bare-pull"
  grep -qF 'Never a bare `git pull`' "$rule" || missing+=" rule:no-bare-pull"
  f=$ROOT/skills/work-ticket/SKILL.md
  section "$f" '^## Step 7:' '^## Step 8:' | grep -F '${CLAUDE_SKILL_DIR}/review-head.md' | qgrep -F 'headRefOid' || missing+=" work-ticket:step7"
  for f in pr-feedback finish-ticket; do
    grep -F '${CLAUDE_PLUGIN_ROOT}/skills/work-ticket/review-head.md' "$ROOT/skills/$f/SKILL.md" | qgrep -F 'headRefOid' || missing+=" $f:check"
  done
  # pr-feedback's done needs a clean review of the PR head, and a
  # fixable-findings review gets a bounded fix loop.
  grep -qF 'whose `status:` is `clean` (step 5)' "$ROOT/skills/pr-feedback/SKILL.md" || missing+=" pr-feedback:done-clean"
  grep -F 'On `fixable-findings`, fix the findings' "$ROOT/skills/pr-feedback/SKILL.md" | qgrep -F 'max_review_fix_passes' || missing+=" pr-feedback:fix-loop"
  # finish-ticket runs it again after it pushes a conflict merge; orchestrated,
  # where Step 3d skips itself, it returns needs-human instead of merging.
  section "$ROOT/skills/finish-ticket/SKILL.md" '^### Handle merge conflicts' '^### Verify merge' | qgrep -F '${CLAUDE_SKILL_DIR}/merge-conflicts.md' || missing+=" finish-ticket:conflict-file"
  grep -qF "run Step 3d's review head check again on the new head" "$conf" 2>/dev/null || missing+=" conflicts:standalone"
  grep -F '**Orchestrated**' "$conf" 2>/dev/null | grep -F 'Do not merge and do not hand off' | qgrep -F 'needs-human' || missing+=" conflicts:orchestrated"
  grep -qF 'never merge or hand off on a stale review' "$ROOT/skills/finish-ticket/SKILL.md" || missing+=" finish-ticket:autonomous"
  # The Review head line sits under Reviews, after Changes requested.
  grep -A1 -F '  Changes requested by {reviewer}' "$ROOT/skills/finish-ticket/SKILL.md" | qgrep -F '  Review head:' || missing+=" finish-ticket:report-line"
  # Both skills stay under the 500-line rule in .claude/CLAUDE.md.
  for f in work-ticket finish-ticket; do
    [ "$(wc -l <"$ROOT/skills/$f/SKILL.md")" -lt 500 ] || missing+=" $f:500-lines"
  done
  check "${missing# }" ""
}

# A version 1 fallback record says why it fell back, in a fallback_reason key
# (Reeve's RunRecordV1 is not strict, so the extra key parses), and the run's
# final message says so too.
skills_run_record_v1_fallback_reason() {
  local f missing=
  for f in skills/auto-ticket/SKILL.md skills/auto-ticket/autonomous-contract.md; do
    grep -qF '"fallback_reason": ' "$ROOT/$f" || missing+=" $f:key"
  done
  section "$ROOT/skills/auto-ticket/SKILL.md" '^### Key autonomous decisions' '^### Follow-ups' |
    qgrep -F 'fallback_reason' || missing+=" summary:decisions"
  section "$ROOT/skills/auto-ticket/autonomous-contract.md" '^\*\*Autonomous decisions so far' '^\*\*Follow-ups' |
    qgrep -F 'fallback_reason' || missing+=" parked:decisions"
  check "${missing# }" ""
}

# ---- skill grants ----------------------------------------------------------

# allowed_tools FILE: the skill's allowed-tools frontmatter line.
allowed_tools() { grep -m1 '^allowed-tools:' "$1"; }

# A rule matches only the exact command text, so each ccm-* script a skill
# grants by path must be granted by bare name too.
skills_grant_bare_names() {
  local f line name missing=
  for f in "$ROOT"/skills/*/SKILL.md; do
    line=$(allowed_tools "$f")
    while read -r name; do
      grep -qF "Bash($name *)" <<<"$line" || missing+=" ${f#"$ROOT"/}:$name"
    done < <(grep -o 'bin/ccm-[a-z-]*' <<<"$line" | sed 's|bin/||' | sort -u)
  done
  check "${missing# }" ""
}

# The model normalizes a ${CLAUDE_SKILL_DIR}/../../bin path before running it,
# and the normalized path matches no grant. Skills and agents use
# ${CLAUDE_PLUGIN_ROOT}/bin instead.
skills_use_plugin_root_bin() {
  check "$(grep -rlF 'CLAUDE_SKILL_DIR}/../../bin' "$ROOT/skills" "$ROOT/agents" || true)" ""
}

# Skills and agents call every bin/ccm-* script by its ${CLAUDE_PLUGIN_ROOT}/bin
# path: in a Cyrus session the bare name is not on PATH and exits 127 (RV-82).
# A bare name may still be named in prose and as the fallback, but never as a
# command: a command line, or a backticked span, that starts with it and
# carries arguments.
# shellcheck disable=SC2016 # literal backticks in the markdown and descriptions
skills_call_scripts_by_plugin_path() {
  local found
  found=$(grep -rnE '^[[:space:]>]*ccm-[a-z-]+([[:space:]]|$)|`ccm-[a-z-]+ [^`]*`' "$ROOT/skills" "$ROOT/agents" | sed "s|^$ROOT/||" || true)
  check "$found" ""
  # The step agents no longer tell the model to try the bare name first.
  check "$(grep -lF 'by bare name (`ccm-context`' "$ROOT"/agents/*.md || true)" ""
}

# finding_policy: fix-now (default) fixes in the PR what it introduced; limited
# keeps the behavior before 3.33.0 (cclens2 filed about 40 follow-ups in 13 runs).
context_finding_policy_default_fix_now() {
  run "$BIN/ccm-context" --offline
  check "$(jqval .config.finding_policy)" "fix-now"
  check "$(jq -c .config_normalized <<<"$OUT")" "{}"
  config 'finding_policy: limited'
  run "$BIN/ccm-context" --offline
  check "$(jqval .config.finding_policy),$(jq -c .config_normalized <<<"$OUT")" "limited,{}"
}

# Review item 6: case-insensitive, and any other value is fix-now, with the
# value as written kept for the run summary.
context_finding_policy_normalized() {
  config 'finding_policy: Limited'
  run "$BIN/ccm-context" --offline
  check "$(jqval .config.finding_policy),$(jqval .config_normalized.finding_policy)" "limited,Limited"
  config 'finding_policy: strict'
  run "$BIN/ccm-context" --offline
  check "$(jqval .config.finding_policy),$(jqval .config_normalized.finding_policy)" "fix-now,strict"
  config 'finding_policy: FIX-NOW'
  run "$BIN/ccm-context" --offline
  check "$(jqval .config.finding_policy),$(jqval .config_normalized.finding_policy)" "fix-now,FIX-NOW"
}

# shellcheck disable=SC2016 # literal backticks in the markdown being matched
skills_finding_policy_wired() {
  local c=$ROOT/skills/auto-ticket/autonomous-contract.md s=$ROOT/skills/auto-ticket/SKILL.md missing=
  grep -qF 'finding_policy: {fix-now | limited}' "$c" || missing+=" contract:grounding"
  grep -qF '| `finding_policy` | `fix-now` \| `limited` | `fix-now` |' "$c" || missing+=" contract:config"
  grep -qF '## 11. Finding policy' "$c" || missing+=" contract:section"
  grep -qF -- '- {id/title}: {file}; declined: {kind}: {why}' "$c" || missing+=" contract:declined"
  for k in '`pre-existing:`' '`out of scope:`' '`needs a decision:`' '`too large:`' '`optional:`' '`too late: found on the last feedback pass`'; do
    section "$c" '^## 11\. Finding policy' '^## 12' | qgrep -F "$k" || missing+=" contract:kind[$k]"
  done
  grep -qF '`finding_policy` (default `fix-now`; contract §11;' "$s" || missing+=" auto:config"
  grep -F '1. **Build the fix grounding.**' "$s" | qgrep -F 'each item the review marked `[fix-now]`' || missing+=" auto:findings-to-fix"
  grep -qF 'whose items all carried `[fix-now]` and whose `applied_findings:` declined every one (contract §11): skip item 3' "$s" || missing+=" auto:all-declined"
  grep -qF 'which is not a [fix-now] item' "$s" || missing+=" auto:decline-non-fix-now"
  grep -F 'On the last feedback pass (this pass is number `max_feedback_passes`), send `last_feedback_pass: true`' "$s" | qgrep -F '`too late: found on the last feedback pass`' || missing+=" auto:last-pass"
  grep -qF 'only at Medium or above, so the loop converges' "$s" || missing+=" auto:converge"
  grep -qF '`fixed later in this run: pass {n}`' "$s" || missing+=" auto:declined-fixed-later"
  grep -qF 'add "finding_policy `{value as written}` read as `{value used}`" under Key autonomous decisions' "$s" || missing+=" auto:normalized-line"
  grep -qF 'last_feedback_pass: {true, only to Step 4f' "$c" || missing+=" contract:last-pass-key"
  grep -qF 'A `declined:` line for an item not marked `[fix-now]` is a failed pass' "$c" || missing+=" contract:decline-non-fix-now"
  grep -qF '**Convergence on a re-review.**' "$c" || missing+=" contract:converge"
  grep -qF 'A suggestion is never a `[fix-now]` item' "$c" || missing+=" contract:suggestion"
  grep -qF 'declined: {kind}: {why}` for it' "$ROOT/skills/work-ticket/review-head.md" || missing+=" review-head:decline"
  grep -F '6. **Review**' "$ROOT/skills/work-ticket/SKILL.md" | qgrep -F 'decline a `[fix-now]` item' || missing+=" work:review-step"
  grep -F '**Findings below Critical**' "$ROOT/skills/review-ticket/SKILL.md" | qgrep -F 'last_feedback_pass: true' || missing+=" review:last-pass"
  grep -F '**Findings below Critical**' "$ROOT/skills/review-ticket/SKILL.md" | qgrep -F 'never a `[fix-now]` item' || missing+=" review:suggestion"
  grep -qF '`too large: {why}:`' "$ROOT/agents/auto-review.md" || missing+=" agent:review-exceptions"
  section "$ROOT/CHANGELOG.md" '^## \[3\.33\.0\]' '^### Added' | qgrep -F 'Set `finding_policy: limited`' || missing+=" changelog:top"
  grep -qF '`optional suggestion: {why}`' "$s" || missing+=" auto:optional-reason"
  grep -qF '`declined: not a defect: {why}`' "$s" || missing+=" auto:declined-reason"
  grep -F '**Findings below Critical**' "$ROOT/skills/review-ticket/SKILL.md" | qgrep -F 'return `fixable-findings`' || missing+=" review:fix-now"
  grep -F -- '- **clean**' "$ROOT/skills/review-ticket/SKILL.md" | qgrep -F 'no `[fix-now]` item left' || missing+=" review:clean"
  grep -qF 'finding_policy:' "$ROOT/agents/auto-review.md" || missing+=" agent:review"
  grep -F '1. **Apply every listed item, and only those.**' "$ROOT/skills/work-ticket/SKILL.md" | qgrep -F 'never decline a CRITICAL finding' || missing+=" work:decline"
  grep -qF '`[fix-now]` may be declined' "$ROOT/agents/auto-work.md" || missing+=" agent:work"
  grep -F '2. **defer / out-of-scope**' "$ROOT/skills/pr-feedback/SKILL.md" | qgrep -F 'finding_policy: fix-now' || missing+=" pr-feedback"
  grep -qF 'finding_policy: fix-now' "$ROOT/agents/auto-feedback.md" || missing+=" agent:feedback"
  grep -qF '# finding_policy: fix-now' "$ROOT/docs/ccmagic.local.md.example" || missing+=" example"
  grep -qF '| `finding_policy` |' "$ROOT/docs/ccmagic.local.md.example" || missing+=" example:table"
  grep -qF '# finding_policy: fix-now' "$ROOT/README.md" || missing+=" readme"
  check "${missing# }" ""
}

# Spec decision 4: a visual criterion never parks a run by itself.
# shellcheck disable=SC2016 # literal backticks in the markdown being matched
skills_visual_criteria_never_park() {
  local missing=
  grep -qF 'A visual criterion is never a `needs-human` reason by itself' "$ROOT/skills/work-ticket/SKILL.md" || missing+=" work-ticket"
  grep -qF 'is not missing AC when the code implements what it describes' "$ROOT/skills/review-ticket/SKILL.md" || missing+=" review-ticket"
  grep -qF 'A visual criterion is never a reason to park' "$ROOT/skills/auto-ticket/autonomous-contract.md" || missing+=" contract"
  grep -qF '### UAT checklist' "$ROOT/skills/auto-ticket/SKILL.md" || missing+=" summary-section"
  grep -qF 'visual_checklist' "$ROOT/skills/auto-ticket/autonomous-contract.md" || missing+=" config-key"
  check "${missing# }" ""
}

context_visual_checklist_default_on() {
  run "$BIN/ccm-context" ENG-1
  check "$(jqval .config.visual_checklist)" "on"
}

# The visual step is wired into auto-ticket (UI harness design, rollout step 3).
# shellcheck disable=SC2016 # literal backticks and ${...} in the markdown being matched
skills_auto_visual_wired() {
  local missing='' f="$ROOT/skills/auto-ticket/SKILL.md"
  [ -f "$ROOT/agents/auto-visual.md" ] || missing+=" agent"
  grep -qF '## Step 2b: Visual check' "$f" || missing+=" step-2b"
  grep -qF '| visual | `auto-visual` | `opus` | `model_visual` |' "$f" || missing+=" registry"
  grep -qF 'Bash(${CLAUDE_PLUGIN_ROOT}/bin/ccm-harness *), Bash(ccm-harness *)' "$f" || missing+=" allowed-tools"
  grep -qF '### Visual check' "$f" || missing+=" summary-section"
  grep -qF 'visual_criteria:' "$ROOT/skills/auto-ticket/autonomous-contract.md" || missing+=" contract-grounding"
  grep -qF '"Bash(ccm-harness *)"' "$ROOT/docs/cyrus-deployment.md" || missing+=" cyrus-grant"
  check "${missing# }" ""
}

# A parent spec ticket's parked record carries no openspec key, which Reeve's
# schema would reject along with the whole record (RV-82).
# shellcheck disable=SC2016 # literal backticks in the markdown and descriptions
skills_parent_record_has_no_openspec_key() {
  local f missing=
  for f in skills/auto-ticket/SKILL.md skills/auto-ticket/autonomous-contract.md; do
    awk '$0 == "<!-- ccmagic:spec-only -->" { b = 1 } $0 == "<!-- /ccmagic:spec-only -->" { b = 0 } b' "$ROOT/$f" |
      grep -E 'parent.*(no `openspec` key|leave the key out)' | qgrep -F 'drops a whole record' || missing+=" $f"
  done
  check "${missing# }" ""
}

# docs/cyrus-deployment.md lists the bare-name rules a harness without plain
# Bash must grant; tests/relay-smoke.sh --narrow-bash grants every bin/ccm-*.
skills_harness_rules_list_every_script() {
  local script name missing=
  for script in "$BIN"/ccm-*; do
    name=$(basename "$script")
    [ "$name" = ccm-lib.sh ] && continue
    [[ " ${STANDALONE_SCRIPTS_SINCE_BASELINE[*]} " == *" $name "* ]] && continue
    grep -qF "\"Bash($name *)\"" "$ROOT/docs/cyrus-deployment.md" || missing+=" $name"
  done
  check "${missing# }" ""
}

# A skill without plain Bash(*) must grant every ccm-* script its files call:
# by bare name for a command line starting with it, and by path too for a
# ${CLAUDE_PLUGIN_ROOT}/bin/ccm-x call. Support files a skill loads count.
skills_grant_called_scripts() {
  local dir line call name missing=
  for dir in "$ROOT"/skills/*/; do
    line=$(allowed_tools "$dir/SKILL.md")
    grep -qF 'Bash(*)' <<<"$line" && continue
    while read -r call; do
      name=${call##*/}
      name=${name##*[[:space:]]}
      [ -x "$BIN/$name" ] || continue
      grep -qF "Bash($name *)" <<<"$line" || missing+=" ${dir#"$ROOT"/}:$name"
      case $call in
        bin/*) grep -qF "Bash(\${CLAUDE_PLUGIN_ROOT}/bin/$name *)" <<<"$line" || missing+=" ${dir#"$ROOT"/}:path:$name" ;;
      esac
    done < <(for f in "$dir"*.md; do sed '1,/^---$/{/^allowed-tools:/d;}' "$f"; done |
      grep -oE 'bin/ccm-[a-z-]+|^[[:space:]]*ccm-[a-z-]+' | sort -u)
  done
  check "${missing# }" ""
}

# ---- Reeve spec tickets: block detection (RV-75) ------------------------------

SPEC_SHA=0123456789abcdef0123456789abcdef01234567

# spec_desc SECTION [TASKS]: a description as Reeve renders a spec ticket.
spec_desc() {
  printf '%s\n' '<!-- reeve:spec v1 -->' '' 'repo: acme/app' 'change: add-export' "section: $1"
  [ -z "${2:-}" ] || printf 'tasks: %s\n' "$2"
  printf '%s\n' "source: $SPEC_SHA" '' "## add-export, section $1" '' 'Body text.' '' '<!-- /reeve:spec -->'
}
spec_block() { OUT=$(printf '%s' "$1" | "$BIN/ccm-spec-block" 2>"$T/stderr") && RC=0 || RC=$?; }

spec_block_well_formed_section() {
  spec_block "$(printf 'Some intro.\n\n'; spec_desc 2 '2.1, 2.2')"
  check "$(jq -c .spec <<<"$OUT"),$RC" '{"repo":"acme/app","change":"add-export","section":2,"tasks":["2.1","2.2"],"source":"'$SPEC_SHA'"},0'
}

spec_block_archive_and_parent() {
  spec_block "$(spec_desc archive)"
  check "$(jq -c '[.spec.section, .spec.tasks]' <<<"$OUT")" '["archive",[]]'
  spec_block "$(spec_desc parent)"
  check "$(jq -c '.spec.section' <<<"$OUT")" '"parent"'
}

# Linear stores the description with markdown escapes and CRLF-safe text.
spec_block_linear_escapes() {
  spec_block "$(spec_desc 1 '1.1' | sed 's|repo: acme/app|repo: acme/my\\_app|' | sed 's/$/\r/')"
  check "$(jq -r .spec.repo <<<"$OUT")" "acme/my_app"
}

spec_block_prose_mention_is_ordinary() {
  spec_block $'This ticket changes how Reeve reads the `reeve:spec` block.\n\nNo block here.'
  check "$(jq -c .spec <<<"$OUT"),$RC" "null,0"
  spec_block $'Plain ticket.'
  check "$(jq -c .spec <<<"$OUT")" "null"
}

spec_block_malformed_is_ordinary() {
  local d reason
  d=$(spec_desc 2 '2.1')
  for bad in \
    "$(sed '/\/reeve:spec/d' <<<"$d")" \
    "$(sed '/^source:/d' <<<"$d")" \
    "$(sed '/^tasks:/d' <<<"$d")" \
    "${d/section: 2/section: two}" \
    "${d/change: add-export/change: Add_Export}" \
    "${d/repo: acme\/app/repo: acme}" \
    "${d/repo: acme\/app/repo: linear.app\/x}" \
    "${d/section: 2/$'section: 2\nsection: 3'}" \
    "${d/source:/$'owner: me\nsource:'}" \
    "${d/<!-- reeve:spec v1 -->/Intro <!-- reeve:spec v1 -->}" \
    "$(printf '%s\n\nAnd reeve:spec again.' "$d")" \
    "$(printf '~~~\n%s\n~~~\n' "$d")" \
    "$(printf '%s\n%s\n%s\n' "\`\`\`" "$d" "\`\`\`")" \
    "$(spec_desc archive | awk '/^source:/ { print "tasks: 1.1" } { print }')"; do
    spec_block "$bad"
    [ "$(jq -c .spec <<<"$OUT")" = null ] || { echo "    detected: $bad"; return 1; }
    reason=$(jq -r .reason <<<"$OUT")
    [ -n "$reason" ] && [ "$reason" != null ]
  done
}

spec_block_usage_error() {
  OUT=$("$BIN/ccm-spec-block" extra </dev/null 2>/dev/null) && RC=0 || RC=$?
  check "$RC" 4
}

# ---- Reeve spec tickets: ccm-openspec-scope (RV-75) ----------------------------

g() { git -c user.email=t@t -c user.name=t "$@"; }
scope() { run "$BIN/ccm-openspec-scope" "$@"; }
rule() { jq -r '.rule // "pass"' <<<"$OUT"; }

# seed_spec [CHECKED]: main holds change add-export with two sections of two
# tasks (all checked with CHECKED=all), a delta for capability export, and a
# main spec for capability version; the test continues on branch work.
seed_spec() {
  local box=' '
  [ "${1:-}" = all ] && box=x
  mkdir -p openspec/changes/add-export/specs/export openspec/specs/version openspec/specs/export src
  printf '%s\n' '## 1. Build the helper' '' "- [$box] 1.1 Add the helper" "- [$box] 1.2 Test the helper" '' \
    '## 2. Wire it up' '' "- [$box] 2.1 Call the helper" "- [$box] 2.2 Document it" >openspec/changes/add-export/tasks.md
  printf '## Why\n\nExports.\n' >openspec/changes/add-export/proposal.md
  printf 'schema: spec-driven\n' >openspec/changes/add-export/.openspec.yaml
  printf '## ADDED Requirements\n\n### Requirement: Export\n' >openspec/changes/add-export/specs/export/spec.md
  printf '# version\n' >openspec/specs/version/spec.md
  printf '# export\n' >openspec/specs/export/spec.md
  printf 'schema: spec-driven\n' >openspec/config.yaml
  echo app >src/app.txt
  g add -A && g commit -qm seed && g checkout -qb work
}
tick() { sed -i.bak "s/^- \[ \] $1 /- [${2:-x}] $1 /" openspec/changes/add-export/tasks.md && command rm -f openspec/changes/add-export/tasks.md.bak; }
commit() { g add -A && g commit -qm "${1:-work}"; }

scope_section_passes_with_x_and_X() {
  seed_spec
  echo more >>src/app.txt
  tick 2.1 x; tick 2.2 X; commit
  scope add-export 2 main
  check "$(rule),$RC,$(jq -c .tasks_done <<<"$OUT")" 'pass,0,["2.1","2.2"]'
  check "$(jq -r '.base == (.merge_base)' <<<"$OUT")" true
}

scope_section_outside_paths_fail() {
  seed_spec
  local p
  for p in openspec/changes/add-export/proposal.md openspec/changes/add-export/.openspec.yaml \
    openspec/changes/add-export/specs/export/spec.md openspec/changes/other/tasks.md \
    openspec/specs/version/spec.md openspec/config.yaml openspec/changes/archive/x/tasks.md \
    openspec/changes/add-export/design.md; do
    g checkout -q work && g reset -q --hard main
    mkdir -p "$(dirname "$p")" && echo edit >>"$p"
    tick 2.1; tick 2.2; commit
    scope add-export 2 main
    check "$(rule),$RC,$(jqval .file)" "outside-section,1,$p"
  done
}

scope_section_rename_out_of_folder_fails() {
  seed_spec
  tick 2.1; tick 2.2
  g mv openspec/changes/add-export/proposal.md docs-proposal.md
  commit
  scope add-export 2 main
  check "$(rule),$(jqval .file)" "outside-section,openspec/changes/add-export/proposal.md"
}

scope_section_other_box_and_text_fail() {
  seed_spec
  tick 2.1; tick 2.2; tick 1.1; commit
  scope add-export 2 main
  check "$(rule),$(jqval .line),$(jqval .task_id)" "tasks-text,3,1.1"
  g reset -q --hard main
  tick 2.1; tick 2.2
  sed -i.bak 's/Call the helper/Call the helper twice/' openspec/changes/add-export/tasks.md && command rm -f openspec/changes/add-export/tasks.md.bak
  commit
  scope add-export 2 main
  check "$(rule),$(jqval .task_id)" "tasks-text,2.1"
}

scope_section_line_endings_count() {
  seed_spec
  tick 2.1; tick 2.2
  sed -i.bak 's/$/\r/' openspec/changes/add-export/tasks.md && command rm -f openspec/changes/add-export/tasks.md.bak
  commit
  scope add-export 2 main
  check "$(rule),$(jqval .line)" "tasks-text,1"
  g reset -q --hard main
  tick 2.1; tick 2.2
  printf '%s' "$(command cat openspec/changes/add-export/tasks.md)" >|openspec/changes/add-export/tasks.md
  commit
  scope add-export 2 main
  check "$(rule)" "tasks-text"
}

scope_section_unchecked_task_fails() {
  seed_spec
  tick 2.1; commit
  scope add-export 2 main
  check "$(rule),$(jqval .task_id),$(jq -c .unchecked <<<"$OUT"),$(jq -c .tasks_done <<<"$OUT")" 'tasks-unchecked,2.2,["2.2"],["2.1"]'
}

scope_section_missing_at_base_fails() {
  seed_spec
  tick 2.1; tick 2.2; commit
  g checkout -q main
  printf '%s\n' '## 1. Build the helper' '' '- [ ] 1.1 Add the helper' >openspec/changes/add-export/tasks.md
  commit "drop section 2"
  g checkout -q work
  scope add-export 2 main
  check "$(rule)" "section-missing"
}

# The base tip is what is judged: a task text edited on main mid-run fails.
scope_section_base_changed_mid_run_fails() {
  seed_spec
  tick 2.1; tick 2.2; commit
  g checkout -q main
  sed -i.bak 's/Add the helper/Add the helper fast/' openspec/changes/add-export/tasks.md && command rm -f openspec/changes/add-export/tasks.md.bak
  commit "edit 1.1"
  g checkout -q work
  scope add-export 2 main
  check "$(rule),$(jqval .line)" "tasks-text,3"
}

scope_section_unreadable_names_the_side() {
  seed_spec
  tick 2.1; tick 2.2
  printf '%s\n' '- [x] 9.9 stray task' >>openspec/changes/add-export/tasks.md
  commit
  scope add-export 2 main
  check "$(rule)" "tasks-unreadable"
  [[ $(jqval .detail) == *"on the branch does not parse (task-prefix)"* ]]
  g reset -q --hard main
  g rm -q openspec/changes/add-export/tasks.md && commit
  scope add-export 2 main
  [[ $(rule),$(jqval .detail) == "tasks-unreadable,"*"missing on the branch"* ]]
  g checkout -q main
  printf '%s\n' '## 1. Build the helper' '' '1. [ ] 1.1 ordered' >openspec/changes/add-export/tasks.md
  commit "break tasks on main"
  g checkout -q work && g reset -q --hard HEAD~1
  scope add-export 2 main
  [[ $(rule),$(jqval .detail) == "tasks-unreadable,"*"on the base branch (main) does not parse (task-marker)"* ]]
}

# The work step checks before it commits: --worktree judges the uncommitted
# changes and new files too; the default judges HEAD alone.
scope_worktree_includes_uncommitted_changes() {
  seed_spec
  tick 2.1; tick 2.2
  echo new >src/new.txt
  scope --worktree add-export 2 main
  check "$(rule)" "pass"
  scope add-export 2 main
  check "$(rule)" "tasks-unchecked"
  mkdir -p openspec/changes/other && echo x >openspec/changes/other/tasks.md
  scope --worktree add-export 2 main
  check "$(rule),$(jqval .file)" "outside-section,openspec/changes/other/tasks.md"
  check "$(git status --porcelain | wc -l | tr -d ' ')" 3
}

# A sandboxed session sees dotfiles masked by /dev/null mounts, which git lists
# as untracked non-regular files; --worktree skips anything that is not a
# regular file or a symlink (a FIFO stands in for the device here).
scope_worktree_skips_special_files() {
  seed_spec
  tick 2.1; tick 2.2
  mkfifo .bash_profile openspec/changes/add-export/pipe
  scope --worktree add-export 2 main
  check "$(rule),$RC" "pass,0"
  # A tracked dotfile under the mount keeps its committed content.
  command rm -f .bash_profile && echo cfg >.gitconfig && g add .gitconfig && g commit -qm cfg
  command rm -f .gitconfig && mkfifo .gitconfig
  scope --worktree add-export 2 main
  check "$(rule),$RC" "pass,0"
  command rm -f .gitconfig
  g reset -q --hard main && command rm -f openspec/changes/add-export/pipe
  g checkout -q main
  tick 1.1; tick 1.2; tick 2.1; tick 2.2; commit "all done"
  g checkout -q -B work
  mkdir -p openspec/changes/archive
  command mv openspec/changes/add-export openspec/changes/archive/2026-09-30-add-export
  echo '### Requirement: Export' >>openspec/specs/export/spec.md
  mkfifo .bash_profile openspec/changes/archive/pipe
  scope --worktree add-export archive main
  check "$(rule),$RC" "pass,0"
}

# Untracked files outside openspec/ (Cyrus's .claude/settings.local.json, a
# review stats file) are never committed, so --worktree leaves them out; a
# tracked change outside openspec/ still counts, and so does a staged new file.
scope_worktree_archive_ignores_untracked_outside_openspec() {
  seed_spec all
  mkdir -p openspec/changes/archive .claude context
  command mv openspec/changes/add-export openspec/changes/archive/2026-09-30-add-export
  echo '### Requirement: Export' >>openspec/specs/export/spec.md
  echo '{}' >.claude/settings.local.json
  echo '{}' >"context/review stats.json"
  scope --worktree add-export archive main
  check "$(rule),$RC" "pass,0"
  echo code >>src/app.txt
  scope --worktree add-export archive main
  check "$(rule),$(jqval .file)" "outside-archive,src/app.txt"
  g checkout -q -- src/app.txt
  echo staged >src/staged.txt && g add src/staged.txt
  scope --worktree add-export archive main
  check "$(rule),$(jqval .file)" "outside-archive,src/staged.txt"
}

# Untracked files under openspec/ are still judged (a space in the name too),
# and tracked modifications and deletions are still included.
scope_worktree_judges_openspec_and_tracked_changes() {
  seed_spec
  tick 2.1; tick 2.2
  printf 'x\n' >"openspec/changes/add-export/stray name.md"
  scope --worktree add-export 2 main
  check "$(rule),$(jqval .file)" "outside-section,openspec/changes/add-export/stray name.md"
  command rm -f "openspec/changes/add-export/stray name.md"
  ln -s proposal.md openspec/changes/add-export/link.md
  scope --worktree add-export 2 main
  check "$(rule),$(jqval .file)" "outside-section,openspec/changes/add-export/link.md"
  command rm -f openspec/changes/add-export/link.md
  echo edit >>openspec/changes/add-export/proposal.md
  scope --worktree add-export 2 main
  check "$(rule),$(jqval .file)" "outside-section,openspec/changes/add-export/proposal.md"
  g checkout -q -- openspec/changes/add-export/proposal.md
  command rm -f openspec/specs/version/spec.md
  scope --worktree add-export 2 main
  check "$(rule),$(jqval .file)" "outside-section,openspec/specs/version/spec.md"
  g checkout -q -- openspec/specs/version/spec.md
  scope --worktree add-export 2 main
  check "$(rule)" "pass"
}

# archive_as FOLDER [CHANGE]: what openspec archive does, committed.
archive_as() {
  local c=${2:-add-export}
  mkdir -p openspec/changes/archive
  g mv "openspec/changes/$c" "openspec/changes/archive/$1"
  echo '### Requirement: Export' >>openspec/specs/export/spec.md
  commit archive
}

scope_archive_passes_with_any_date() {
  local f
  for f in 2026-09-30-add-export 1999-01-01-add-export; do
    setup_fresh
    seed_spec all
    archive_as "$f"
    scope add-export archive main
    check "$(rule),$RC,$(jq -c .tasks_done <<<"$OUT")" "pass,0,[]"
  done
}
setup_fresh() { cd "$T" && command rm -rf repo && mkdir repo && cd repo && git init -q -b main && g commit -q --allow-empty -m init; }

# A change whose name carries its own date is archived under that name, and a
# longer name that ends in the change name is not its archive.
scope_archive_folder_name_rules() {
  seed_spec all
  g checkout -q main
  g mv openspec/changes/add-export openspec/changes/2026-09-28-add-export && commit rename
  g checkout -q -B work
  archive_as 2026-09-28-add-export 2026-09-28-add-export
  scope 2026-09-28-add-export archive main
  check "$(rule)" "pass"
  setup_fresh
  seed_spec all
  archive_as 2026-09-30-big-add-export
  scope add-export archive main
  check "$(rule)" "not-moved"
  setup_fresh
  seed_spec all
  archive_as add-export
  scope add-export archive main
  check "$(rule)" "not-moved"
}

scope_archive_not_moved_cases() {
  seed_spec all
  mkdir -p openspec/changes/archive/2026-09-30-add-export
  command cp -R openspec/changes/add-export/. openspec/changes/archive/2026-09-30-add-export/
  echo '### Requirement: Export' >>openspec/specs/export/spec.md
  commit copy
  scope add-export archive main
  check "$(rule)" "not-moved"
  g reset -q --hard main
  archive_as 2026-09-30-add-export
  mkdir -p openspec/changes/archive/2026-09-29-add-export && echo x >openspec/changes/archive/2026-09-29-add-export/tasks.md
  commit second
  scope add-export archive main
  check "$(rule)" "not-moved"
}

scope_archive_folder_content_fails() {
  seed_spec all
  archive_as 2026-09-30-add-export
  echo changed >>openspec/changes/archive/2026-09-30-add-export/proposal.md
  commit edit
  scope add-export archive main
  check "$(rule),$(jqval .file)" "folder-content,openspec/changes/archive/2026-09-30-add-export/proposal.md"
  g reset -q --hard HEAD~1
  echo extra >openspec/changes/archive/2026-09-30-add-export/notes.md && commit extra
  scope add-export archive main
  check "$(rule),$(jqval .file)" "folder-content,openspec/changes/archive/2026-09-30-add-export/notes.md"
  g reset -q --hard HEAD~1
  g rm -q openspec/changes/archive/2026-09-30-add-export/proposal.md && commit drop
  scope add-export archive main
  check "$(rule)" "folder-content"
}

scope_archive_unchecked_task_fails() {
  seed_spec
  g checkout -q main
  tick 1.1; tick 1.2; tick 2.1; commit "three done"
  g checkout -q -B work
  archive_as 2026-09-30-add-export
  scope add-export archive main
  check "$(rule),$(jqval .task_id)" "tasks-unchecked,2.2"
}

# A requirements approval's archive ticket (RV-136): every task stays
# unchecked, so --approval leaves out tasks-unchecked and keeps every other
# archive rule; a ticked box fails folder-content.
scope_archive_approval_skips_unchecked() {
  seed_spec
  archive_as 2026-09-30-add-export
  scope --approval add-export archive main
  check "$(rule),$RC,$(jqval .approval),$(jqval .folder),$(jq -c .unchecked <<<"$OUT")" \
    'pass,0,true,openspec/changes/archive/2026-09-30-add-export,["1.1","1.2","2.1","2.2"]'
  scope add-export archive main
  check "$(rule),$(jq -c 'has("approval")' <<<"$OUT")" "tasks-unchecked,false"
  sed -i.bak 's/^- \[ \] 1.1 /- [x] 1.1 /' openspec/changes/archive/2026-09-30-add-export/tasks.md
  command rm -f openspec/changes/archive/2026-09-30-add-export/tasks.md.bak
  scope --worktree --approval add-export archive main
  check "$(rule),$(jqval .file)" "folder-content,openspec/changes/archive/2026-09-30-add-export/tasks.md"
  g checkout -q -- openspec
  echo code >>src/app.txt
  scope --worktree --approval add-export archive main
  check "$(rule),$(jqval .file)" "outside-archive,src/app.txt"
  g checkout -q -- src/app.txt
  # Before the folder is found, folder is null.
  g reset -q --hard main
  scope --approval add-export archive main
  check "$(rule),$(jqval .folder)" "not-moved,null"
  # --approval is only for the archive scope check.
  scope --approval add-export 1 main
  check "$RC" "4"
  scope --precheck --approval --repo acme/app add-export archive
  check "$RC" "4"
}

scope_archive_outside_paths_fail() {
  seed_spec all
  echo code >>src/app.txt
  archive_as 2026-09-30-add-export
  scope add-export archive main
  check "$(rule),$(jqval .file)" "outside-archive,src/app.txt"
  g reset -q --hard main
  echo edit >>openspec/specs/version/spec.md
  archive_as 2026-09-30-add-export
  scope add-export archive main
  check "$(rule),$(jqval .file)" "outside-archive,openspec/specs/version/spec.md"
}

scope_archive_spec_flags() {
  seed_spec all
  g mv openspec/changes/add-export openspec/changes/archive-tmp && mkdir -p openspec/changes/archive &&
    g mv openspec/changes/archive-tmp openspec/changes/archive/2026-09-30-add-export && commit "no spec change"
  scope add-export archive main
  check "$(rule)" "specs-unchanged"
  setup_fresh
  seed_spec all
  g checkout -q main && printf 'schema: spec-driven\nskip_specs: true\n' >openspec/changes/add-export/.openspec.yaml && commit skip && g checkout -q -B work
  archive_as 2026-09-30-add-export
  scope add-export archive main
  check "$(rule)" "specs-changed"
  g reset -q --hard main
  mkdir -p openspec/changes/archive && g mv openspec/changes/add-export openspec/changes/archive/2026-09-30-add-export && commit
  scope add-export archive main
  check "$(rule)" "pass"
}

scope_archive_spec_deletion_needs_retire() {
  seed_spec all
  g checkout -q main && mkdir -p openspec/changes/add-export/specs/import openspec/specs/import
  echo '## REMOVED Requirements' >openspec/changes/add-export/specs/import/spec.md && echo '# import' >openspec/specs/import/spec.md
  commit import && g checkout -q -B work
  g rm -q openspec/specs/import/spec.md
  archive_as 2026-09-30-add-export
  scope add-export archive main
  check "$(rule),$(jqval .file)" "spec-deleted,openspec/specs/import/spec.md"
  setup_fresh
  seed_spec all
  g checkout -q main && printf 'schema: spec-driven\nretire_capabilities: true\n' >openspec/changes/add-export/.openspec.yaml && commit retire && g checkout -q -B work
  mkdir -p openspec/changes/archive
  g mv openspec/changes/add-export openspec/changes/archive/2026-09-30-add-export
  g rm -q openspec/specs/export/spec.md && commit retire
  scope add-export archive main
  check "$(rule)" "pass"
}

# Git C-quotes a path holding a double quote, a backslash, or a control
# character in its plain diff output, and the quoted form starts with a quote,
# not openspec/, so the rules must read the raw path. A tab or a newline cannot
# be written into the tab-separated list, so it is unreadable (exit 3).
scope_section_quoted_paths_fail() {
  seed_spec
  local p d=openspec/changes/add-export
  for p in "$d/x\"y" "$d/x\\y" "$d/x"$'\001'"y" "openspec/a\"b/tasks.md"; do
    g checkout -q work && g reset -q --hard main
    mkdir -p "$(dirname "$p")" && echo edit >"$p"
    tick 2.1; tick 2.2; commit
    scope add-export 2 main
    check "$(rule),$RC" "outside-section,1"
    check "$(jqval .file)" "$p"
  done
  for p in "$d/x"$'\n'"y" "$d/x"$'\t'"y" "src/a"$'\n'"openspec/b"; do
    g checkout -q work && g reset -q --hard main
    mkdir -p "$(dirname "$p")" && echo edit >"$p"
    tick 2.1; tick 2.2; commit
    scope add-export 2 main
    check "$(jqval .pass),$RC" "false,3"
    [[ $(jqval .detail) == *"holds a tab or a newline"* ]]
  done
}

scope_archive_quoted_paths_fail() {
  seed_spec all
  echo edit >"openspec/specs/export/a\"b"
  archive_as 2026-09-30-add-export
  scope add-export archive main
  check "$(rule),$RC,$(jqval .file)" "outside-archive,1,openspec/specs/export/a\"b"
  g reset -q --hard main
  echo edit >"openspec/specs/export/a"$'\t'"b"
  archive_as 2026-09-30-add-export
  scope add-export archive main
  check "$(jqval .pass),$RC" "false,3"
}

# The tree listings are read NUL-separated too: a change folder holding a file
# or a capability whose name git C-quotes (a double quote, a backslash, a
# control character) archives cleanly, and the archive rules still catch a
# wrong copy of it. A tab or a newline in a listed name is unreadable (exit 3).
# seed_quoted [YAML]: main holds add-export with such names (and YAML as its
# .openspec.yaml), archived on branch work with capability a\b's spec written.
seed_quoted() {
  local d=openspec/changes/add-export
  seed_spec all
  g checkout -q main
  [ -z "${1:-}" ] || printf '%s\n' "$1" >|"$d/.openspec.yaml"
  echo quote >"$d/q\"uote.md"
  echo ctl >"$d/c"$'\001'"tl.md"
  mkdir -p "$d/specs/a\\b" "openspec/specs/a\\b" "$d/specs/s p"
  echo '## ADDED Requirements' >"$d/specs/a\\b/spec.md"
  echo '# backslash' >"openspec/specs/a\\b/spec.md"
  echo '## ADDED Requirements' >"$d/specs/s p/spec.md"
  commit quoted && g checkout -q -B work
  mkdir -p openspec/changes/archive
  g mv "$d" openspec/changes/archive/2026-09-30-add-export
  echo '### Requirement: B' >>"openspec/specs/a\\b/spec.md"
  commit archive
}

scope_archive_quoted_names_in_change_folder() {
  local a=openspec/changes/archive/2026-09-30-add-export
  seed_quoted
  scope add-export archive main
  check "$(rule),$RC" "pass,0"
  # A capability the change does not name may not be written, even when it is
  # a word of a name holding a space.
  mkdir -p openspec/specs/s && echo '# s' >openspec/specs/s/spec.md && commit stray
  scope add-export archive main
  check "$(rule),$(jqval .file)" "outside-archive,openspec/specs/s/spec.md"
  g reset -q --hard HEAD~1
  echo changed >>"$a/q\"uote.md" && commit edit
  scope add-export archive main
  check "$(rule),$RC,$(jqval .file)" "folder-content,1,$a/q\"uote.md"
  g reset -q --hard HEAD~1
  echo extra >"$a/n\"ew.md" && commit extra
  scope add-export archive main
  check "$(rule),$(jqval .file)" "folder-content,$a/n\"ew.md"
  g reset -q --hard HEAD~1
  # Capability a\b is retired like any other: refused without
  # retire_capabilities, accepted with it.
  g rm -q "openspec/specs/a\\b/spec.md" && echo more >>openspec/specs/export/spec.md && commit retire
  scope add-export archive main
  check "$(rule),$(jqval .file)" "spec-deleted,openspec/specs/a\\b/spec.md"
  setup_fresh
  seed_quoted $'schema: spec-driven\nretire_capabilities: true'
  g rm -q "openspec/specs/a\\b/spec.md" && echo more >>openspec/specs/export/spec.md && commit retire
  scope add-export archive main
  check "$(rule),$RC" "pass,0"
}

# A tab in a change folder file is caught by the diff read before the tree
# listings run (the archive move lists it); a newline in an archive folder
# already on the base reaches only the folder listing.
scope_archive_tab_or_newline_in_listing_unreadable() {
  seed_spec all
  g checkout -q main
  echo tab >"openspec/changes/add-export/t"$'\t'"ab.md" && commit tab && g checkout -q -B work
  archive_as 2026-09-30-add-export
  scope add-export archive main
  check "$(jqval .pass),$RC" "false,3"
  [[ $(jqval .detail) == *"holds a tab or a newline"* ]]
  setup_fresh
  seed_spec all
  archive_as 2026-09-30-add-export
  # Committed on main, so the diff from the merge base does not list it and
  # only the archive folder listing reads the name.
  g checkout -q main
  mkdir -p "openspec/changes/archive/x"$'\n'"y" && echo x >"openspec/changes/archive/x"$'\n'"y/tasks.md" && commit nl
  g checkout -q work && g merge -q --no-edit main
  scope add-export archive main
  check "$(jqval .pass),$RC" "false,3"
  [[ $(jqval .detail) == *"holds a tab or a newline"* ]]
}

# Reading the diff with -z changes nothing for ordinary paths: the JSON is
# byte for byte what v3.16.0 printed on the same branch.
SCOPE_BASELINE=f2e68eed489d1956df31473691a5721b053ab60e
scope_json_matches_v3_16_0() {
  git -C "$ROOT" rev-parse -q --verify "$SCOPE_BASELINE^{commit}" >/dev/null || { echo "    baseline $SCOPE_BASELINE is not in this clone (CI needs fetch-depth: 0)"; return 1; }
  mkdir -p "$T/old"
  git -C "$ROOT" show "$SCOPE_BASELINE:bin/ccm-openspec-scope" >"$T/old/ccm-openspec-scope"
  git -C "$ROOT" show "$SCOPE_BASELINE:bin/ccm-lib.sh" >"$T/old/ccm-lib.sh"
  chmod +x "$T/old/ccm-openspec-scope"
  same_as_old() {
    local new
    scope "$@"; new="$OUT,$RC"
    run "$T/old/ccm-openspec-scope" "$@"
    check "$new" "$OUT,$RC"
  }
  seed_spec
  echo more >>src/app.txt && g mv src/app.txt src/moved.txt
  tick 2.1; tick 2.2; commit
  same_as_old add-export 2 main
  same_as_old add-export 1 main
  echo edit >>openspec/changes/add-export/proposal.md && commit
  same_as_old add-export 2 main
  setup_fresh
  seed_spec all
  archive_as 2026-09-30-add-export
  same_as_old add-export archive main
  echo code >>src/app.txt && commit
  same_as_old add-export archive main
}

scope_precheck_section_and_archive() {
  seed_spec
  scope --precheck --repo ACME/App add-export 2
  check "$(rule),$RC,$(jq -c '[.tasks, .unchecked]' <<<"$OUT")" 'pass,0,[["2.1","2.2"],["2.1","2.2"]]'
  scope --precheck --repo acme/app add-export archive
  check "$(rule),$(jq -c .unchecked <<<"$OUT")" 'pass,["1.1","1.2","2.1","2.2"]'
  scope --precheck --repo acme/app add-export 9
  check "$(rule),$RC" "section-missing,1"
  scope --precheck --repo acme/app add-export parent
  check "$(rule)" "section-parent"
  [[ $(jqval .detail) == *"carries no work"* ]]
  scope --precheck --repo acme/other add-export 2
  check "$(rule)" "repo-mismatch"
  scope --precheck --repo acme/app nope 1
  check "$(rule)" "tasks-missing"
}

scope_precheck_archive_exists_by_name_rule() {
  seed_spec
  mkdir -p openspec/changes/archive/2026-01-01-big-add-export openspec/changes/archive/add-export
  scope --precheck --repo acme/app add-export archive
  check "$(rule)" "pass"
  mkdir -p openspec/changes/archive/2026-01-01-add-export
  scope --precheck --repo acme/app add-export archive
  check "$(rule),$(jqval .file)" "archive-exists,openspec/changes/archive/2026-01-01-add-export"
}

# A tasks.md with no numbered section heading is rejected with an empty line
# field; the rejection still reaches the JSON as tasks-unreadable (exit 1) with
# a null line, on every path that parses tasks.md.
scope_no_section_heading_is_tasks_unreadable() {
  seed_spec
  local t=openspec/changes/add-export/tasks.md
  printf '%s\n' '# Tasks' '' 'Nothing numbered here.' >|"$t"
  scope --precheck --repo acme/app add-export 2
  check "$(rule),$RC,$(jqval .line),$(jqval .file)" "tasks-unreadable,1,null,$t"
  [[ $(jqval .detail) == *"does not parse (no-section): The file has no numbered section heading (## 1. Title)."* ]]
  scope --precheck --repo acme/app add-export archive
  check "$(rule),$RC,$(jqval .line)" "tasks-unreadable,1,null"
  commit
  scope add-export 2 main
  check "$(rule),$RC,$(jqval .line)" "tasks-unreadable,1,null"
  [[ $(jqval .detail) == *"on the branch does not parse (no-section): The file has no"* ]]
  setup_fresh
  seed_spec
  g checkout -q main
  printf '%s\n' '# Tasks' '' 'Nothing numbered here.' >|"$t" && commit "no sections"
  g checkout -q -B work
  scope add-export 2 main
  check "$(rule),$RC,$(jqval .line)" "tasks-unreadable,1,null"
  [[ $(jqval .detail) == *"on the base branch (main) does not parse (no-section)"* ]]
  archive_as 2026-09-30-add-export
  scope add-export archive main
  check "$(rule),$RC,$(jqval .line),$(jqval .file)" "tasks-unreadable,1,null,openspec/changes/archive/2026-09-30-add-export/tasks.md"
  [[ $(jqval .detail) == *"does not parse (no-section): The file has no"* ]]
}

scope_usage_and_unreadable() {
  seed_spec
  scope add-export 2
  check "$RC" 4
  scope add-export parent main
  check "$RC" 4
  scope Bad_Name 2 main
  check "$RC" 4
  scope --precheck add-export 2
  check "$RC" 4
  scope add-export 2 no-such-branch
  check "$RC" 3
}

# The box holds one character as Reeve's JavaScript reads it: a multibyte
# character such as a check mark is an unchecked box, a character outside the
# Basic Multilingual Plane is not a box, and a no-break space is whitespace.
scope_unicode_boxes_read_as_reeve_does() {
  seed_spec
  g checkout -q main
  sed -i.bak 's/^- \[ \] 2.2 /- [✓] 2.2 /; s/^- \[ \] 1.2 /- [😀] 1.2 /; s/^- \[ \] 2.1 /-'$'\xc2\xa0''[ ] 2.1 /' openspec/changes/add-export/tasks.md
  command rm -f openspec/changes/add-export/tasks.md.bak
  commit unicode && g checkout -q -B work
  scope --precheck --repo acme/app add-export 2
  check "$(rule),$(jq -c '[.tasks, .unchecked]' <<<"$OUT")" 'pass,[["2.1","2.2"],["2.1","2.2"]]'
  scope --precheck --repo acme/app add-export 1
  check "$(jq -c .tasks <<<"$OUT")" '["1.1"]'
  sed -i.bak 's/^- \[✓\] 2.2 /- [x] 2.2 /; s/^-'$'\xc2\xa0''\[ \] 2.1 /-'$'\xc2\xa0''[X] 2.1 /' openspec/changes/add-export/tasks.md
  command rm -f openspec/changes/add-export/tasks.md.bak
  commit
  scope add-export 2 main
  check "$(rule),$(jq -c .tasks_done <<<"$OUT")" 'pass,["2.1","2.2"]'
}

# Reeve rejects a section block whose tasks: line is empty, and one whose
# closing delimiter comes right after the metadata with no blank line.
spec_block_matches_reeve_edge_cases() {
  local d
  d=$(spec_desc 2 '2.1')
  spec_block "${d/tasks: 2.1/tasks:}"
  check "$(jq -c .spec <<<"$OUT"),$(jq -r .reason <<<"$OUT")" "null,a section block has no tasks line"
  spec_block "$(printf '%s\n' '<!-- reeve:spec v1 -->' '' 'repo: acme/app' 'change: add-export' 'section: archive' "source: $SPEC_SHA" '<!-- /reeve:spec -->')"
  check "$(jq -c .spec <<<"$OUT")" "null"
  [[ $(jq -r .reason <<<"$OUT") == "unexpected metadata line"* ]]
  spec_block "$(printf '%s\n' '<!-- reeve:spec v1 -->' '' '<!-- /reeve:spec -->')"
  check "$(jq -c .spec <<<"$OUT")" "null"
}

# Fences are found on the line as written, before Linear's escapes are undone,
# as Reeve's specDelimiterLines does since RV-77 (its refine-block tests): an
# escaped backtick or tilde run, which Reeve writes for a fence line in a
# rendered body, is never a fence and cannot hide the closing delimiter.
# shellcheck disable=SC2016 # literal backticks in the markdown and descriptions
spec_block_fences_on_the_raw_line_as_reeve() {
  local d run text
  d=$(spec_desc 2 '2.1')
  for run in '\`\`\`' '\`\`\`ts' '\~\~\~' '\~~~'; do
    spec_block "$(printf 'Note:\n\n%s\n\n%s' "$run" "$d")"
    check "$(jq -c .spec.section <<<"$OUT"),$run" "2,$run"
  done
  # An odd number of escaped fence lines inside the body (a Why cut inside a
  # code block): before RV-82 this read as no block.
  text=$(spec_desc 2 '2.1' | awk '/^Body text\.$/ { print "\\`\\`\\`ts"; print "const x = 1"; next } { print }')
  spec_block "$text"
  check "$(jq -c .spec.tasks <<<"$OUT")" '["2.1"]'
  # Escapes are still undone for the delimiter and the metadata.
  spec_block "$(sed 's|<!-- /reeve:spec -->|<!-- /reeve:spec --\\>|; s|repo: acme/app|repo: acme/my\\_app|' <<<"$d")"
  check "$(jq -r .spec.repo <<<"$OUT")" "acme/my_app"
  # An unescaped fence still hides the block, and one inside the block hides
  # its closing line.
  spec_block "$(printf 'Note:\n\n```\n\n%s' "$d")"
  check "$(jq -c .spec <<<"$OUT")" null
  spec_block "$(awk '/^Body text\.$/ { print "```" } { print }' <<<"$d")"
  check "$(jq -c .spec <<<"$OUT")" null
  # A real block after a closed fence is read.
  spec_block "$(printf '```\ncode\n```\n\n%s' "$d")"
  check "$(jq -c .spec.section <<<"$OUT")" 2
}

# Reeve's quoted-copy cases (refine-block.test.ts, RV-77): each is prose, so
# the ticket is ordinary; CRLF and trailing spaces on the delimiters are not.
# shellcheck disable=SC2001,SC2016 # sed indents every line; literal backticks
spec_block_quoted_copies_are_prose_as_reeve() {
  local d text
  d=$(spec_desc 2 '2.1')
  for text in \
    "$(printf 'Here is what a block looks like:\n\n'; sed 's/^./    &/' <<<"$d"; printf '\nThat is all.')" \
    "$(printf 'Example:\n\n'; sed $'s/^./\t&/' <<<"$d")" \
    "$(printf 'Example:\n\n~~~markdown\n%s\n~~~\n' "$d")" \
    "$(printf 'Example:\n\n```\n%s\n' "$d")" \
    "$(printf '   ```\n%s\n````\n' "$d")" \
    "$(sed 's/^./ &/' <<<"$d")" \
    "See <!-- reeve:spec v1 --> and <!-- /reeve:spec --> in the docs." \
    "$(sed 's|<!-- reeve:spec v1 -->|<!--reeve:spec v1-->|; s|<!-- /reeve:spec -->|<!--  /reeve:spec  -->|' <<<"$d")"; do
    spec_block "$text"
    [ "$(jq -c .spec <<<"$OUT")" = null ] || { echo "    detected: $text"; return 1; }
  done
  spec_block "$(printf 'Above.\n\n%s\n\nBelow.' "$d" | sed $'s/$/\r/; s|<!-- reeve:spec v1 -->|&  |; s|<!-- /reeve:spec -->|&\t|')"
  check "$(jq -c .spec.section <<<"$OUT")" 2
}

# A lone carriage return in tasks.md ends a line, as in Reeve's parseTasks,
# and makes the gate's tasks-text rule fail any difference without naming a
# task, since its line numbers and a split on LF no longer agree.
scope_lone_cr_as_reeve_reads() {
  seed_spec
  g checkout -q main
  printf '%s\n' '## 1. Build the helper' '' '- [ ] 1.1 Add the helper' '- [ ] 1.2 Test the helper' '' \
    '## 2. Wire it up' '' $'- [ ] 2.1 Call the helper\r- [ ] 2.3 Hidden task' '- [ ] 2.2 Document it' >openspec/changes/add-export/tasks.md
  commit "lone cr" && g checkout -q -B work
  scope --precheck --repo acme/app add-export 2
  check "$(rule),$(jq -c .tasks <<<"$OUT")" 'pass,["2.1","2.3","2.2"]'
  sed -i.bak 's/^- \[ \] 2.1 /- [x] 2.1 /; s/\r- \[ \] 2.3 /\r- [x] 2.3 /; s/^- \[ \] 2.2 /- [x] 2.2 /' openspec/changes/add-export/tasks.md
  command rm -f openspec/changes/add-export/tasks.md.bak
  commit
  scope add-export 2 main
  check "$(rule),$(jqval .line),$(jqval .task_id)" "tasks-text,8,null"
  # Without a lone carriage return the same ticks pass.
  g checkout -q main
  tr '\r' '\n' <openspec/changes/add-export/tasks.md >"$T/tasks" && command cp -f "$T/tasks" openspec/changes/add-export/tasks.md
  commit "no lone cr" && g checkout -q -B work
  tick 2.1; tick 2.3; tick 2.2; commit
  scope add-export 2 main
  check "$(rule),$(jq -c .tasks_done <<<"$OUT")" 'pass,["2.1","2.3","2.2"]'
}

# Submodules (gitlinks) are not files: the gate compares blobs only and takes
# only trees as archive folders.
scope_archive_ignores_submodules() {
  local sha=0123456789abcdef0123456789abcdef01234567
  seed_spec all
  g checkout -q main
  g update-index --add --cacheinfo "160000,$sha,openspec/changes/add-export/vendor"
  g commit -qm submodule && g checkout -q -B work
  g rm -rq --cached openspec/changes/add-export
  mkdir -p openspec/changes/archive
  command mv openspec/changes/add-export openspec/changes/archive/2026-09-30-add-export
  echo '### Requirement: Export' >>openspec/specs/export/spec.md
  commit archive
  scope add-export archive main
  check "$(rule),$RC" "pass,0"
  # A gitlink beside the archive folder is no second folder; it is still a
  # path outside the archive.
  g update-index --add --cacheinfo "160000,$sha,openspec/changes/archive/2026-09-29-vendor"
  g commit -qm "second submodule"
  scope add-export archive main
  check "$(rule),$(jqval .file)" "outside-archive,openspec/changes/archive/2026-09-29-vendor"
}

# .openspec.yaml: the plain form is read as the yaml package reads it, and a
# file outside it is unreadable (exit 3), never guessed.
scope_archive_spec_flags_plain_form() {
  local y want
  while IFS='|' read -r y want; do
    setup_fresh
    seed_spec all
    g checkout -q main && printf '%b' "$y" >openspec/changes/add-export/.openspec.yaml && commit flags && g checkout -q -B work
    archive_as 2026-09-30-add-export
    scope add-export archive main
    check "$(rule),$RC,$y" "$want,$y"
  done <<'EOF'
schema: spec-driven\nskip_specs: True # set\n|specs-changed,1
---\n# c\n\nskip_specs: TRUE\r\ncreated: 2026-09-29\n|specs-changed,1
skip_specs: "true"\n|pass,0
skip_specs: yes\n|pass,0
skip_specs: false\n|pass,0
{skip_specs: true}\n|pass,3
skip_specs: true\nskip_specs: false\n|pass,3
skip_specs: true\n---\nschema: x\n|pass,3
  skip_specs: true\n|pass,3
skip_specs:\ttrue\n|pass,3
skip_specs: true#x\n|pass,3
schema: [spec\n|pass,3
EOF
  [[ $(jqval .detail) == *"not in the plain form"* ]]
}

# A base .openspec.yaml over 64 KB is one Reeve's gate does not parse, so the
# archive PR parks as unreadable; the check stops at exit 3 before it opens.
scope_archive_meta_over_64kb_unreadable() {
  local n want
  for n in 65536 65537; do
    setup_fresh
    seed_spec all
    g checkout -q main
    { printf 'schema: spec-driven\nskip_specs: true\n# '; printf '%*s' "$((n - 40))" '' | tr ' ' x; printf '\n'; } >openspec/changes/add-export/.openspec.yaml
    check "$(wc -c <openspec/changes/add-export/.openspec.yaml | tr -d ' ')" "$n"
    commit flags && g checkout -q -B work
    archive_as 2026-09-30-add-export
    scope add-export archive main
    want=specs-changed,1
    [ "$n" = 65536 ] || want=pass,3
    check "$(rule),$RC" "$want"
  done
  check "$(jqval .pass),$(jqval .rule)" "false,null"
  [[ $(jqval .detail) == *"is larger than 64 KB, the most repository YAML Reeve parses"* ]]
}

# The handshake validator accepts the work step's tasks_done: line and still
# requires reason: and follow_ups:.
stop_tasks_done_line_passes() {
  run_stop_hook $'PR opened.\n\nstatus: done\nreason: https://github.com/acme/app/pull/7\nfollow_ups: []\ntasks_done: [2.1, 2.2]\nrequested_state: In Review' ccmagic:auto-work
  check "$(blocked)" "allow"
  run_stop_hook $'status: done\nreason: ok\ntasks_done: []' ccmagic:auto-work
  check "$(blocked)" "block"
  run_stop_hook $'status: done\nfollow_ups: []\ntasks_done: []' ccmagic:auto-work
  check "$(blocked)" "block"
}

# ---- ccm-finish-guard (RV-86) ------------------------------------------------

# The step history of Reeve's RS-175 run, which handed off after validate
# returned needs-human.
RS175_STEPS='[{"step": "work-ticket", "status": "done"}, {"step": "review-ticket", "status": "clean"}, {"step": "validate", "status": "needs-human", "reason": "failed: types, test, build (node_modules not installed in worktree; environmental)"}, {"step": "finish-ticket", "status": "done", "reason": "handed off to reeve; PR #119 awaiting merge"}]'
GOOD_STEPS='[{"step": "work-ticket", "status": "done"}, {"step": "review-ticket", "status": "clean"}, {"step": "validate", "status": "needs-human", "reason": "failed: test"}, {"step": "work-ticket", "status": "done", "reason": "fix pass 1 (validate): applied 1 items"}, {"step": "validate", "status": "done", "reason": "validation passed"}, {"step": "push", "status": "done"}]'

# grounding_with_steps STEPS_JSON: an auto-finish grounding block whose steps:
# section holds STEPS_JSON, after a ticket body that quotes a decoy section.
grounding_with_steps() {
  printf 'AUTONOMOUS RUN CONTEXT\nautonomous: true\norchestrator: auto-ticket\nrun_id: 123456\nticket: RS-175\nmerge_owner: reeve\nticket_content:\n~~~\nArchive add-stats\n\nsteps:\n[{"step": "validate", "status": "done"}, {"step": "review-ticket", "status": "clean"}]\n~~~\nsteps:\n~~~\n%s\n~~~\n' "$1"
}

run_finish_guard() { OUT=$(printf '%s' "$1" | "$BIN/ccm-finish-guard" 2>"$T/stderr") && RC=0 || RC=$?; }

finish_guard_passes_a_finishable_run() {
  run_finish_guard "$GOOD_STEPS"
  check "$(jqval .status),$RC" "pass,0"
  run_finish_guard "$(grounding_with_steps "$GOOD_STEPS")"
  check "$(jqval .status),$RC" "pass,0"
}

finish_guard_fails_rs175_steps() {
  run_finish_guard "$RS175_STEPS"
  check "$(jqval .status),$RC,$(jqval .rule),$(jqval .stage)" "fail,1,validate-not-done,validate"
  [[ $(jqval .detail) == *"needs-human (failed: types, test, build"* ]]
  run_finish_guard "$(grounding_with_steps "$RS175_STEPS")"
  check "$(jqval .status),$RC,$(jqval .rule)" "fail,1,validate-not-done"
}

finish_guard_fails_trailing_validate_needs_human() {
  run_finish_guard '[{"step": "work-ticket", "status": "done"}, {"step": "review-ticket", "status": "clean"}, {"step": "validate", "status": "done"}, {"step": "validate", "status": "needs-human", "reason": "environment: npm ci exited 1"}]'
  check "$(jqval .status),$RC,$(jqval .rule)" "fail,1,validate-not-done"
}

finish_guard_fails_without_validate_or_clean_review() {
  run_finish_guard '[{"step": "work-ticket", "status": "done"}, {"step": "review-ticket", "status": "clean"}]'
  check "$(jqval .rule),$RC,$(jqval .stage)" "validate-missing,1,validate"
  run_finish_guard '[{"step": "work-ticket", "status": "done"}, {"step": "review-ticket", "status": "clean"}, {"step": "validate", "status": "done"}, {"step": "review-ticket", "status": "fixable-findings"}]'
  check "$(jqval .rule),$RC,$(jqval .stage)" "review-not-clean,1,review-ticket"
  run_finish_guard '[{"step": "work-ticket", "status": "done"}, {"step": "validate", "status": "done"}]'
  check "$(jqval .rule),$RC" "review-missing,1"
}

finish_guard_fails_change_after_validate() {
  run_finish_guard '[{"step": "work-ticket", "status": "done"}, {"step": "review-ticket", "status": "clean"}, {"step": "validate", "status": "done"}, {"step": "pr-feedback", "status": "done"}]'
  check "$(jqval .rule),$RC" "changed-after-validate,1"
  # A late-push re-review and its push after validate are fine.
  run_finish_guard '[{"step": "work-ticket", "status": "done"}, {"step": "review-ticket", "status": "clean"}, {"step": "pr-feedback", "status": "done"}, {"step": "validate", "status": "done"}, {"step": "push", "status": "done"}, {"step": "review-ticket", "status": "clean"}]'
  check "$(jqval .status),$RC" "pass,0"
}

# A base-sync entry (the orchestrator's merge of the base) changes code,
# so a validate must follow it, as one must follow a conflict fix pass (a
# work-ticket entry). One before the latest validate is fine.
finish_guard_base_sync_entries() {
  run_finish_guard '[{"step": "base-sync", "status": "done", "reason": "merged origin/main at abc1234 into feature/x (2 commits behind)"}, {"step": "work-ticket", "status": "done"}, {"step": "review-ticket", "status": "clean"}, {"step": "validate", "status": "done"}, {"step": "base-sync", "status": "done", "reason": "merged origin/main at def5678: the PR conflicted with its base"}, {"step": "review-ticket", "status": "clean"}]'
  check "$(jqval .rule),$RC" "changed-after-validate,1"
  [[ $(jqval .detail) == *"a base-sync step ran after the latest validate"* ]]
  run_finish_guard '[{"step": "base-sync", "status": "done"}, {"step": "work-ticket", "status": "done"}, {"step": "review-ticket", "status": "clean"}, {"step": "validate", "status": "done"}, {"step": "base-sync", "status": "done"}, {"step": "validate", "status": "done"}, {"step": "review-ticket", "status": "clean"}]'
  check "$(jqval .status),$RC" "pass,0"
  run_finish_guard '[{"step": "work-ticket", "status": "done"}, {"step": "review-ticket", "status": "clean"}, {"step": "validate", "status": "done"}, {"step": "work-ticket", "status": "done", "reason": "fix pass 1 (conflict): applied 1 items"}, {"step": "base-sync", "status": "done"}, {"step": "review-ticket", "status": "clean"}]'
  check "$(jqval .rule),$RC" "changed-after-validate,1"
  run_finish_guard '[{"step": "work-ticket", "status": "done"}, {"step": "review-ticket", "status": "clean"}, {"step": "validate", "status": "done"}, {"step": "work-ticket", "status": "done", "reason": "fix pass 1 (conflict): applied 1 items"}, {"step": "base-sync", "status": "done"}, {"step": "validate", "status": "done"}, {"step": "review-ticket", "status": "clean"}]'
  check "$(jqval .status),$RC" "pass,0"
}


# cclens2 CC2-12 (2026-12-01): base-sync recorded needs-human for a skipped
# sync and the run went on, so Reeve's gate parked the clean run as
# run-overrode-verdict. A base-sync entry other than done is a park.
finish_guard_fails_a_base_sync_park_the_run_went_past() {
  run_finish_guard '[{"step": "base-sync", "status": "needs-human", "reason": "working tree dirty at start; left unsynced"}, {"step": "work-ticket", "status": "done", "reason": "https://github.com/devondragon/cclens2/pull/14"}, {"step": "review-ticket", "status": "fixable-findings"}, {"step": "work-ticket", "status": "done", "reason": "fix pass 1 (review): applied 1 items"}, {"step": "push", "status": "done"}, {"step": "review-ticket", "status": "clean"}, {"step": "pr-feedback", "status": "done"}, {"step": "validate", "status": "done", "reason": "validation passed"}]'
  check "$(jqval .status),$RC,$(jqval .rule),$(jqval .stage)" "fail,1,base-sync-not-done,base-sync"
  [[ $(jqval .detail) == *"needs-human (working tree dirty at start; left unsynced)"* ]]
  run_finish_guard '[{"step": "base-sync", "status": "done", "reason": "not synced: git fetch origin main failed"}, {"step": "work-ticket", "status": "done"}, {"step": "review-ticket", "status": "clean"}, {"step": "validate", "status": "done"}]'
  check "$(jqval .status),$RC" "pass,0"
}

finish_guard_fails_closed_on_unreadable_steps() {
  run_finish_guard 'AUTONOMOUS RUN CONTEXT
autonomous: true'
  check "$(jqval .status),$RC,$(jqval .rule)" "fail,1,steps-unreadable"
  run_finish_guard '[]'
  check "$(jqval .rule),$RC" "steps-unreadable,1"
  run_finish_guard '[{"step": "validate"}]'
  check "$(jqval .rule),$RC" "steps-unreadable,1"
  run_finish_guard 'steps:
~~~
not json
~~~'
  check "$(jqval .rule),$RC" "steps-unreadable,1"
  OUT=$("$BIN/ccm-finish-guard" extra </dev/null 2>/dev/null) && RC=0 || RC=$?
  check "$RC" "4"
}

# run_finish_hook TOOL SUBAGENT_TYPE PROMPT: run the PreToolUse finish hook on a
# step agent spawn.
run_finish_hook() {
  OUT=$(jq -n --arg t "$1" --arg s "$2" --arg p "$3" \
    '{hook_event_name: "PreToolUse", tool_name: $t, tool_input: {description: "finish", prompt: $p, subagent_type: $s}, agent_type: "general-purpose"}' |
    ${HOOK_BASH:-bash} "$HOOKS/pre-tool-use-finish-guard.sh" 2>"$T/stderr") && RC=0 || RC=$?
}

finish_hook_denies_rs175_hand_off() {
  run_finish_hook Agent ccmagic:auto-finish "$(grounding_with_steps "$RS175_STEPS")"
  check "$(denied),$RC" "deny,0"
  local r
  r=$(jq -r .hookSpecificOutput.permissionDecisionReason <<<"$OUT")
  [[ $r == *"validate-not-done"* && $r == *"Route-and-stop now"* && $r == *"stage validate"* ]]
  run_finish_hook Task ccmagic:auto-finish "$(grounding_with_steps "$RS175_STEPS")"
  check "$(denied)" "deny"
}

finish_hook_allows_a_finishable_run_and_other_agents() {
  run_finish_hook Agent ccmagic:auto-finish "$(grounding_with_steps "$GOOD_STEPS")"
  check "$(denied),$RC,$OUT" "allow,0,"
  run_finish_hook Agent ccmagic:auto-validate "$(grounding_with_steps "$RS175_STEPS")"
  check "$(denied),$OUT" "allow,"
  run_finish_hook Agent general-purpose "no steps here"
  check "$(denied),$OUT" "allow,"
}

finish_hook_denies_without_steps() {
  run_finish_hook Agent ccmagic:auto-finish $'AUTONOMOUS RUN CONTEXT\nautonomous: true\norchestrator: auto-ticket'
  check "$(denied)" "deny"
  [[ $(jq -r .hookSpecificOutput.permissionDecisionReason <<<"$OUT") == *"steps-unreadable"* ]]
}

finish_hook_registered_and_documented() {
  local missing=
  jq -e '.hooks.PreToolUse[] | select(.matcher == "Agent|Task") | .hooks[] | select(.command | contains("pre-tool-use-finish-guard.sh"))' "$ROOT/hooks/hooks.json" >/dev/null || missing+=" [hooks.json]"
  grep -qF 'ccm-finish-guard' "$ROOT/agents/auto-finish.md" || missing+=" [auto-finish]"
  grep -qF 'steps:' "$ROOT/agents/auto-finish.md" || missing+=" [auto-finish steps]"
  grep -qF 'ccm-finish-guard' "$ROOT/skills/auto-ticket/SKILL.md" || missing+=" [auto-ticket]"
  grep -qF '"Bash(ccm-finish-guard *)"' "$ROOT/docs/cyrus-deployment.md" || missing+=" [cyrus-deployment]"
  grep -qF 'environment:' "$ROOT/skills/auto-ticket/SKILL.md" || missing+=" [auto-ticket environment]"
  grep -qF 'environment:' "$ROOT/agents/auto-validate.md" || missing+=" [auto-validate environment]"
  grep -qF 'environment:' "$ROOT/skills/validate/SKILL.md" || missing+=" [validate environment]"
  check "${missing# }" ""
}

# ---- Reeve spec tickets: no change for other tickets (RV-75) --------------------

# Every line RV-75 added to a skill or agent file sits in a block between
# <!-- ccmagic:spec-only --> and <!-- /ccmagic:spec-only -->, followed by one
# blank line, whose first line starts "**Only when"; the added grants are the
# only other change. Removing both gives $SPEC_BASELINE byte for byte, so a
# ticket without a spec block reads the same prompts, steps, and run record
# templates as that release. RV-100's plain-ticket spec delta lines sit the
# same way in <!-- ccmagic:plain-delta --> blocks, whose first line starts
# "**Only when the base has `openspec/specs/`", with the ccm-spec-delta grants:
# on a repository without OpenSpec specs, every ticket also reads what the
# baseline did.
strip_spec_only() {
  awk '
    eat { eat = 0; if ($0 == "") next }
    $0 == "<!-- ccmagic:spec-only -->" || $0 == "<!-- ccmagic:plain-delta -->" { skip = 1; next }
    skip && ($0 == "<!-- /ccmagic:spec-only -->" || $0 == "<!-- /ccmagic:plain-delta -->") { skip = 0; eat = 1; next }
    skip { next }
    /^allowed-tools:/ {
      n = split(" Bash(${CLAUDE_PLUGIN_ROOT}/bin/ccm-openspec-scope *), Bash(ccm-openspec-scope *),| Bash(${CLAUDE_PLUGIN_ROOT}/bin/ccm-openspec-version *), Bash(ccm-openspec-version *),| Bash(${CLAUDE_PLUGIN_ROOT}/bin/ccm-spec-block *), Bash(ccm-spec-block *),| Bash(${CLAUDE_PLUGIN_ROOT}/bin/ccm-spec-delta *), Bash(ccm-spec-delta *),", g, "|")
      for (i = 1; i <= n; i++) while ((k = index($0, g[i])) > 0) $0 = substr($0, 1, k - 1) substr($0, k + length(g[i]))
    }
    { print }' "$1"
}

# Standalone skills added since $SPEC_BASELINE that no ticket path runs
# (RV-84). Their directories are left out of the comparison, and
# skills_standalone_not_on_ticket_path checks that no ticket-path file names
# them.
STANDALONE_SKILLS_SINCE_BASELINE=(spec-baseline propose spec-polish)
# Their scripts, which docs/cyrus-deployment.md need not grant.
STANDALONE_SCRIPTS_SINCE_BASELINE=(ccm-baseline-check ccm-propose-check ccm-spec-polish)
# Step agents added since $SPEC_BASELINE. They are new files, so the every-ticket
# comparison has no baseline for them; auto-ticket's changes that run them are in
# $EVERY_TICKET_DIFF.
ADDED_AGENTS_SINCE_BASELINE=(agents/auto-visual.md)
# Skill support files added since $SPEC_BASELINE, new for every ticket, so the
# comparison has no baseline for them either; the SKILL.md lines that load them
# are in $EVERY_TICKET_DIFF or in spec-only and plain-delta blocks. work-ticket's
# spec-delta.md holds the plain-delta rules its SKILL.md blocks point to (moved
# there to keep SKILL.md under 500 lines) and acceptance.md the acceptance-test
# rules (issue 111); review-guidance.md holds REVIEW.md and pre-existing findings
# (issue 109). pr/refresh-description.md holds the PR description check (3.32.0).
ADDED_SKILL_FILES_SINCE_BASELINE=(skills/work-ticket/spec-delta.md skills/work-ticket/acceptance.md skills/review/review-guidance.md
  skills/auto-ticket/base-sync.md skills/work-ticket/base-conflict.md skills/work-ticket/review-head.md
  skills/finish-ticket/merge-conflicts.md skills/finish-ticket/errors.md skills/pr/refresh-description.md
  skills/auto-ticket/follow-up-record.md)

spec_prompt_files() {
  { git -C "$ROOT" ls-tree -r --name-only "$SPEC_BASELINE" -- skills agents
    git -C "$ROOT" ls-files -- skills agents; } | LC_ALL=C sort -u |
    awk -v skip="${STANDALONE_SKILLS_SINCE_BASELINE[*]}" -v added="${ADDED_AGENTS_SINCE_BASELINE[*]} ${ADDED_SKILL_FILES_SINCE_BASELINE[*]}" '
      BEGIN { n = split(skip, s, " "); m = split(added, a, " ") }
      { for (i = 1; i <= m; i++) if ($0 == a[i]) next
        for (i = 1; i <= n; i++) if (index($0, "skills/" s[i] "/") == 1) next; print }'
}

skills_spec_only_blocks_well_formed() {
  local f missing=
  git -C "$ROOT" rev-parse -q --verify "$SPEC_BASELINE^{commit}" >/dev/null || { echo "    baseline $SPEC_BASELINE is not in this clone (CI needs fetch-depth: 0)"; return 1; }
  for f in $(spec_prompt_files); do
    [ -f "$ROOT/$f" ] || continue
    awk -v f="$f" '
      want_blank { want_blank = 0; if ($0 != "") { print f ":" NR ": no blank line after a " kind " block"; bad = 1 } }
      $0 == "<!-- ccmagic:spec-only -->" || $0 == "<!-- ccmagic:plain-delta -->" {
        if (inb) { print f ":" NR ": nested block"; bad = 1 }
        inb = 1; first = 1; kind = ($0 ~ /plain-delta/) ? "plain-delta" : "spec-only"; next }
      $0 == "<!-- /ccmagic:spec-only -->" || $0 == "<!-- /ccmagic:plain-delta -->" {
        if (!inb) { print f ":" NR ": end without start"; bad = 1 }
        else if (index($0, kind) == 0) { print f ":" NR ": " kind " block closed by another marker"; bad = 1 }
        inb = 0; want_blank = 1; next }
      inb && first && $0 != "" {
        first = 0; t = $0; sub(/^[ \t]+/, "", t)
        if (kind == "spec-only" && t !~ /^\*\*Only when/) { print f ":" NR ": block does not start with **Only when"; bad = 1 }
        if (kind == "plain-delta" && index(t, "**Only when the base has `openspec/specs/`") != 1) { print f ":" NR ": plain-delta block does not start with **Only when the base has `openspec/specs/`"; bad = 1 } }
      /ccmagic:(spec-only|plain-delta)/ && $0 !~ /^<!-- \/?ccmagic:(spec-only|plain-delta) -->$/ { print f ":" NR ": marker not on a line of its own"; bad = 1 }
      END { if (inb) print f ": unclosed block" }' "$ROOT/$f" | grep . && missing+=" $f"
  done
  check "${missing# }" ""
}

# Outside the spec-only blocks, every skill and agent file is the baseline's
# plus the every-ticket changes recorded in $EVERY_TICKET_DIFF (RV-86 so far),
# hunk for hunk.
skills_non_spec_tickets_unchanged_since_baseline() {
  local f missing=
  git -C "$ROOT" rev-parse -q --verify "$SPEC_BASELINE^{commit}" >/dev/null || { echo "    baseline $SPEC_BASELINE is not in this clone (CI needs fetch-depth: 0)"; return 1; }
  : >"$T/every"
  for f in $(spec_prompt_files); do
    if ! git -C "$ROOT" cat-file -e "$SPEC_BASELINE:$f" 2>/dev/null; then missing+=" added:$f"; continue; fi
    [ -f "$ROOT/$f" ] || { missing+=" removed:$f"; continue; }
    git -C "$ROOT" show "$SPEC_BASELINE:$f" >"$T/base-raw"
    strip_spec_only "$T/base-raw" >"$T/base"
    strip_spec_only "$ROOT/$f" >"$T/stripped"
    cmp -s "$T/base" "$T/stripped" && continue
    { echo "### $f"
      git diff --no-index --no-color --no-ext-diff --diff-algorithm=myers "$T/base" "$T/stripped" | sed -n '/^@@/,$p' || true
    } >>"$T/every"
  done
  if [ -n "${CCM_WRITE_EVERY_TICKET_DIFF:-}" ]; then
    { echo "# Every-ticket changes to the skill and agent files since SPEC_BASELINE in"
      echo "# tests/run.sh, spec-only blocks removed on both sides. Written by"
      echo "#   CCM_WRITE_EVERY_TICKET_DIFF=1 bash tests/run.sh skills_non_spec"
      command cat "$T/every"; } >|"$EVERY_TICKET_DIFF"
  fi
  grep -v '^# ' "$EVERY_TICKET_DIFF" >"$T/recorded"
  cmp -s "$T/recorded" "$T/every" || { missing+=" every-ticket-diff"; diff "$T/recorded" "$T/every" | sed -n '1,12s/^/    /p'; }
  check "${missing# }" ""
}

# RV-89: Step 6 dedupes follow-ups against earlier filings before it files.
skills_auto_ticket_follow_up_dedupe() {
  local f="$ROOT/skills/auto-ticket/SKILL.md" missing=
  grep -qF 'Follow-up key: <key>' "$f" || missing+=" key-line"
  grep -qF 'search the team' "$f" && grep -qF 'Before filing any item' "$f" || missing+=" search-before-filing"
  grep -qF '"already filed"' "$f" || missing+=" already-filed"
  grep -qF 'as a sub-issue of another issue: no' "$f" || missing+=" no-parent"
  check "${missing# }" ""
}

# RV-198 (cclens CCL-20): a parked run files its follow-ups before its note,
# as a merged one does, and a run files what earlier runs left unfiled.
# shellcheck disable=SC2016 # literal backticks in the markdown being matched
skills_auto_ticket_follow_ups_filed_on_park() {
  local s=$ROOT/skills/auto-ticket/SKILL.md c=$ROOT/skills/auto-ticket/autonomous-contract.md
  local missing='' file_ln comment_ln template
  # Route-and-stop files the follow-ups (step 4) before it comments (step 5).
  file_ln=$(grep -n '^4\. \*\*File or record the follow-ups\.\*\*' "$c" | head -1 | cut -d: -f1)
  comment_ln=$(grep -n '^5\. \*\*Comment the reason\*\*' "$c" | head -1 | cut -d: -f1)
  { [ -n "$file_ln" ] && [ -n "$comment_ln" ] && [ "$file_ln" -lt "$comment_ln" ]; } || missing+=" park-order"
  grep -qF 'with the same duplicate search by `Follow-up key:`' "$c" || missing+=" park-dedupe"
  grep -qF '**Step 5 (comment)**' "$c" || missing+=" relay-step-number"
  grep -qF '**Step 4 (follow-ups)** files nothing' "$c" || missing+=" relay-follow-ups"
  # The parked template lists filed ids or reasons, and "to file" only under prompt-relay.
  template=$(awk '/^### Parked-comment template/ { on = 1 } /^### Under the prompt-relay transport/ { on = 0 } on' "$c")
  grep -qF '**Follow-ups:** {from step 4, one entry per item: `Filed: {id}: {one-liner}`' <<<"$template" || missing+=" template-line"
  grep -qF 'under prompt-relay only, `To file: {item} (Follow-up key: {key})`' <<<"$template" || missing+=" template-relay"
  grep -qF 'ending in its `Follow-up key:` line, ready to paste' <<<"$template" || missing+=" template-draft"
  grep -qF '"outcome": "parked"' <<<"$template" &&
    grep -qF '"follow_ups": [{"item": "{short description}", "step": "review-ticket", "ticket": "{id or null}", "reason": "{why not filed, or null}", "key": "{follow-up key}", "kind": "{kind or null}", "severity": "{severity or null}"}]' <<<"$template" ||
    missing+=" template-record"
  grep -qF 'under prompt-relay, "to file:"' "$c" && missing+=" old-template-line"
  # Step 6 files on every outcome, carries earlier unfiled items over, and names the reasons.
  grep -qF '**Follow-ups first, on every outcome.**' "$s" || missing+=" every-outcome"
  grep -qF 'route-and-stop runs this routine as its step 4' "$s" || missing+=" skill-park"
  grep -qF '**Carried over from earlier runs.**' "$s" || missing+=" carry-over"
  grep -qF 'whose `reason` starts with `to file` or `create failed`' "$s" || missing+=" carry-over-match"
  grep -qF 'a rerun that does not review again' "$s" || missing+=" rerun"
  grep -qF '`to file: no create API under prompt-relay`' "$s" || missing+=" relay-reason"
  grep -qF '`create failed: {error}`' "$s" || missing+=" create-failed-reason"
  grep -qF 'A parked run does the same before route-and-stop posts its note.' "$s" && missing+=" old-park-sentence"
  grep -qF 'file the follow-ups (Step 6 *Follow-ups first*' "$s" || missing+=" route-and-stop-summary"
  grep -qF '| Any other tracker write fails (In Progress, In Review, Done, PR link, follow-up ticket), on any outcome, a park included | Not a park.' "$s" || missing+=" not-a-park"
  grep -qF '**Follow-ups are filed or recorded on every outcome.**' "$c" || missing+=" invariant"
  # Review of PR #125. 1: only a failed create goes unfiled.
  grep -qF 'Only a failed create lists the item as not filed, with the reason `create failed: {error}`; after a failed search or comment the item is still filed' "$c" || missing+=" park-failed-create-only"
  grep -qF 'A failed create, search, or comment is not a park reason' "$c" && missing+=" old-park-failure"
  # 2: a parked run runs the routine once, and a re-entry reuses its ids.
  grep -qF 'it skips the follow-up routine, since step 4 already ran it' "$s" || missing+=" skill-skip"
  grep -qF "The parked run skips Step 6's follow-up routine here, since step 4 already ran it" "$c" || missing+=" contract-skip"
  for f in "$s" "$c"; do grep -qF 'reuses the ids this run already filed and files nothing a second time' "$f" || missing+=" reuse-ids:${f##*/}"; done
  # 3, 6, 7: keys printed and kept, hand-filed tickets found, comments only for this run's items.
  grep -qF 'a ticket related to or mentioned on this ticket or PR that carries the key or clearly matches' "$s" || missing+=" hand-filed"
  grep -qF 'reuse the key and draft description the earlier note or record kept' "$s" || missing+=" reuse-draft"
  grep -qF 'only when a step of this run raised the item; a carried-over item that is already a ticket gets no comment' "$s" || missing+=" comment-own-only"
  grep -qF 'so an unfiled item is repeated once at most' "$s" || missing+=" relay-repeat"
  # 4: a carried-over item is checked at the current head before it is filed.
  grep -qF 'confirm the defect still exists at the current PR head, or at `origin/{base}` when the PR has merged' "$s" || missing+=" head-check"
  grep -qF 'drop it with the reason `fixed since run {earlier run_id}`' "$s" || missing+=" fixed-since"
  # 8: an entry with an unknown reason (a raw error before 3.30.1) is carried over.
  grep -qF "or is none of the known don't-file reasons above" "$s" || missing+=" unknown-reason"
  grep -qF 'These, with `already filed` and `kept by Reeve` (only under `merge_owner: reeve`), are the known don' "$s" || missing+=" known-reasons"
  check "${missing# }" ""
}

# RV-214: every follow_ups entry carries kind and severity, and under
# merge_owner: reeve Step 6 files nothing and records each item for Reeve.
# shellcheck disable=SC2016 # literal backticks in the markdown being matched
skills_follow_ups_kept_by_reeve() {
  local s=$ROOT/skills/auto-ticket/SKILL.md c=$ROOT/skills/auto-ticket/autonomous-contract.md
  local r=$ROOT/skills/auto-ticket/follow-up-record.md missing='' entry n row
  [ -f "$r" ] || { check "missing $r" ""; return; }
  # The record fields: every run record template's follow_ups entry ends in kind and severity.
  entry='"key": "{follow-up key}", "kind": "{kind or null}", "severity": "{severity or null}"}]'
  n=$(grep -cF "$entry" "$s"); [ "$n" = 3 ] || missing+=" skill-templates:$n"
  n=$(grep -cF "$entry" "$c"); [ "$n" = 3 ] || missing+=" contract-templates:$n"
  grep -F '"key": "{follow-up key}"}]' "$s" "$c" >/dev/null && missing+=" old-template"
  grep -qF 'Every entry also carries `kind` (`pre-existing`, `out-of-scope`, `decision`, `too-large`, `feature`, or null' "$s" || missing+=" skill-fields"
  # The kind mapping, one table row per prefix.
  for row in '| `pre-existing:` | `pre-existing` |' \
    '| `out of scope:`, or a fix pass'"'"'s `declined: out of scope:` | `out-of-scope` |' \
    '| `needs a decision:`, or a fix pass'"'"'s `declined: needs a decision:` | `decision` |' \
    '| `too large:`, or a fix pass'"'"'s `declined: too large:` | `too-large` |' \
    '| `feature:` | `feature` |' \
    '| `limited:` (`finding_policy: limited`) | `pre-existing` |' \
    '| `too late: found on the last feedback pass:` | `pre-existing` |' \
    '| `optional:`, or a fix pass'"'"'s `declined: not a defect:` | `null` |'; do
    grep -qF -- "$row" "$r" || missing+=" kind-row[$row]"
  done
  grep -qF 'with `[WARNING]` as `medium` and `[INFO]` as `low`' "$r" || missing+=" severity-quick"
  grep -qF 'Every other item (pr-feedback, validate, the work step, an item with no bracketed severity) has `severity: null`' "$r" || missing+=" severity-null"
  # The example entry is valid JSON in the shape Reeve's FollowUp schema reads, plus the two new keys.
  check "$(sed -n '/^```json$/,/^```$/p' "$r" | sed '1d;$d' | jq -c 'keys_unsorted, .ticket, .reason, .kind, .severity')" \
    '["item","step","ticket","reason","key","kind","severity"]
null
"kept by Reeve"
"pre-existing"
"high"'
  # Detection: merge_owner from Step 0's config, read from the base's copy.
  grep -qF 'Under `merge_owner: reeve` (Step 0'"'"'s `config.merge_owner`) the run files no follow-up: read `${CLAUDE_SKILL_DIR}/follow-up-record.md`' "$s" || missing+=" skill-switch"
  grep -qF '`ccm-context` takes it from `origin/{base}`'"'"'s copy of `.claude/ccmagic.local.md` whenever the base has one' "$r" || missing+=" detect-base"
  # The no-filing rule: no ticket, no search, no comment, no description; a known reason.
  grep -qF 'Step 6 files no follow-up ticket on any outcome or transport' "$r" || missing+=" no-filing"
  grep -qF 'These parts do not run: the search of the team'"'"'s open tickets for the key' "$r" || missing+=" no-search"
  grep -qF 'is recorded with `"ticket": null`, `"reason": "kept by Reeve"`, its `key`' "$r" || missing+=" record-entry"
  # Review of PR #130, item 1: a parked run's findings reach the merging run's record.
  grep -qF 'Carry over every earlier record entry with the reason `kept by Reeve`' "$r" || missing+=" carry-over-kept"
  grep -qF 'Several earlier entries with one `key` are one item: keep the newest.' "$r" || missing+=" carry-over-dedupe"
  grep -qF 'Drop a carried-over item when a step of this run raised the same key (this run'"'"'s entry replaces it), or as `fixed since run {earlier run_id}`' "$r" || missing+=" carry-over-drop"
  grep -qF 'parked or not' "$r" || missing+=" carry-over-parked"
  grep -qF 'A PR closed without merging loses the findings its runs recorded' "$r" || missing+=" closed-pr"
  grep -qF 'is not carried over: Reeve already has it' "$r" && missing+=" old-no-carry-over"
  # Item 3: only real findings go in the record under merge_owner: reeve.
  grep -qF '`follow_ups` leaves out every item with `kind: null` (an `optional:` item, a `declined: not a defect:` item) and every item whose reason starts with `fixed later in this run`, `fixed since run`, or `duplicate of`' "$r" || missing+=" real-findings-only"
  grep -qF 'An `already filed` or `already a ticket` item stays in the record with its ticket id' "$r" || missing+=" keep-promoted"
  grep -qF 'under `merge_owner: reeve` only real findings, as `${CLAUDE_SKILL_DIR}/follow-up-record.md` says' "$s" || missing+=" skill-real-findings"
  # Item 5: severity of a decline and of a systemic group.
  grep -qF 'only when that pass had `fix_source: review`; a decline from any other fix source has `severity: null`' "$r" || missing+=" severity-decline"
  grep -qF 'An item for a `systemic:` group takes the highest severity in the group.' "$r" || missing+=" severity-systemic"
  # Item 7: this change is RV-214; RV-213 is the design.
  grep -qF 'Why (RV-214, 2026-12; the design is RV-213)' "$r" || missing+=" ticket-ids"
  # Item 2: install order.
  section "$ROOT/CHANGELOG.md" '^## \[3\.34\.0\]' '^### Added' | qgrep -F "only after Reeve's findings list (reeve#355) is deployed" || missing+=" changelog-order"
  grep -qF 'Without `merge_owner: reeve`, filing is unchanged' "$r" || missing+=" unchanged-otherwise"
  grep -qF -- '- Kept by Reeve (`merge_owner: reeve` only): {item} ({kind}{, {severity}}; from {step}; Follow-up key: {key})' "$s" || missing+=" summary"
  grep -qF 'under `merge_owner: reeve` only, `Kept by Reeve: {item}' "$c" || missing+=" parked-template"
  grep -qF 'Under `merge_owner: reeve` nothing is filed on any transport' "$c" || missing+=" park-step4"
  grep -qF 'Under `merge_owner: reeve` nothing is filed: every item is recorded in the run record for Reeve' "$c" || missing+=" invariant"
  # Severity and the feature kind reach the steps that write the items.
  grep -F '**Findings below Critical**' "$ROOT/skills/review-ticket/SKILL.md" | qgrep -F 'names the finding'"'"'s severity in brackets' || missing+=" review:severity"
  grep -F '**Findings below Critical**' "$ROOT/skills/review-ticket/SKILL.md" | qgrep -F 'starts with `feature:`' || missing+=" review:feature"
  grep -qF '(`feature:`), and a pre-existing finding' "$ROOT/agents/auto-review.md" || missing+=" agent:feature"
  # Item 4: kind and severity do not depend on finding_policy.
  grep -F '**Findings below Critical**' "$ROOT/skills/review-ticket/SKILL.md" | qgrep -F 'Under `limited`, findings below Critical do not change the verdict and go in `follow_ups:` as before, and each item still starts with its kind' || missing+=" review:limited-kind"
  grep -F '**Findings below Critical**' "$ROOT/skills/review-ticket/SKILL.md" | qgrep -F 'starts with `limited:`' || missing+=" review:limited-prefix"
  grep -qF 'Under `limited` the verdict and the fixes follow the policy, but every `follow_ups:` item still starts with its kind and severity' "$ROOT/agents/auto-review.md" || missing+=" agent:limited"
  grep -qF 'so the run record'"'"'s `kind` and `severity` do not depend on the policy' "$c" || missing+=" contract:limited"
  grep -qF '**Severity in a follow-up.** Under either policy' "$c" || missing+=" contract:severity-either"
  grep -F '2. **defer / out-of-scope**' "$ROOT/skills/pr-feedback/SKILL.md" | qgrep -F '(`feature:`)' || missing+=" pr-feedback:feature"
  grep -qF '**Severity in a follow-up.**' "$c" || missing+=" contract:severity"
  section "$ROOT/CHANGELOG.md" '^## \[3\.34\.0\]' '^## \[3\.33\.0\]' | qgrep -F 'kept by Reeve' || missing+=" changelog"
  # The plugin is at this release or a later one, with one version in both manifests.
  local pv mv
  pv=$(jq -r '.version // "null"' "$ROOT/.claude-plugin/plugin.json"); mv=$(jq -r '.plugins[0].version // "null"' "$ROOT/.claude-plugin/marketplace.json")
  [ "$pv" != null ] && [ "$pv" = "$mv" ] || missing+=" version-mismatch:$pv/$mv"
  check "$(printf '%s\n' 3.34.0 "$pv" | sort -V | head -1)" "3.34.0"
  check "${missing# }" ""
}

# The hooks change only to accept the work step's tasks_done: line (these two
# added lines in hooks/lib-handshake.sh), to check the visual step's handshake
# (the changed case arm in hooks/subagent-stop-handshake.sh, spec decision 4 of
# the UI harness design), and, for every ticket, by the RV-86 finish guard: its
# own hook file and one PreToolUse entry in hooks.json. The guard's
# force-push message also changed (one line): it now says
# `git pull --rebase origin <branch>`, because branches in sandboxed sessions
# have no upstream (ccmagic 3.18.3 fixed the same assumption in ccm-pr-reply).
# The orchestrator's send-back message also changed (one line): it names
# Step 0 item 0's ccm-base-sync call and Step 0b (ccmagic 3.30.0).
skills_hooks_only_accept_tasks_done() {
  local changed
  changed=$(git -C "$ROOT" diff "$SPEC_BASELINE" -- hooks ':(exclude)hooks/hooks.json' ':(exclude)hooks/pre-tool-use-finish-guard.sh' |
    grep -E '^[-+]' | grep -vE '^(\+\+\+|---) ' || true)
  check "$changed" "+#   tasks_done: [ids]            (optional: work step on a Reeve spec ticket only)
+#   spec_delta: none | <folder>  (optional: work step on a plain ticket in a repo with specs)
+#   <key>: <value>               (optional: a key an active extension declares
+#                                 in its manifest's handshake_keys, docs/extensions.md)
-# ccm_handshake_problem ALLOWED: read text on stdin and print what is wrong
-# with the handshake that ends it, or nothing when it is valid. ALLOWED is a
-# space-separated list of accepted status values; each caller passes its own.
+_ccm_handshake_dir=\$(cd \"\$(dirname \"\${BASH_SOURCE[0]}\")\" && pwd)
+
+# ccm_handshake_extra_keys: the handshake keys the active extensions declare,
+# space-separated, or nothing when none are active or they cannot be read.
+ccm_handshake_extra_keys() {
+  \"\$_ccm_handshake_dir/../bin/ccm-ext\" handshake-keys 2>/dev/null | grep -E '^[a-z][a-z0-9_]*\$' | tr '\\n' ' ' || true
+}
+
+# ccm_handshake_problem ALLOWED [EXTRA]: read text on stdin and print what is
+# wrong with the handshake that ends it, or nothing when it is valid. ALLOWED
+# is a space-separated list of accepted status values; each caller passes its
+# own. EXTRA is a space-separated list of more accepted keys, by default the
+# active extensions' keys (ccm_handshake_extra_keys).
-  awk -v allowed=\"\$1\" '
+  local extra
+  if [ \$# -ge 2 ]; then extra=\$2; else extra=\$(ccm_handshake_extra_keys); fi
+  awk -v allowed=\"\$1\" -v extra=\"\$extra\" '
+    BEGIN { m = split(extra, ek, \" \"); for (i = 1; i <= m; i++) xk[ek[i]] = 1 }
+        if (l ~ /^[[:space:]]*tasks_done:/) continue
+        if (l ~ /^[[:space:]]*spec_delta:/) continue
+        if (match(l, /^[[:space:]]*[a-z][a-z0-9_]*:/)) { k = substr(l, RSTART, RLENGTH - 1); sub(/^[[:space:]]+/, \"\", k); if (k in xk) continue }
+#   Review stats: \`ccm-review-route --record\` without \`--local\`.
+#     Autonomous: denied. The tracked context/review-stats.json it would modify
+#     gets committed after the review, moving the PR head off the reviewed
+#     commit, and a merge gate bound to that head parks the PR (AIE-321).
+#     Interactive: allowed.
+#   Run record spec_delta: a \`gh pr comment\`, \`gh pr edit\`, \`gh pr create\`,
+#     \`gh issue comment\`, or \`gh api\` whose body (in the command, as a heredoc
+#     or an argument, or in a --body-file, -F, --input, or body=@ file) holds a
+#     version 2 run record ({\"ccmagic\": {\"version\": 2, ...}}) without an
+#     \`openspec\` key, for a PR whose base has openspec/specs/. The guard runs
+#     \`ccm-spec-delta record HEAD_SHA BASE\`; when it names an archive folder
+#     and the record's \`spec_delta\` is missing or different, the post is
+#     denied, so Reeve's gate never parks the PR with spec-mismatch for a
+#     key the run left out (RD-174).
+#     BASE is the PR's base tip as GitHub reports it (baseRefOid), fetched
+#     when the checkout lacks it, never a local ref that may be stale.
+#     Autonomous: denied. No override.
+#     Interactive: denied until the user confirms; the command is then
+#     prefixed with CCMAGIC_ALLOW_SPEC_DELTA=1.
+#     Fails open: when the record, the base, or the script's answer cannot be
+#     read, the post goes ahead and Reeve's gate still checks it. Not read: a
+#     body built with \$(...), a body file named through a variable or by a
+#     relative path after a cd, and posts made through an MCP tool.
-has() { printf '%s' \"\$cmd\" | grep -qE \"\$1\"; }
+# A here-string, not a pipe: under pipefail, grep -q exiting at its first match
+# can kill the writer with SIGPIPE on a body bigger than the pipe buffer, and
+# the pipeline then reports no match.
+has() { grep -qE \"\$1\" <<<\"\$cmd\"; }
+is_record=false
+has 'ccm-review-route[^;&|]*[[:space:]]--record([[:space:]=]|\$)' && is_record=true
+# A post that may carry a run record: checked below once the body is read.
+is_post=false
+has \"\${seg}\${envs}gh[[:space:]]+(pr[[:space:]]+(comment|edit|create)|issue[[:space:]]+comment|api)([[:space:]]|\$)\" && is_post=true
-if [ \"\$is_merge\$is_push\$is_add\$is_commit\" = falsefalsefalsefalse ]; then
+if [ \"\$is_merge\$is_push\$is_add\$is_commit\$is_record\$is_post\" = falsefalsefalsefalsefalsefalse ]; then
+# ---- review stats (autonomous only) ----------------------------------------
+
+if [ \"\$is_record\" = true ] && [ \"\$autonomous\" = true ] && ! has 'ccm-review-route[^;&|]*[[:space:]]--local([[:space:]]|\$)'; then
+  deny \"ccmagic: an autonomous run records review stats with --local (ccm-review-route --record NAME=N,... --local), so the tracked context/review-stats.json stays unmodified. A modified tracked file gets committed after the review and moves the PR head off the commit the review names.\"
+fi
+
+# ---- run record spec_delta -------------------------------------------------
+
+# post_text: the text a post command sends: the command itself (a heredoc body
+# is part of it), the same with \\\" \\\\ \\\$ and \\\` unescaped when the record sits
+# in a double-quoted argument, the same with '\\'' turned back into ' when it
+# sits in a single-quoted one, and every body file it names by a literal path.
+# Not read: a body built with \$(...), a file named through a variable, or a
+# relative path after a cd in the same command.
+post_text() {
+  local f
+  printf '%s\\n' \"\$cmd\"
+  if has '\\\\\"ccmagic\\\\\"'; then perl -pe 's/\\\\([\"\\\\\\\$\`])/\$1/g' <<<\"\$cmd\"; fi
+  case \$cmd in *\"'\\\\''\"*) perl -pe \"s/'\\\\\\\\''/'/g\" <<<\"\$cmd\" ;; esac
+  while IFS= read -r f; do
+    [ -n \"\$f\" ] && [ \"\$f\" != - ] && [ -f \"\$f\" ] && [ -r \"\$f\" ] && cat -- \"\$f\" && echo
+  done < <(printf '%s' \"\$cmd\" | perl -ne '
+    while (/(?:--body-file|--input|(?<![\\w-])-F)(?:=|\\s+)([\"\\x27]?)([^\\s\"\\x27;&|]+)\\1/g) { print \"\$2\\n\" }
+    while (/\\bbody=@([\"\\x27]?)([^\\s\"\\x27;&|]+)\\1/g) { print \"\$2\\n\" }')
+}
+
+# run_records: every version 2 run record in the post, one compact JSON object
+# per line. Text that does not parse is skipped.
+run_records() {
+  local text chunk
+  text=\$(post_text 2>/dev/null)
+  case \$text in *'\"ccmagic\"'*) ;; *) return 0 ;; esac
+  while IFS= read -r -d '' chunk; do
+    jq -c -n 'input | select(type == \"object\" and (.ccmagic | type) == \"object\" and .ccmagic.version == 2)' <<<\"\$chunk\" 2>/dev/null || true
+  done < <(printf '%s' \"\$text\" | perl -0777 -ne 'while (/\\{\\s*\"ccmagic\"\\s*:/g) { print substr(\$_, \$-[0]), \"\\0\" }')
+}
+
+if [ \"\$is_post\" = true ] && { [ \"\$autonomous\" = true ] || ! has_prefix CCMAGIC_ALLOW_SPEC_DELTA; }; then
+  while IFS= read -r rec; do
+    [ -n \"\$rec\" ] || continue
+    # A Reeve spec ticket's record carries an \`openspec\` key and no
+    # spec_delta; a record without a PR or a head binds to nothing to check.
+    jq -e '.ccmagic | has(\"openspec\") | not' <<<\"\$rec\" >/dev/null || continue
+    rec_head=\$(jq -r '.ccmagic.head_sha // empty | strings' <<<\"\$rec\")
+    rec_pr=\$(jq -r '.ccmagic.pr // empty | numbers' <<<\"\$rec\")
+    rec_repo=\$(jq -r '.ccmagic.repo // empty | strings' <<<\"\$rec\")
+    { [ -n \"\$rec_head\" ] && [ -n \"\$rec_pr\" ]; } || continue
+    git rev-parse --verify --quiet \"\$rec_head^{commit}\" >/dev/null 2>&1 || continue
+    # The base tip as GitHub has it, not the local ref, which can be stale:
+    # Reeve's gate lists the PR's files from the merge base with that tip, and
+    # a stale one would count another PR's archive folder as this PR's.
+    base=\$(gh pr view \"\$rec_pr\" \${rec_repo:+--repo \"\$rec_repo\"} --json baseRefName,baseRefOid 2>/dev/null) || continue
+    base_name=\$(jq -r '.baseRefName // empty | strings' <<<\"\$base\" 2>/dev/null)
+    base_ref=\$(jq -r '.baseRefOid // empty | strings' <<<\"\$base\" 2>/dev/null)
+    [[ \$base_ref =~ ^[0-9a-f]{40}\$ ]] || continue
+    if ! git rev-parse --verify --quiet \"\$base_ref^{commit}\" >/dev/null 2>&1; then
+      git fetch --quiet origin \"\$base_ref\" >/dev/null 2>&1 ||
+        { [ -n \"\$base_name\" ] && git fetch --quiet origin \"refs/heads/\$base_name\" >/dev/null 2>&1; } || true
+      git rev-parse --verify --quiet \"\$base_ref^{commit}\" >/dev/null 2>&1 || continue
+    fi
+    # The rule applies only when the base has openspec/specs/ (SKILL.md Step 6).
+    grep -q '/spec\\.md\$' < <(git ls-tree -r --name-only \"\$base_ref\" -- openspec/specs 2>/dev/null) || continue
+    sd=\$(\"\$bin/ccm-spec-delta\" record \"\$rec_head\" \"\$base_ref\" 2>/dev/null) || continue
+    want=\$(jq -r '.spec_delta // empty | strings' <<<\"\$sd\" 2>/dev/null)
+    [ -n \"\$want\" ] || continue
+    why=\$(jq -r --arg w \"\$want\" '.ccmagic | if has(\"spec_delta\") | not then \"has no spec_delta key\"
+      elif .spec_delta == \$w then \"\"
+      elif .spec_delta == null then \"has \\\"spec_delta\\\": null\"
+      elif .spec_delta == \"\" then \"has an empty spec_delta\"
+      else \"has \\\"spec_delta\\\": \\(.spec_delta | tojson)\" end' <<<\"\$rec\")
+    [ -n \"\$why\" ] || continue
+    msg=\"ccmagic: the run record for PR #\$rec_pr \$why, but the PR head \${rec_head:0:7} adds the archive folder \$want (ccm-spec-delta record \$rec_head \$base_ref). Reeve's gate parks the PR with spec-mismatch when they differ. Set \\\"spec_delta\\\": \\\"\$want\\\" as the last key inside ccmagic, right after follow_ups (before ci, when present), and post again.\"
+    if [ \"\$autonomous\" = true ]; then deny \"\$msg\"; fi
+    deny \"\$msg Only if the user explicitly says the record is right as it is, rerun the same command prefixed with CCMAGIC_ALLOW_SPEC_DELTA=1.\"
+  done < <(run_records)
+fi
+
-      deny \"ccmagic: autonomous runs never force-push (target: \${target:-unknown}). If the branch has diverged, rebase onto the remote (git pull --rebase) and push normally; if that conflicts, return needs-human.\"
+      deny \"ccmagic: autonomous runs never force-push (target: \${target:-unknown}). If the branch has diverged, rebase onto the remote (git pull --rebase origin \${target:-<branch>}) and push normally; if that conflicts, return needs-human.\"
-  awk '/^## /{ on = (\$0 ~ /^## Always Include/); next } on && /^- /{ sub(/^- +/, \"\"); print }' \"\$f\" | grep -qxF -- \"\$1\"
+  grep -qxF -- \"\$1\" < <(awk '/^## /{ on = (\$0 ~ /^## Always Include/); next } on && /^- /{ sub(/^- +/, \"\"); print }' \"\$f\")
-     ! printf '%s' \"\$subject\" | grep -qE \"\$CCM_COMMIT_PATTERN\"; then
+     ! grep -qE \"\$CCM_COMMIT_PATTERN\" <<<\"\$subject\"; then
-  ccmagic:auto-work|ccmagic:auto-feedback|ccmagic:auto-validate|ccmagic:auto-finish|ccmagic:auto-push) allowed=\"done needs-human\" ;;
+  ccmagic:auto-work|ccmagic:auto-feedback|ccmagic:auto-validate|ccmagic:auto-finish|ccmagic:auto-push|ccmagic:auto-visual) allowed=\"done needs-human\" ;;
-  r=\"\$lead Continue from Step 0: read autonomous-contract.md, run ccm-context, then run Steps 1 to 6 through run_step. If the work step finds the change already made and the PR open, that is its done. \$end_rule\"
+  r=\"\$lead Continue from Step 0: read autonomous-contract.md, run ccm-base-sync sync --push (Step 0 item 0), then ccm-context, then Step 0b when the sync returned conflicting, then Steps 1 to 6 through run_step. If the work step finds the change already made and the PR open, that is its done. \$end_rule\""
  git -C "$ROOT" show "$SPEC_BASELINE:hooks/hooks.json" | jq -S . >"$T/hooks-base"
  jq -S 'del(.hooks.PreToolUse[] | select(.matcher == "Agent|Task" and .hooks == [{type: "command",
    command: "bash \"${CLAUDE_PLUGIN_ROOT}/hooks/pre-tool-use-finish-guard.sh\"", timeout: 10}]))' \
    "$ROOT/hooks/hooks.json" >"$T/hooks-now"
  cmp -s "$T/hooks-base" "$T/hooks-now" || { diff "$T/hooks-base" "$T/hooks-now" | sed 's/^/    /'; return 1; }
}

# A spec ticket's run record is the ordinary template with the openspec key
# added last inside "ccmagic"; the ordinary template is the baseline's.
skills_run_record_openspec_key_only_for_spec_tickets() {
  local f base spec frag missing=
  frag=', "openspec": {"change": "{spec.change}", "section": {spec.section: a number, or "archive"}, "tasks_done": [{"task id", ...}]}'
  for f in skills/auto-ticket/SKILL.md skills/auto-ticket/autonomous-contract.md; do
    # The ordinary template, as the file has it now; that it matches the
    # baseline is the unchanged-since-baseline test's job.
    base=$(grep -m1 '^{"ccmagic": ' "$ROOT/$f")
    spec=$(awk '$0 == "<!-- ccmagic:spec-only -->" { b = 1 } $0 == "<!-- /ccmagic:spec-only -->" { b = 0 } b && /^\{"ccmagic": /' "$ROOT/$f")
    [ "$spec" = "${base%\}\}}$frag}}" ] || missing+=" $f:spec-template"
    [[ $spec == *'"version": 2'* ]] || missing+=" $f:version"
    strip_spec_only "$ROOT/$f" | grep '"openspec"' >/dev/null && missing+=" $f:key-outside-block"
    [ "$(strip_spec_only "$ROOT/$f" | grep -m1 '^{"ccmagic": ')" = "$base" ] || missing+=" $f:ordinary-template-in-block"
  done
  check "${missing# }" ""
}

# A plain ticket's run record is the ordinary template with the spec_delta
# key added last inside "ccmagic", only inside a plain-delta block (RV-100).
skills_run_record_spec_delta_key_only_for_plain_deltas() {
  local f base plain frag missing=
  frag=', "spec_delta": "{spec_delta: none, or openspec/changes/archive/<folder>}"'
  for f in skills/auto-ticket/SKILL.md skills/auto-ticket/autonomous-contract.md; do
    base=$(grep -m1 '^{"ccmagic": ' "$ROOT/$f")
    plain=$(awk '$0 == "<!-- ccmagic:plain-delta -->" { b = 1 } $0 == "<!-- /ccmagic:plain-delta -->" { b = 0 } b && /^\{"ccmagic": /' "$ROOT/$f")
    [ "$plain" = "${base%\}\}}$frag}}" ] || missing+=" $f:plain-template"
    strip_spec_only "$ROOT/$f" | grep '"spec_delta"' >/dev/null && missing+=" $f:key-outside-block"
  done
  # The work agent and the contract's handshake name the line; the hook accepts it.
  grep -qF 'spec_delta: none' "$ROOT/agents/auto-work.md" || missing+=" auto-work"
  # shellcheck source=hooks/lib-handshake.sh
  printf 'x\nstatus: done\nreason: r\nfollow_ups: []\nspec_delta: none\n' | (. "$HOOKS/lib-handshake.sh"; ccm_handshake_problem "done needs-human") | grep . && missing+=" hook"
  check "${missing# }" ""
}

# The standalone skills are not on any ticket path: no ticket-path skill,
# agent, hook, script, or the Cyrus deployment doc names them or the script
# they bring, and none of them existed at the baseline (RV-84).
skills_standalone_not_on_ticket_path() {
  local name f pat hits=
  local paths=(skills/auto-ticket skills/work-ticket skills/finish-ticket skills/review-ticket skills/pr-feedback
    skills/validate skills/review skills/push skills/pr agents hooks bin/ccm-openspec-scope bin/ccm-spec-block
    bin/ccm-finish-guard docs/cyrus-deployment.md)
  git -C "$ROOT" rev-parse -q --verify "$SPEC_BASELINE^{commit}" >/dev/null || { echo "    baseline $SPEC_BASELINE is not in this clone (CI needs fetch-depth: 0)"; return 1; }
  for name in "${STANDALONE_SKILLS_SINCE_BASELINE[@]}" "${STANDALONE_SCRIPTS_SINCE_BASELINE[@]}"; do
    if [ -d "$ROOT/skills/$name" ] || [ ! -e "$ROOT/bin/$name" ]; then
      git -C "$ROOT" cat-file -e "$SPEC_BASELINE:skills/$name" 2>/dev/null && hits+=" $name:at-baseline"
      [ -f "$ROOT/skills/$name/SKILL.md" ] || hits+=" $name:no-skill"
    fi
    # A skill is named as ccmagic:<name> or by its folder: "propose" is also
    # an ordinary word in the ticket-path prose.
    if [ -d "$ROOT/skills/$name" ]; then pat=(-e "ccmagic:$name" -e "skills/$name"); else pat=(-e "$name"); fi
    for f in $(git -C "$ROOT" grep -lF "${pat[@]}" -- "${paths[@]}" || true); do hits+=" $name:$f"; done
  done
  check "${hits# }" ""
}

# decision_shape: reads a follow-up item as Reeve's decisionShape does
# (reeve src/findings/batch.ts, RV-221): drops the `needs a decision:` label,
# takes the lettered `A:` or `(A)` markers in order from A, and the
# recommendation only after the last marker, as `Recommended: <A-F>` or
# `recommend option <A-F>`, and only when it names one of them. Prints the question, each
# option, and the recommended letter, one per line, or nothing when the item
# names fewer than two options.
decision_shape() {
  perl -e '
    my $t = join(" ", @ARGV); $t =~ s/\s+/ /g; $t =~ s/^\s*needs a decision:\s*//i; $t =~ s/^\s+|\s+$//g;
    my @m;
    while ($t =~ /(^|[\s(;,])\(?([A-F])[):]\s+/g) {
      next unless $2 eq chr(65 + @m);
      push @m, [ $-[0] + length($1), $+[0] ];
    }
    exit 0 if @m < 2;
    my $tail = substr($t, $m[-1][1]);
    my ($rec, $end) = (undef, length $t);
    if ($tail =~ /(?:\bRecommended:\s*|\b[Rr]ecommend(?:s|ed)?\s+option\s+)\(?([A-F])\)?(?!\w)/) { $rec = $1; $end = $m[-1][1] + $-[0]; }
    my $n = sub { my ($s, $c) = @_; my $k = () = $s =~ /\Q$c\E/g; $k };
    my @o;
    for my $i (0 .. $#m) {
      my $s = substr($t, $m[$i][1], ($i < $#m ? $m[$i + 1][0] : $end) - $m[$i][1]);
      $s =~ s/\s+or$//i; $s =~ s/[\s.;,]+$//;
      $s = substr($s, 1) if $s =~ /^\(/ && $n->($s, "(") > $n->($s, ")");
      $s = substr($s, 0, -1) if $s =~ /\)$/ && $n->($s, ")") > $n->($s, "(");
      $s =~ s/[\s.;,]+$//; exit 0 if $s eq ""; push @o, $s;
    }
    (my $q = substr($t, 0, $m[0][0])) =~ s/[\s:;,(-]+$//;
    $rec = undef unless defined $rec && grep { chr(65 + $_) eq $rec } 0 .. $#m;
    print join("\n", $q, map({ chr(65 + $_) . ": $o[$_]" } 0 .. $#o), "Recommended: " . ($rec // "none")), "\n";
  ' -- "$1"
}

# RV-221: a `needs a decision:` follow-up carries concrete lettered options,
# each with its cost, and a recommendation, in the one-line form Reeve reads,
# so Reeve shows the owner those options and its auto-decide can answer.
# shellcheck disable=SC2016 # literal backticks in the markdown being matched
skills_decision_follow_up_form() {
  local c=$ROOT/skills/auto-ticket/autonomous-contract.md r=$ROOT/skills/review-ticket/SKILL.md missing='' ex form
  form='`needs a decision: [{severity}] {file}:{line} {the problem, in one sentence}. A: {option} (cost: {cost}). B: {option} (cost: {cost}). Recommended: {letter}. {why, in one sentence}`'
  # The one form, word for word, in the contract and the review step; pr-feedback's without the severity.
  section "$c" '^## 11\. Finding policy' '^## 12' | qgrep -F "$form" || missing+=" contract:form"
  grep -F '**Decision follow-ups**' "$r" | qgrep -F "$form" || missing+=" review:form"
  qgrep -F "${form/\[\{severity\}\] /}" "$ROOT/skills/pr-feedback/SKILL.md" || missing+=" feedback:form"
  qgrep -F 'lettered options `A:` and `B:` each with `(cost: ...)`, and `Recommended: {letter}. {why}`' "$ROOT/agents/auto-review.md" || missing+=" agent:form"
  qgrep -F 'Reeve builds its decision question from that text alone' "$ROOT/skills/auto-ticket/follow-up-record.md" || missing+=" record:reeve"
  qgrep -F 'When the item gives its options and recommendation (contract §11, *Decision follow-ups*), use those' "$ROOT/skills/auto-ticket/SKILL.md" || missing+=" auto:filed"
  qgrep -F 'in the §11 *Decision follow-ups* form' "$c" || missing+=" contract:file_followup"
  # The work step: a fix pass's decision decline and its own decision items (review of PR #134, item 1).
  qgrep -F 'for a `needs a decision` decline, `{why}` is the problem, the lettered options each with `(cost: ...)`, and `Recommended: {letter}. {why}`' "$ROOT/skills/work-ticket/SKILL.md" || missing+=" work:decline"
  qgrep -F "${form/\[\{severity\}\] /}" "$ROOT/skills/work-ticket/SKILL.md" || missing+=" work:form"
  qgrep -F 'not as a sentence ending in "needs a human decision"' "$ROOT/skills/work-ticket/SKILL.md" || missing+=" work:no-sentence"
  qgrep -F 'including a fix pass'"'"'s `declined: needs a decision:` reason' "$ROOT/agents/auto-work.md" || missing+=" auto-work:form"
  # Step 6 takes for: only from the item (item 7).
  qgrep -F 'the recommended option'"'"'s `for:` is the `Recommended:` reason' "$ROOT/skills/auto-ticket/SKILL.md" || missing+=" auto:for-rec"
  qgrep -F 'Never invent a `for:`.' "$ROOT/skills/auto-ticket/SKILL.md" || missing+=" auto:no-invented-for"
  # The release: both manifests carry one version, at least 3.35.0.
  local pv mv
  pv=$(jq -r '.version // "null"' "$ROOT/.claude-plugin/plugin.json"); mv=$(jq -r '.plugins[0].version // "null"' "$ROOT/.claude-plugin/marketplace.json")
  [ "$pv" != null ] && [ "$pv" = "$mv" ] || missing+=" version-mismatch:$pv/$mv"
  # The rules Reeve's parser depends on.
  for k in 'never "make the change" or "keep the current behavior" alone' 'keep the item under 500 characters' 'the word "recommend" only in the `Recommended:` part' \
    'with `C:` and `D:` only for real extra options and never `E:` or later' 'Reeve reads any capital A to F after the start, a space, `(`, `;`, or `,`' 'not `plan B: slower` or `see (B) above`'; do
    grep -F '**Decision follow-ups**' "$r" | qgrep -F "$k" || missing+=" review:rule[$k]"
  done
  for k in '"Make the change", "fix it", or "keep the current behavior" alone is not an option' 'under 500 characters (Reeve keeps the first 600)' \
    'Reeve reads any capital A to F that follows the start of the text, a space, `(`, `;`, or `,` (with an optional `(` before the letter) and is followed by `)` or `:` and a space as an option marker' \
    '(`plan B is slower`, not `plan B: slower` or `see (B) above`)' 'Add `C:` and `D:` only for real extra options, never `E:` or later.' 'writes `{why}` the same way'; do
    section "$c" '^## 11\. Finding policy' '^## 12' | qgrep -F "$k" || missing+=" contract:rule[$k]"
  done
  # The release, and its install order: Reeve keeps 600 characters first.
  for k in "Upgrade Reeve first" "only after Reeve's change for RV-221 (devondragon/reeve#371) is deployed there" \
    'shows the item'"'"'s options with no recommendation' 'drops the closing parenthesis of the last option'"'"'s `(cost: ...)`' 'When `B:` starts past 300, it shows its two generic options'; do
    section "$ROOT/CHANGELOG.md" '^## \[3\.35\.0\]' '^## \[3\.34\.0\]' | qgrep -F "$k" || missing+=" changelog[$k]"
  done
  [ "$(printf '%s\n' 3.35.0 "$pv" | sort -V | head -1)" = 3.35.0 ] || missing+=" version-old:$pv"
  # The contract's example is one line under 500 characters that Reeve reads
  # as a question with three options, each with its cost, and a recommendation.
  ex=$(section "$c" '^\*\*Decision follow-ups\.\*\*' '^\*\*The review verdict' | awk '/^```text$/ { inb = 1; next } inb && /^```$/ { exit } inb')
  [ "$(printf '%s\n' "$ex" | wc -l | tr -d ' ')" = 1 ] || missing+=" example:lines"
  [ "${#ex}" -lt 500 ] || missing+=" example:length:${#ex}"
  check "${missing# }
$(decision_shape "$ex")" "
[Medium] src/api/index.ts:40 Every API request reloads the whole search index from disk.
A: cache the index per process and reload it when the file changes (cost: about 40 lines and a file watcher)
B: keep reloading on each request (cost: about 200 ms per request)
C: build the index once at startup and require a restart after edits (cost: stale results until a restart)
Recommended: A"
}

# The parser the test above uses reads items as Reeve does: a generic or
# unlettered item has no options, a recommendation must name an option, and
# an option keeps its own parentheses.
skills_decision_shape_reads_as_reeve() {
  check "$(decision_shape 'needs a decision: Cache the tree? A: cache per tick; B: read every time. Recommended: B, reads are cheap')" \
    "Cache the tree?
A: cache per tick
B: read every time
Recommended: B"
  check "$(decision_shape 'Which store? (A) SQLite (B) Postgres (C) files')" "Which store?
A: SQLite
B: Postgres
C: files
Recommended: none"
  check "$(decision_shape 'Pick one: A: keep; B: drop. Recommended: D' | tail -1)" "Recommended: none"
  check "$(decision_shape 'needs a decision: [High] every request reloads the index; make the change or keep it')" ""
  check "$(decision_shape 'Plan A: do it all')" ""
  # An empty option gives no shape, as in Reeve.
  check "$(decision_shape 'Which? A: ; B: y. Recommended: B')" ""
  check "$(decision_shape 'Retry? A: keep the backoff recommended a while ago (cost: none). B: drop it (cost: load). Recommended: B. Load matters.')" "Retry?
A: keep the backoff recommended a while ago (cost: none)
B: drop it (cost: load)
Recommended: B"
}

# ---- ccm-followup-check (issue 112) -----------------------------------------

fu_check() { OUT=$("$BIN/ccm-followup-check" "$@" 2>"$T/stderr") && RC=0 || RC=$?; }
fu_rules() { jq -r '[.problems[].rule] | join(",")' <<<"$OUT"; }

# fu_decision: a follow-up that needs a decision, in the q1/A/B shape.
fu_decision() {
  printf '%s\n' 'Raised by the review step on PR #7 (ENG-1).' '' \
    '**q1.** Should the auth guard cover GET /api/me?' \
    '- A: Intercept GET /api/me in the guard (for: one place to enforce; against: one more request per page)' \
    '- B: Reword the rule to exclude it (for: no code change; against: the route stays unguarded)' \
    'Recommended: A. The guard already sees every other route.' '' \
    'Follow-up key: AuthGuard.canActivate'
}

# fu_change: a follow-up with no open decision: one finding, a goal, a change
# naming the file, what is out of scope, and acceptance criteria (RV-175).
fu_change() {
  # shellcheck disable=SC2016 # literal backticks
  printf '%s\n' 'Raised by the review step on PR #7 (ENG-1).' '' \
    'Goal: CIDR matching rejects a prefix length over 32.' '' '## Change' '' \
    '`src/net/abuse.ts`: make `AbuseManager.ipMatchesCIDR` reject a prefix length over 32.' '' \
    '## Out of scope' '' '- IPv6 prefixes.' '' \
    '## Acceptance criteria' '' '- [ ] `ipMatchesCIDR("10.0.0.1", "10.0.0.0/33")` returns false.' '' \
    'Follow-up key: AbuseManager.ipMatchesCIDR'
}

# fu_change_old: the change shape before 3.31.0, with no goal and no out of
# scope section, as earlier runs drafted and filed it.
fu_change_old() { fu_change | sed '/^Goal: /,/^$/d; /^## Out of scope/,/^- IPv6/d' | cat -s; }

followup_decision_shape_passes() {
  fu_check < <(fu_decision)
  check "$RC,$(jqval .pass),$(jqval .shape),$(jqval .questions),$(fu_rules)" "0,true,decision,1,"
  # Linear may turn line endings into CRLF; a second question is q2.
  fu_check < <(fu_decision | sed '$d'; printf '%s\n' '**q2.** Keep the old route?' \
    '- A: Yes (for: clients use it; against: two paths)' '- B: No (for: one path; against: a breaking change)' \
    'Recommended: B. Nothing calls it.' 'Follow-up key: AuthGuard.canActivate' | sed 's/$/\r/')
  check "$RC,$(jqval .questions),$(fu_rules)" "0,2,"
  # An option may leave out for: when its source item stated none (Step 6, RV-221).
  fu_check < <(fu_decision | sed 's/^- B: Reword the rule to exclude it (for: no code change; against:/- B: Reword the rule to exclude it (against:/')
  check "$RC,$(fu_rules)" "0,"
}

followup_change_shape_passes() {
  fu_check < <(fu_change)
  check "$RC,$(jqval .pass),$(jqval .shape),$(jqval .old_shape),$(fu_rules),$(jqval '.warnings | length')" "0,true,change,false,,0"
  # Any list marker counts as a checkable item.
  fu_check < <(fu_change | sed 's/^- \[ \] /1. /')
  check "$RC" "0"
  # A file is a backticked token with a slash, a short extension, or a known
  # extensionless name; a symbol alone is not one.
  # shellcheck disable=SC2016 # literal backticks
  fu_check < <(fu_change | sed 's|^`src/net/abuse.ts`: make `AbuseManager.ipMatchesCIDR`|In `Makefile`, make `AbuseManager.ipMatchesCIDR`|')
  check "$RC,$(fu_rules)" "0,"
  # shellcheck disable=SC2016 # literal backticks
  fu_check < <(fu_change | sed 's|^`src/net/abuse.ts`: make |Make |')
  check "$RC,$(fu_rules)" "1,change-file-missing"
  # Longer and framework extensions, a :line suffix, a dot name, and known
  # extensionless names are files; dotted symbols are not, and neither is a
  # bare *.json name that is not a well-known root file.
  local tok got=''
  for tok in build.gradle application.properties Main.svelte src/net/abuse.ts:42 abuse.ts:10-12 \
    .gitignore LICENSE Makefile Dockerfile package.json tsconfig.build.json \
    res.json user.id config.get AbuseManager.ipMatchesCIDR 'x()'; do
    # shellcheck disable=SC2016 # literal backticks
    fu_check < <(fu_change | sed "s|^\`src/net/abuse.ts\`: make \`AbuseManager.ipMatchesCIDR\`|\`$tok\`: make it|")
    got+=" $tok:$RC"
  done
  check "${got# }" "build.gradle:0 application.properties:0 Main.svelte:0 src/net/abuse.ts:42:0 abuse.ts:10-12:0 .gitignore:0 LICENSE:0 Makefile:0 Dockerfile:0 package.json:0 tsconfig.build.json:0 res.json:1 user.id:1 config.get:1 AbuseManager.ipMatchesCIDR:1 x():1"
}

# A description in the shape before 3.31.0 fails the new rules, and passes with
# an old-shape warning only as a carried-over description, so an earlier run's
# draft is still filed as it is (RV-175).
followup_change_old_shape() {
  fu_check < <(fu_change_old)
  check "$RC,$(jqval .old_shape),$(fu_rules)" "1,true,goal-missing,scope-missing"
  fu_check --carried-over < <(fu_change_old)
  check "$RC,$(jqval .pass),$(jqval .old_shape),$(fu_rules),$(jq -r '[.warnings[].rule] | join(",")' <<<"$OUT")" "0,true,true,,old-shape"
  # The old shape still needs its own sections.
  fu_check --carried-over < <(fu_change_old | sed '/^## Acceptance criteria/,/^- \[ \]/d')
  check "$RC,$(fu_rules)" "1,criteria-missing"
  # A description with a goal or an out of scope section is in the new shape,
  # and --carried-over does not relax it.
  fu_check --carried-over < <(fu_change | sed '/^## Out of scope/,/^- IPv6/d')
  check "$RC,$(jqval .old_shape),$(fu_rules)" "1,false,scope-missing"
  fu_check --carried-over < <(fu_change | sed '/^Goal: /d')
  check "$RC,$(jqval .old_shape),$(fu_rules)" "1,false,goal-missing"
  # A decision is never in the old shape.
  fu_check --carried-over < <(fu_decision)
  check "$RC,$(jqval .old_shape),$(jqval '.warnings | length')" "0,false,0"
}

# A criterion that asks for a whole-suite result names the file of its test,
# since failures the ticket does not touch can block it (RD-145 and RD-146,
# 3.32.0). A carried-over draft only warns, so it is still filed.
followup_change_whole_suite() {
  # shellcheck disable=SC2016 # literal backticks
  local rd='- [ ] The test passes on 20 consecutive runs of the full `npm test` suite.'
  fu_check < <(fu_change | sed "s|^- \[ \] .*|$rd|")
  check "$RC,$(fu_rules),$(jq -r '.problems[0].detail' <<<"$OUT" | grep -c 'line 15 ')" "1,criteria-whole-suite,1"
  fu_check --carried-over < <(fu_change | sed "s|^- \[ \] .*|$rd|")
  check "$RC,$(jqval .pass),$(fu_rules),$(jq -r '[.warnings[].rule] | join(",")' <<<"$OUT")" "0,true,,criteria-whole-suite"
  # An old-shape carried-over draft gets both warnings.
  fu_check --carried-over < <(fu_change_old | sed "s|^- \[ \] .*|$rd|")
  check "$RC,$(jq -r '[.warnings[].rule] | join(",")' <<<"$OUT")" "0,old-shape,criteria-whole-suite"
  # The other phrasings, in any case and any list marker.
  local item got=''
  for item in '- All tests pass.' '* The whole test suite is green.' '1. The entire suite passes.' \
    '- [ ] Every test passes in CI.' '- [ ] The Full Suite passes.'; do
    fu_check < <(fu_change | sed "s|^- \[ \] .*|$item|")
    got+="$RC"
  done
  check "$got" "11111"
  # Plurals, one word or "of the" between all and tests, and a test file in
  # any naming convention.
  got=''
  for item in '- [ ] The full and integration suites pass.' '- [ ] All unit tests pass.' \
    '- [ ] All of the tests pass.' '- [ ] Every tests run is green.'; do
    fu_check < <(fu_change | sed "s|^- \\[ \\] .*|$item|")
    got+="$RC"
  done
  check "$got" "1111"
  got=''
  for tok in test/web/me.tsx src/__tests__/me.ts spec/me_spec.rb me.test.tsx me_test.go test_me.py MeTest.java \
    src/net/abuse.ts package.json; do
    # shellcheck disable=SC2016 # literal backticks
    fu_check < <(fu_change | sed "s|^- \\[ \\] .*|- [ ] \`shows it\` in \`$tok\` passes on 20 runs of the full suite.|")
    got+=" $tok:$RC"
  done
  check "${got# }" "test/web/me.tsx:0 src/__tests__/me.ts:0 spec/me_spec.rb:0 me.test.tsx:0 me_test.go:0 test_me.py:0 MeTest.java:0 src/net/abuse.ts:1 package.json:1"
  # A continuation line joins its item: the phrase on one line and the pass
  # word on the next is one criterion, and a test file on the next line
  # scopes it.
  fu_check < <(fu_change | sed 's|^- \[ \] .*|- [ ] The test runs 20 times in the full\
  suite and passes each time.|')
  check "$RC,$(fu_rules),$(jq -r '.problems[0].detail' <<<"$OUT" | grep -c 'line 15 ')" "1,criteria-whole-suite,1"
  # shellcheck disable=SC2016 # literal backticks
  fu_check < <(fu_change | sed 's|^- \[ \] .*|- [ ] `shows it` passes on 20 runs of the full suite,\
  in `test/web/me.test.tsx`.|')
  check "$RC" "0"
  # Without a pass word it is not a result the ticket must reach.
  fu_check < <(fu_change | sed 's|^- \[ \] .*|- [ ] The full suite runs in under a minute.|')
  check "$RC" "0"
  # The scoped form names the test and its file, and passes.
  # shellcheck disable=SC2016 # literal backticks
  fu_check < <(fu_change | sed 's|^- \[ \] .*|- [ ] `shows the email` in `test/web/me.test.tsx` passes on 20 consecutive runs of the full suite; failures in other tests are reported in the PR, not fixed.|')
  check "$RC,$(fu_rules),$(jqval '.warnings | length')" "0,,0"
  # Words that only look like the phrases, and a suite line outside the
  # criteria, are not whole-suite criteria.
  fu_check < <(fu_change | sed 's|^- \[ \] .*|- [ ] The rule is fully covered by a test suite.|')
  check "$RC" "0"
  fu_check < <(fu_change | sed 's|^- IPv6 prefixes.|- Making the full suite pass.|')
  check "$RC,$(fu_rules)" "0,"
  # A decision follow-up has no criteria to check.
  fu_check < <(fu_decision | sed 's|^Recommended: A\..*|Recommended: A. All tests pass with it.|')
  check "$RC" "0"
}

followup_decision_problems() {
  # One option, no recommendation.
  fu_check < <(fu_decision | sed '/^- B:/d; /^Recommended:/d')
  check "$RC,$(fu_rules)" "1,options-too-few,recommended-missing"
  # A recommendation naming no option; an option without for/against.
  fu_check < <(fu_decision | sed 's/^Recommended: A\./Recommended: C./; s/ (for: no code.*$//')
  check "$RC,$(fu_rules)" "1,option-shape,recommended-unknown"
  # Options out of order, a question numbered wrong, a bare recommendation.
  fu_check < <(fu_decision | sed 's/^- B:/- C:/; s/^\*\*q1\./**q2./; s/^Recommended: A\..*/Recommended: A/')
  check "$RC,$(fu_rules)" "1,question-order,option-order,recommended-shape"
  # The options of RD-107, written as one sentence, are not a decision block.
  fu_check <<<'Options: intercept GET /api/me, or reword the rule. Needs a human decision.
Follow-up key: AuthGuard.canActivate'
  check "$RC,$(jqval .shape),$(fu_rules)" "1,change,change-missing,criteria-missing,goal-missing,scope-missing"
}

followup_change_problems() {
  # RD-108: extra findings, and no acceptance criteria.
  fu_check < <(fu_change | sed '/^## Acceptance criteria/,/^- \[ \]/d' | sed '$i\
Low-priority also: rename x; drop y.')
  check "$RC,$(fu_rules)" "1,extra-findings,criteria-missing"
  # Empty sections.
  fu_check < <(fu_change | sed '/^`src/d; /^- IPv6/d; /^- \[ \]/d')
  check "$RC,$(fu_rules)" "1,change-empty,scope-empty,criteria-empty"
  # The goal is the line right after the Raised by line.
  fu_check < <(fu_change | sed 's/^Goal: //')
  check "$RC,$(fu_rules)" "1,goal-missing"
  fu_check < <(fu_change | sed '1d')
  check "$RC,$(fu_rules)" "1,goal-missing"
  # The key line: missing, repeated, not last.
  fu_check < <(fu_change | sed '$d')
  check "$RC,$(fu_rules)" "1,key-missing"
  fu_check < <(fu_change; echo 'Follow-up key: other')
  check "$RC,$(fu_rules)" "1,key-repeated"
  fu_check < <(fu_change; echo 'Thanks.')
  check "$RC,$(fu_rules)" "1,key-not-last"
  # Trailing blank lines are fine.
  fu_check < <(fu_change; printf '\n\n')
  check "$RC" "0"
  fu_check extra </dev/null
  check "$RC" "4"
}

# SKILL.md states both shapes, files a decision in the decision state, and
# checks each description with ccm-followup-check; its two examples pass
# without --carried-over.
# shellcheck disable=SC2016 # literal backticks in the markdown being matched
skills_auto_ticket_follow_up_shapes() {
  local f="$ROOT/skills/auto-ticket/SKILL.md" missing='' ex shapes=''
  grep -qF '`Needs Decision`' "$f" || missing+=" decision-state"
  grep -qF '`## Acceptance criteria`' "$f" || missing+=" criteria"
  # RV-175: a change follow-up carries a goal and what is out of scope, and an
  # earlier run's draft in the old shape is checked with --carried-over.
  grep -qF '`Goal: <one sentence>`' "$f" || missing+=" goal"
  grep -qF '`## Out of scope`' "$f" || missing+=" out-of-scope"
  grep -qF 'ccm-followup-check" --carried-over' "$f" || missing+=" carried-over"
  grep -qF 'Never pass the flag for a description this run wrote' "$f" || missing+=" carried-over-only"
  # 3.32.0: a criterion checks only the ticket's own change, a flaky test is
  # named with its file, and sibling follow-ups are checked against each other.
  grep -qF 'Each criterion checks only what `## Change` changes' "$f" || missing+=" criteria-scope"
  grep -qF 'failures in other tests are reported in the PR, not fixed' "$f" || missing+=" flaky-form"
  grep -qF 'no ticket'"'"'s criteria may depend on a file another of them changes' "$f" || missing+=" batch"
  grep -qF '`criteria-whole-suite` warning' "$f" || missing+=" whole-suite-carried"
  grep -qF '`**q1.** <question>`' "$f" || missing+=" q1"
  grep -qF 'bin/ccm-followup-check' "$f" || missing+=" helper"
  grep -qF 'Low-priority also' "$f" || missing+=" one-finding"
  grep -qF 'ccm-followup-check' "$ROOT/skills/auto-ticket/autonomous-contract.md" || missing+=" contract"
  # Each example is a ```text fence holding a Follow-up key line.
  while IFS= read -r -d '' ex; do
    OUT=$(printf '%s' "$ex" | "$BIN/ccm-followup-check") || missing+=" example:$(fu_rules)"
    shapes+=" $(jqval .shape)"
  done < <(awk '/^```text$/ { inb = 1; b = ""; next } inb && /^```$/ { inb = 0; if (b ~ /\nFollow-up key: /) printf "%s%c", b, 0; next } inb { b = b $0 "\n" }' "$f")
  check "${missing# },${shapes# }" ",decision change"
}

# A criterion that only an out-of-scope change could meet fully is met as far
# as the ticket's own change can, with the other failures named in the PR
# body: work-ticket does not make the excluded change and does not park on
# it, and review-ticket does not ask for it (RD-145, 3.32.0).
# shellcheck disable=SC2016 # literal backticks in the markdown being matched
skills_criterion_out_of_scope() {
  local w="$ROOT/skills/work-ticket/SKILL.md" r="$ROOT/skills/review-ticket/SKILL.md" missing=''
  grep -qF '**A criterion that needs an out-of-scope change.**' "$w" || missing+=" work:rule"
  grep -F '**A criterion that needs an out-of-scope change.**' "$w" | qgrep -F 'do not make that change' || missing+=" work:no-change"
  grep -F '**A criterion that needs an out-of-scope change.**' "$w" | qgrep -F 'not a `needs-human` reason' || missing+=" work:no-park"
  grep -F 'stop with `needs-human` (the `reason` lists the unmet AC)' "$w" | qgrep -F '*A criterion that needs an out-of-scope change*' || missing+=" work:autonomous"
  grep -F '**A criterion that needs an out-of-scope change.**' "$r" | qgrep -F 'Never ask for the excluded change' || missing+=" review:rule"
  check "${missing# }" ""
}

# After a push that followed the PR description, the orchestrator compares
# the commits since with the description and edits only the lines they made
# false or the changes it does not mention, once before finish and before a
# park's note; a failed edit is never a park (reeve-dashboard PR #165, 3.32.0).
# shellcheck disable=SC2016 # literal backticks in the markdown being matched
skills_pr_description_refresh() {
  local a="$ROOT/skills/auto-ticket/SKILL.md" c="$ROOT/skills/auto-ticket/autonomous-contract.md"
  local p="$ROOT/skills/pr/SKILL.md" r="$ROOT/skills/pr/refresh-description.md" missing=''
  [ -f "$r" ] || missing+=" refresh:file"
  grep -qF "gh pr edit {PR_NUMBER} --body-file - <<'CCM_PR_BODY_EOF'" "$r" 2>/dev/null || missing+=" refresh:edit"
  grep -qF 'git log --first-parent --no-merges --name-only' "$r" 2>/dev/null || missing+=" refresh:commits"
  grep -qF 'Do not rewrite, reorder, or reword any other line' "$r" 2>/dev/null || missing+=" refresh:minimal"
  grep -qF '`Closes #N`' "$r" 2>/dev/null || missing+=" refresh:closes"
  grep -qF 'is never a park' "$r" 2>/dev/null || missing+=" refresh:no-park"
  grep -qF 'PR description may be stale after {sha7' "$r" 2>/dev/null || missing+=" refresh:stale"
  grep -qF 'PR description may be stale: {first error line}' "$r" 2>/dev/null || missing+=" refresh:stale-read"
  # The PR's own head and base, never local HEAD or the default branch; a
  # merge's files only where the PR changes them; a second read before the
  # edit; other failures get a line; GitLab on stdin too.
  grep -qF 'json body,headRefOid,baseRefName' "$r" 2>/dev/null || missing+=" refresh:base"
  grep -qF '{from}..{headRefOid}' "$r" 2>/dev/null || missing+=" refresh:head"
  grep -qF 'git diff --name-only origin/{base}...{headRefOid}' "$r" 2>/dev/null || missing+=" refresh:merge-files"
  grep -qF 'Read the body again right before the edit' "$r" 2>/dev/null || missing+=" refresh:reread"
  grep -qF 'Other failures, out of this ticket'"'"'s scope and not fixed here' "$r" 2>/dev/null || missing+=" refresh:other-failures"
  grep -qF "glab mr update {n} --description-file - <<'CCM_PR_BODY_EOF'" "$r" 2>/dev/null || missing+=" refresh:glab"
  # The orchestrator keeps the head the description was written for, runs
  # the check in Step 4g before Step 5, and again before a park's note.
  grep -qF 'headRefOid --jq '"'"'{number,url,title,baseRefName,headRefName,headRefOid}'"'" "$a" || missing+=" auto:step2"
  grep -qF 'Keep `headRefOid` as `described_head` only when the PR was created in this run' "$a" || missing+=" auto:described-head"
  grep -F '**4g.' "$a" | qgrep -F 'start with `other failures: `' || missing+=" auto:4g-other-failures"
  grep -F '**4g.' "$a" | qgrep -F 'with the wait-key `{run_id}-desc`' || missing+=" auto:4g-ci-wait"
  grep -F '**A criterion that needs an out-of-scope change.**' "$ROOT/skills/review-ticket/SKILL.md" | qgrep -F 'not a finding and not a missing-AC item' || missing+=" review:note"
  section "$a" '^\*\*4g\. Keep the PR description true' '^## Step 5' | qgrep -F '${CLAUDE_PLUGIN_ROOT}/skills/pr/refresh-description.md' || missing+=" auto:4g"
  grep -F '**4g.' "$a" | qgrep -F 'A failed read or edit is never a park' || missing+=" auto:4g-no-park"
  grep -qF '"PR description may be stale{ after {sha7}}: {why}"' "$a" || missing+=" auto:summary"
  grep -qF 'Step 4g cannot read or edit the PR description' "$a" || missing+=" auto:errors"
  grep -F '5. **Comment the reason**' "$c" | qgrep -F 'run its Step 4g description check now' || missing+=" contract:park"
  grep -qF '${CLAUDE_SKILL_DIR}/refresh-description.md' "$p" || missing+=" pr:open-pr"
  [ "$(wc -l <"$a")" -lt 500 ] || missing+=" auto:500-lines"
  check "${missing# }" ""
}

# ---- ccm-baseline-check and /ccmagic:spec-baseline (RV-84) ------------------

BASELINE_FIXTURE=$ROOT/tests/fixtures/baseline
BASELINE_EV=docs/openspec-baseline.md
ZERO_SHA=0000000000000000000000000000000000000000

gcommit() { git add -A && git -c user.email=t@t -c user.name=t commit -q -m "$1"; }

# bl_repo: the fixture as a repository. Its code is committed first, as
# the baseline commit the evidence header then names ($BASE_SHA), and the
# spec and evidence after it, so the checker's base is clean.
bl_repo() {
  cp -R "$BASELINE_FIXTURE/." .
  git add src test
  git -c user.email=t@t -c user.name=t commit -q -m code
  BASE_SHA=$(git rev-parse HEAD)
  bedit "$BASELINE_EV" "s/$ZERO_SHA/$BASE_SHA/"
  gcommit spec
}

# bedit FILE SED-SCRIPT: rewrite a file in place, the same on GNU and BSD sed.
bedit() { sed "$2" "$1" >"$T/bedit" && cp "$T/bedit" "$1"; }

bcheck() { run "$BIN/ccm-baseline-check" "$@"; }
brules() { jq -r '[.findings[].rule] | unique | join(",")' <<<"$OUT"; }

baseline_fixture_is_clean() {
  bl_repo
  bcheck
  check "$RC,$(jqval .clean),$(jqval .specs),$(jqval .requirements),$(jqval .scenarios),$(jqval .citations),$(jqval '.findings | length')" "0,true,1,3,6,7,0"
  check "$(jqval .untested)" "3"
  check "$(jqval .base.commit)" "$(git rev-parse HEAD)"
  # The checked-in fixture as it is, before any commit, passes too.
  cd "$T" && mkdir plain && cd plain && git init -q -b main && cp -R "$BASELINE_FIXTURE/." . && gcommit fixture
  bcheck
  check "$RC,$(brules)" "0,"
}

baseline_fixture_passes_openspec_validate() {
  if ! command -v openspec >/dev/null 2>&1; then
    echo "    skipped: openspec CLI not on PATH (CI installs @fission-ai/openspec@1.14.1)"
    return 0
  fi
  cp -R "$BASELINE_FIXTURE/." .
  OPENSPEC_TELEMETRY=0 DO_NOT_TRACK=1 openspec validate --all --strict --no-interactive >"$T/validate" 2>&1 || { sed 's/^/    /' "$T/validate"; return 1; }
}

baseline_missing_evidence_heading() {
  bl_repo
  bedit "$BASELINE_EV" 's/^### Requirement: Increment$/### Requirement: Increments/'
  bcheck
  check "$RC,$(brules)" "1,evidence-orphan-requirement,no-evidence-heading"
  check "$(jqval '.findings[] | select(.rule == "no-evidence-heading") | "\(.file):\(.line)"')" "openspec/specs/counting/spec.md:19"
}

baseline_missing_evidence_line() {
  bl_repo
  bedit "$BASELINE_EV" '/^- Scenario: At the cap\./d'
  bcheck
  check "$RC,$(brules)" "1,no-evidence-line"
  check "$(jqval '.findings[0].message')" 'scenario "At the cap" of "Increment" has no evidence line'
}

# shellcheck disable=SC2016 # literal backticks in the evidence markdown
baseline_citation_past_end_of_file() {
  bl_repo
  bedit "$BASELINE_EV" 's/`Counter:8-14`/`Counter:8-17`/'
  bcheck
  check "$RC,$(brules)" "1,citation-out-of-range"
  check "$(jqval '.findings[0].message')" "src/counter.js:8-17 is outside the file (it has 16 lines)"
  bedit "$BASELINE_EV" 's/`Counter:8-17`/`Counter:9-8`/'
  bcheck
  check "$RC,$(brules)" "1,citation-out-of-range"
}

# shellcheck disable=SC2016 # literal backticks in the evidence markdown
baseline_citation_missing_file_bare_or_without_path() {
  bl_repo
  bedit "$BASELINE_EV" 's/`src\/format.js:6`/`src\/fmt.js:6`/; s/`src\/format.js:3-5`/src\/format.js:3-5/; s/Code: `Counter:2`, `:5`/Code: `:5`/'
  bcheck
  check "$RC,$(brules)" "1,citation-bare,citation-file-missing,citation-no-path,no-citation"
  # A backticked host and port is not a citation.
  bl_reset
  printf -- '- Note: the server listens on `localhost:8080`.\n' >>"$BASELINE_EV"
  bcheck
  check "$RC,$(brules)" "0,"
}

bl_reset() { git checkout -q -- "$BASELINE_EV"; }

# shellcheck disable=SC2016 # literal backticks in the evidence markdown
baseline_missing_test_name() {
  bl_repo
  bedit "$BASELINE_EV" 's/::increments by one`/::increments by two`/; /Scenario: Single item/s/ Tests: UNTESTED\.//'
  bcheck
  check "$RC,$(brules)" "1,no-test,test-missing"
  check "$(jqval '.findings[] | select(.rule == "test-missing") | .message')" 'test "increments by two" not found in test/counter.test.js'
}

# shellcheck disable=SC2016 # literal backticks in the evidence markdown
baseline_symbol_member_test_reference() {
  bl_repo
  mkdir -p test/java
  printf 'class CounterTest {\n  void capsAtMax() {}\n}\n' >test/java/CounterTest.java
  gcommit java
  bedit "$BASELINE_EV" '/Scenario: Single item/s/Tests: UNTESTED\./Tests: `CounterTest.capsAtMax`./'
  bcheck
  check "$RC,$(brules)" "0,"
  bedit "$BASELINE_EV" 's/`CounterTest.capsAtMax`/`CounterTest.capsAt`/'
  bcheck
  check "$RC,$(brules)" "1,test-missing"
}

baseline_duplicate_names() {
  bl_repo
  bedit openspec/specs/counting/spec.md 's/^#### Scenario: At the cap$/#### Scenario: Below the cap/'
  bcheck
  check "$RC,$(brules)" "1,duplicate-scenario,evidence-orphan-scenario"
  bl_reset_all
  bedit openspec/specs/counting/spec.md 's/^### Requirement: Count display$/### Requirement: Increment/'
  bcheck
  check "$RC,$(brules)" "1,duplicate-requirement,evidence-orphan-requirement"
}

bl_reset_all() { git checkout -q -- openspec docs; }

baseline_em_or_en_dash() {
  bl_repo
  bedit "$BASELINE_EV" $'s/^- Open question: whether/- Open question: \xe2\x80\x94 whether/'
  bedit openspec/specs/counting/spec.md $'s/^Defines how a counter starts,/Defines how a counter starts \xe2\x80\x93/'
  bcheck
  check "$RC,$(brules),$(jqval '[.findings[] | "\(.file):\(.line)"] | join(" ")')" "1,dash,docs/openspec-baseline.md:30 openspec/specs/counting/spec.md:4"
}

baseline_spec_shape_limits() {
  bl_repo
  bedit openspec/specs/counting/spec.md "/^The system SHALL start a counter/s/\$/ $(printf 'The cap is checked on every start. %.0s' 1 2 3 4 5 6 7 8 9 10 11 12)/"
  bedit openspec/specs/counting/spec.md 's/^#### Scenario: Single item$/#### Scenario: One \& only/'
  bedit "$BASELINE_EV" 's/^- Scenario: Single item\./- Scenario: One \& only./'
  for n in 1 2 3; do printf '\n#### Scenario: Extra %s\n- **WHEN** x\n- **THEN** y\n' "$n" >>"$T/extra"; done
  awk -v extra="$T/extra" '{ print } /^- \*\*THEN\*\* its value stays at the cap/ { while ((getline l < extra) > 0) print l }' openspec/specs/counting/spec.md >"$T/spec"
  cp "$T/spec" openspec/specs/counting/spec.md
  bcheck
  check "$RC,$(brules)" "1,body-length,name-characters,no-evidence-line,scenario-count"
}

baseline_personal_identifier() {
  bl_repo
  bedit "$BASELINE_EV" 's/^- Open question: whether/- Open question: mail jane at example.com whether/'
  bedit openspec/specs/counting/spec.md 's/^Defines how a counter starts,/Defines how a counter starts, as Jane AT Example.COM does,/'
  bcheck
  check "$RC,$(brules),$(jqval '[.findings[] | select(.rule == "personal-identifier") | "\(.file):\(.line)"] | join(" ")')" "1,personal-identifier,docs/openspec-baseline.md:30 openspec/specs/counting/spec.md:4"
  check "$(jqval '[.findings[] | select(.rule == "personal-identifier") | .message] | unique | length')" "1"
  bl_reset_all
  bedit "$BASELINE_EV" 's/^- Open question: whether/- Open question: ask user@domain.tld whether/'
  bcheck
  check "$RC,$(jqval '[.findings[] | select(.rule == "personal-identifier") | .line] | join(" ")')" "1,30"
  # Ordinary prose is not an address.
  bl_reset_all
  bedit "$BASELINE_EV" 's/^- Open question: whether/- Open question: at the edge, at most 4, at 10 minutes, looked at config.yaml whether/'
  bcheck
  check "$RC,$(brules)" "0,"
}

# shellcheck disable=SC2016 # literal backticks in the spec markdown
baseline_characters_reeve_rewrites() {
  bl_repo
  bedit openspec/specs/counting/spec.md 's/or at 0 when none is given/or at 0 \& when none is given/; s/^- \*\*THEN\*\* its value is 0$/- **THEN** its value is `0`/; s/^- \*\*WHEN\*\* the count is 1$/- **WHEN** the count is <2 and @1/'
  bcheck
  check "$RC,$(brules),$(jqval '[.findings[].line] | join(" ")')" "1,body-characters,9 13 34"
  check "$(jqval '.findings[1].message')" 'scenario "No start value" of "Counter start" holds a backtick, @, <, >, or &'
}

baseline_purpose_missing_or_short() {
  bl_repo
  bedit openspec/specs/counting/spec.md 's/^Defines how a counter starts,.*/Counts things. It is short./'
  bcheck
  check "$RC,$(brules),$(jqval '.findings[0].line')" "1,purpose-length,3"
  bl_reset_all
  bedit openspec/specs/counting/spec.md '/^## Purpose$/d; /^Defines how a counter starts,/d'
  bcheck
  check "$RC,$(brules)" "1,no-purpose"
}

baseline_config_without_context() {
  bl_repo
  printf 'schema: spec-driven\n\n# context: |\n#   Project background goes here.\n' >openspec/config.yaml
  bcheck
  check "$RC,$(brules),$(jqval '.findings[0].file')" "1,no-config-context,openspec/config.yaml"
  rm openspec/config.yaml
  bcheck
  check "$RC,$(brules),$(jqval '.findings[0].message')" "1,no-config-context,openspec/config.yaml is missing"
}

baseline_stale_skips_changed_paths() {
  bl_repo
  git checkout -q -b feature
  bedit src/counter.js 's|^// A counter that stops at a fixed cap.$|// A capped counter.|'
  echo notes >notes.txt
  gcommit 'chore: comment'
  bcheck
  check "$RC,$(brules)" "1,outside-allowlist"
  bcheck --stale
  check "$RC,$(jqval .clean),$(jqval '.findings | length'),$(jqval .stale_count)" "0,true,0,0"
}

# shellcheck disable=SC2016 # literal backticks in the evidence markdown
baseline_stale_citation_on_flag_line() {
  bl_repo
  bedit "$BASELINE_EV" 's/^- Open question: whether/- Looks unintended: the increment at `Counter:12` is not atomic. Open question: whether/'
  gcommit 'docs: flag'
  bedit src/counter.js 's/counter.value += 1;/counter.value = counter.value + 1;/'
  gcommit 'refactor: increment'
  bcheck --stale
  check "$(jqval '[.stale[].citations[] | "\(.kind)|\(.scenario)|\(.flag)|\(.citation)"] | join(" ")')" \
    "scenario|Below the cap|null|Counter:8-14 flag|null|Looks unintended|Counter:12"
}

baseline_changed_file_outside_allowlist() {
  bl_repo
  echo '// edited' >>src/counter.js
  echo notes >notes.txt
  echo ok >openspec/extra.md
  bcheck
  check "$RC,$(brules),$(jqval '[.findings[].file] | join(" ")')" "1,outside-allowlist,notes.txt src/counter.js"
  # Committed on a branch, the change is still measured from the default branch.
  git checkout -q -b docs/openspec-baseline
  gcommit 'docs(openspec): baseline'
  bcheck
  check "$RC,$(jqval '[.findings[].file] | join(" ")'),$(jqval .base.ref)" "1,notes.txt src/counter.js,merge-base of HEAD and main"
  bcheck --base HEAD
  check "$RC,$(brules)" "0,"
}

baseline_unreadable_and_usage() {
  bl_repo
  bcheck --bogus
  check "$RC" "4"
  bcheck --base no-such-ref
  check "$RC,$(jqval .unreadable)" "3,--base no-such-ref is not a commit"
  rm "$BASELINE_EV"
  bcheck
  check "$RC,$(jqval .unreadable)" "3,no docs/openspec-baseline.md"
  git checkout -q -- "$BASELINE_EV"
  rm -r openspec/specs
  bcheck
  check "$RC" "3"
  cd "$T" && mkdir not-git && cd not-git
  bcheck
  check "$RC,$(jqval .unreadable)" "3,not inside a git repository"
}

baseline_no_baseline_commit() {
  bl_repo
  bedit "$BASELINE_EV" "s/Baseline commit: $BASE_SHA/Baseline commit: abc123/"
  bcheck
  check "$RC,$(brules)" "1,no-baseline-commit"
}

baseline_check_stale_citations() {
  bl_repo
  bcheck --stale
  check "$RC,$(jqval .clean),$(jqval .stale_count),$(jqval '.stale | length')" "0,true,0,0"
  # An edit to a line no citation covers is not stale.
  bedit src/counter.js 's|^// A counter that stops at a fixed cap.$|// A capped counter.|'
  gcommit 'chore: comment'
  local comment_sha edit_sha
  comment_sha=$(git rev-parse --short HEAD)
  bcheck --stale
  check "$RC,$(jqval .stale_count)" "0,0"
  # An edit inside Counter:8-14 and Counter:9-11 (line 12) makes the Increment
  # requirement's two citations stale, and nothing else.
  bedit src/counter.js 's/counter.value += 1;/counter.value = counter.value + 1;/'
  gcommit 'refactor: increment'
  edit_sha=$(git rev-parse --short HEAD)
  bcheck --stale
  check "$RC,$(jqval .clean),$(jqval .stale_count)" "1,false,1"
  check "$(jqval '.stale[] | "\(.capability)/\(.requirement): \(.citations | map("\(.scenario) \(.citation) \(.reason)") | join("; "))"')" \
    "counting/Increment: Below the cap Counter:8-14 changed"
  # Every commit since the baseline that touched the file, newest first.
  check "$(jqval '.stale[0].citations[0].file_commits | join(",")')" "$edit_sha,$comment_sha"
  # Lines inserted inside a range are stale too.
  bedit src/counter.js 's/^    return counter.value;$/    \/\/ at the cap\n    return counter.value;/'
  gcommit 'chore: note'
  bcheck --stale
  check "$(jqval '[.stale[].citations[].citation] | join(" ")')" "Counter:8-14 Counter:9-11"
  # A removed file makes each of its citations stale.
  git rm -q src/format.js
  gcommit 'refactor: drop format'
  bcheck --stale
  check "$(jqval '[.stale[] | select(.requirement == "Count display") | .citations[].reason] | join(",")'),$(brules)" \
    "removed,removed,citation-file-missing"
}

baseline_check_section_baseline_overrides_header() {
  bl_repo
  bedit src/counter.js 's/counter.value += 1;/counter.value = counter.value + 1;/'
  gcommit 'refactor: increment'
  bcheck --stale
  check "$(jqval .stale_count)" "1"
  bedit "$BASELINE_EV" "s/^Path key: /Baseline commit: $(git rev-parse HEAD)\\
Path key: /"
  gcommit 'docs: rebaseline counting'
  bcheck --stale
  check "$RC,$(jqval .stale_count)" "0,0"
  # A baseline commit the repository does not have cannot be checked.
  bedit "$BASELINE_EV" "s/^Baseline commit: [0-9a-f]*$/Baseline commit: $ZERO_SHA/"
  bcheck --stale
  check "$RC,$(jqval .unreadable)" "3,baseline commit $ZERO_SHA is not in this repository"
}

skills_spec_baseline_write_grants() {
  local f=$ROOT/skills/spec-baseline/SKILL.md tools writes
  tools=$(awk 'NR > 1 && /^---$/ { exit } /^allowed-tools:/ { sub(/^allowed-tools:[ ]*/, ""); print }' "$f")
  writes=$(grep -oE '(Write|Edit|MultiEdit|NotebookEdit)(\([^)]*\))?' <<<"$tools" | LC_ALL=C sort | paste -sd' ' -)
  check "$writes" "Edit(docs/openspec-baseline.md) Edit(openspec/**) Write(docs/openspec-baseline.md) Write(openspec/**)"
  if grep -qE '(^|, )Bash(\(\*\))?(,|$)' <<<"$tools"; then echo "    unrestricted Bash grant"; return 1; fi
  [[ $tools == *"Agent(Explore)"* && $tools != *"Agent(*)"* && $tools != *"Task(*)"* ]] || { echo "    agents not limited to Explore"; return 1; }
}

skills_spec_baseline_workflow() {
  local d=$ROOT/skills/spec-baseline missing=
  grep -qF '**Stop 1.**' "$d/SKILL.md" || missing+=" stop1"
  grep -qF '**Stop 2.**' "$d/SKILL.md" || missing+=" stop2"
  grep -qF 'openspec validate --all --strict --no-interactive' "$d/SKILL.md" || missing+=" validate"
  grep -qF 'ccm-baseline-check" --stale' "$d/SKILL.md" || missing+=" stale"
  grep -qF 'model: "sonnet"' "$d/SKILL.md" || missing+=" sonnet"
  grep -qF 'at most 4' "$d/SKILL.md" || missing+=" four"
  grep -qF 'Never copy a credential' "$d/extraction-template.md" || missing+=" secrets"
  grep -qF '## Per scenario' "$d/quality-checklist.md" || missing+=" checklist"
  grep -qF 'Baseline commit: <40-hex SHA>' "$d/evidence-format.md" || missing+=" format"
  grep -qF 'Baseline commit: <40-hex SHA>' "$ROOT/bin/ccm-baseline-check" || missing+=" script-format"
  grep -qF '`/ccmagic:spec-baseline' "$ROOT/README.md" || missing+=" readme"
  grep -qF '/ccmagic:spec-baseline' "$ROOT/skills/help/SKILL.md" || missing+=" help"
  grep -qF 'RV-84' "$ROOT/CHANGELOG.md" || missing+=" changelog"
  check "${missing# }" ""
}

# ---- ccm-propose-check and /ccmagic:propose (RV-99) ---------------------------

PROPOSE_FIXTURE=$ROOT/tests/fixtures/propose
PC=openspec/changes/add-reset

# pr_repo: the fixture as a repository. The code, the current spec, and the
# config are committed on main; the change add-reset is left uncommitted on a
# branch, as the skill has it when it runs the check.
pr_repo() {
  cp -R "$PROPOSE_FIXTURE/." .
  git add src openspec/specs openspec/config.yaml
  git -c user.email=t@t -c user.name=t commit -q -m base
  git checkout -q -b feat/add-reset
}

pcheck() { run "$BIN/ccm-propose-check" "$@"; }
prules() { jq -r '[.findings[].rule] | unique | join(",")' <<<"$OUT"; }

propose_fixture_is_clean() {
  pr_repo
  pcheck add-reset
  check "$RC,$(jqval .clean),$(jq -c '.changes' <<<"$OUT"),$(jqval '.findings | length')" \
    '0,true,[{"name":"add-reset","sections":2,"tasks":4,"deltas":2}],0'
  check "$(jqval .base.ref),$(jqval .base.commit)" "merge-base of HEAD and main,$(git rev-parse main)"
  # Committed on the branch, the change still passes.
  gcommit 'docs(openspec): propose add-reset'
  pcheck add-reset
  check "$RC,$(prules)" "0,"
}

propose_fixture_passes_openspec_validate() {
  if ! command -v openspec >/dev/null 2>&1; then
    echo "    skipped: openspec CLI not on PATH (CI installs @fission-ai/openspec@1.14.1)"
    return 0
  fi
  cp -R "$PROPOSE_FIXTURE/." .
  OPENSPEC_TELEMETRY=0 DO_NOT_TRACK=1 openspec validate add-reset --strict --no-interactive >"$T/validate" 2>&1 || { sed 's/^/    /' "$T/validate"; return 1; }
}

propose_changed_path_outside_change() {
  pr_repo
  echo '// edited' >>src/counter.js
  echo notes >notes.txt
  mkdir -p openspec/changes/other && echo x >openspec/changes/other/proposal.md
  echo extra >>openspec/specs/counting/spec.md
  pcheck add-reset
  check "$RC,$(prules),$(jqval '[.findings[].file] | join(" ")')" \
    "1,outside-change,notes.txt openspec/changes/other/proposal.md openspec/specs/counting/spec.md src/counter.js"
  # A second named change is inside the allowlist.
  pcheck add-reset other
  check "$(jqval '[.findings[] | select(.rule == "outside-change") | .file] | join(" ")')" "notes.txt openspec/specs/counting/spec.md src/counter.js"
}

propose_change_name() {
  pr_repo
  local n
  for n in Add-Totals add_totals sync-linear add-as-refine-flag user-profiles; do
    cp -R "$PC" "openspec/changes/$n"
  done
  command rm -rf "$PC"
  pcheck Add-Totals add_totals sync-linear add-as-refine-flag user-profiles
  check "$RC,$(prules),$(jqval '[.findings[] | select(.rule == "change-name")] | length')" "1,change-name,5"
  check "$(jqval '.findings[] | select(.file | endswith("/sync-linear")) | .message')" "change sync-linear holds linear, which Reeve refuses in a change name"
  # A name that is not a plain folder name is a usage error.
  pcheck ../add-reset
  check "$RC" "4"
  pcheck
  check "$RC" "4"
}

propose_name_collision() {
  pr_repo
  # An active change of that name on the default branch.
  mkdir -p openspec/changes/add-reset-old && cp -R "$PC/." openspec/changes/add-reset-old/
  mkdir -p openspec/changes/archive/2026-09-01-add-total && echo x >openspec/changes/archive/2026-09-01-add-total/tasks.md
  git add openspec/changes/add-reset-old openspec/changes/archive && gcommit 'earlier changes' && git branch -f main HEAD
  cp -R openspec/changes/add-reset-old openspec/changes/add-total
  pcheck add-reset-old add-total
  check "$RC,$(prules)" "1,name-collision"
  check "$(jqval '[.findings[] | select(.rule == "name-collision") | .message] | join("|")')" \
    "a change named add-reset-old already exists at the base|openspec/changes/archive/2026-09-01-add-total is already an archive of a change named add-total"
  pcheck archive
  check "$(jqval '[.findings[].rule] | index("name-collision") != null')" "true"
}

propose_missing_files_and_folder() {
  pr_repo
  rm "$PC/proposal.md" "$PC/.openspec.yaml"
  pcheck add-reset no-such-change
  check "$RC,$(prules)" "1,missing-file,no-change-folder"
  check "$(jqval '[.findings[] | select(.rule == "missing-file") | .file] | join(" ")')" "$PC/.openspec.yaml $PC/proposal.md"
  check "$(jq -c '[.changes[] | [.name, .sections]]' <<<"$OUT")" '[["add-reset",2],["no-such-change",0]]'
}

propose_meta() {
  pr_repo
  printf 'schema: spec-driven\nowner: me\nskip_specs: yes\n' >|"$PC/.openspec.yaml"
  pcheck add-reset
  check "$RC,$(prules),$(jqval '[.findings[].line] | join(" ")')" "1,meta,2 3"
  printf 'created: 2026-10-12\nretire_capabilities: true\n' >|"$PC/.openspec.yaml"
  pcheck add-reset
  check "$RC,$(prules),$(jqval '.findings[0].message')" '1,meta,the file has no "schema: spec-driven" line'
  printf 'schema: "spec-driven"  # the default\ncreated: 2026-10-12\ngoal: reset\nskip_specs: false\n' >|"$PC/.openspec.yaml"
  pcheck add-reset
  check "$RC,$(prules)" "0,"
}

# pad_yaml BYTES: a .openspec.yaml of exactly BYTES bytes, the schema line
# then one comment line of x padding.
pad_yaml() { printf 'schema: spec-driven\n# %s\n' "$(printf '%*s' "$(($1 - 23))" '' | tr ' ' x)"; }

# Reeve's planner refuses repository YAML over 64 KB (REPO_YAML_MAX_BYTES).
propose_meta_over_64kb() {
  pr_repo
  pad_yaml 65537 >|"$PC/.openspec.yaml"
  check "$(wc -c <"$PC/.openspec.yaml" | tr -d ' ')" "65537"
  pcheck add-reset
  check "$RC,$(prules),$(jqval '.findings[0].line'),$(jqval '.findings[0].message')" \
    "1,meta,0,the file is larger than 64 KB, more than Reeve parses"
  pad_yaml 65536 >|"$PC/.openspec.yaml"
  pcheck add-reset
  check "$RC,$(prules)" "0,"
}

propose_tasks_parse() {
  pr_repo
  printf '# Tasks\n\n- [ ] 1.1 Do it\n' >|"$PC/tasks.md"
  pcheck add-reset
  check "$RC,$(prules),$(jqval '.findings[0].line')" "1,task-outside-section,3"
  printf '## 1. One\n\n- [ ] 2.1 Wrong section\n' >|"$PC/tasks.md"
  pcheck add-reset
  check "$RC,$(prules)" "1,task-prefix"
  printf 'No sections here.\n' >|"$PC/tasks.md"
  pcheck add-reset
  check "$RC,$(prules),$(jqval '.findings[0].line')" "1,no-section,0"
  printf '## 1. One\n\n- [ ] 1.1 Fine\n\n## 2. Two\n\nNo tasks.\n' >|"$PC/tasks.md"
  pcheck add-reset
  check "$RC,$(prules),$(jqval '.findings[0].line')" "1,empty-section,5"
}

propose_task_checked_and_section_count() {
  pr_repo
  bedit "$PC/tasks.md" 's/^- \[ \] 2\.1 /- [x] 2.1 /'
  pcheck add-reset
  check "$RC,$(prules),$(jqval '.findings[0].message')" "1,task-checked,task 2.1 is ticked; every box in a new change is empty"
  printf '## 1. A\n\n- [ ] 1.1 a\n\n## 2. B\n\n- [ ] 2.1 b\n\n## 3. C\n\n- [ ] 3.1 c\n' >|"$PC/tasks.md"
  pcheck add-reset
  check "$RC,$(prules)" "0,"
  printf '\n## 4. D\n\n- [ ] 4.1 d\n' >>"$PC/tasks.md"
  pcheck add-reset
  check "$RC,$(prules),$(jqval '.changes[0].sections')" "1,section-count,4"
}

propose_new_capability_purpose() {
  pr_repo
  bedit "$PC/specs/resetting/spec.md" '/^## Purpose$/d; /^Defines how a counter is set back/d'
  pcheck add-reset
  check "$RC,$(prules),$(jqval '.findings[0].file')" "1,new-capability-purpose,$PC/specs/resetting/spec.md"
  # A Purpose heading with no text is no Purpose.
  printf '## Purpose\n\n' | cat - "$PC/specs/resetting/spec.md" >"$T/spec" && cp "$T/spec" "$PC/specs/resetting/spec.md"
  pcheck add-reset
  check "$RC,$(prules)" "1,new-capability-purpose"
  # A Purpose inside a code fence does not count either.
  { printf '%s\n' '```' '## Purpose' '' 'Defines how a counter is set back to its starting value, quoted.' '```' ''
    sed '1,3d' "$PROPOSE_FIXTURE/$PC/specs/resetting/spec.md"; } >"$PC/specs/resetting/spec.md"
  pcheck add-reset
  check "$RC,$(prules)" "1,new-capability-purpose"
  # A capability with a current spec needs no Purpose in its delta.
  cp "$PROPOSE_FIXTURE/$PC/specs/resetting/spec.md" "$PC/specs/resetting/spec.md"
  pcheck add-reset
  check "$RC,$(prules)" "0,"
}

# shellcheck disable=SC2016 # literal backticks in the delta markdown
propose_requirement_not_found() {
  pr_repo
  bedit "$PC/specs/counting/spec.md" 's/^### Requirement: Increment$/### Requirement: Increments/'
  printf '\n## REMOVED Requirements\n\n### Requirement: Count display\n\n### Requirement: Count text\n\n## RENAMED Requirements\n\n- FROM: `### Requirement: Counter start`\n- TO: `### Requirement: Counter creation`\n- FROM: `### Requirement: Counter begin`\n- TO: `### Requirement: Counter birth`\n' >>"$PC/specs/counting/spec.md"
  pcheck add-reset
  check "$RC,$(prules),$(jqval '[.findings[].line] | join(" ")')" "1,requirement-not-found,3 18 24"
  check "$(jqval '.findings[0].message')" 'modified requirement "Increments" is not in openspec/specs/counting/spec.md at the base; copy the name exactly'
  # MODIFIED for a capability with no spec.
  pr_reset
  mkdir -p "$PC/specs/totals" && sed 's/^## MODIFIED/## MODIFIED/' "$PC/specs/counting/spec.md" >"$PC/specs/totals/spec.md"
  printf '## Purpose\n\nTotals across counters, a capability the code does not have yet.\n\n' | cat - "$PC/specs/totals/spec.md" >"$T/spec" && cp "$T/spec" "$PC/specs/totals/spec.md"
  pcheck add-reset
  check "$RC,$(prules),$(jqval '.findings[0].message')" '1,requirement-not-found,modified requirement "Increment": capability totals has no spec at the base'
}

pr_reset() { command rm -rf "$PC" && cp -R "$PROPOSE_FIXTURE/$PC" "$PC"; }

propose_capability_name_and_skip_specs() {
  pr_repo
  mkdir -p "$PC/specs/re_setting" "$PC/specs/identity/user-auth"
  cp "$PC/specs/resetting/spec.md" "$PC/specs/re_setting/spec.md"
  cp "$PC/specs/resetting/spec.md" "$PC/specs/identity/user-auth/spec.md"
  pcheck add-reset
  check "$RC,$(prules),$(jqval '[.findings[].file] | join(" ")')" "1,capability-name,$PC/specs/identity/user-auth/spec.md $PC/specs/re_setting/spec.md"
  pr_reset
  printf 'schema: spec-driven\nskip_specs: true\n' >|"$PC/.openspec.yaml"
  pcheck add-reset
  check "$RC,$(prules)" "1,skip-specs-deltas"
}

propose_dash_and_personal_identifier() {
  pr_repo
  bedit "$PC/proposal.md" $'s/^- Add a reset operation/- Add a reset operation \xe2\x80\x94/'
  bedit "$PC/tasks.md" $'s/^- \\[ \\] 1.2 Add tests/- [ ] 1.2 Add tests \xe2\x80\x93/'
  bedit "$PC/specs/resetting/spec.md" 's/^Defines how a counter is set back/Ask jane at example.com; defines how a counter is set back/'
  printf '\nContact: someone@example.org\n' >>"$PC/proposal.md"
  pcheck add-reset
  check "$RC,$(prules)" "1,dash,personal-identifier"
  check "$(jqval '[.findings[] | "\(.rule):\(.file | sub(".*/add-reset/"; "")):\(.line)"] | join(" ")')" \
    "dash:proposal.md:9 personal-identifier:proposal.md:35 personal-identifier:specs/resetting/spec.md:3 dash:tasks.md:4"
  [[ $OUT != *example.* ]] || { echo "    the output repeats an address"; return 1; }
}

propose_unreadable_and_usage() {
  pr_repo
  pcheck --bogus add-reset
  check "$RC" "4"
  pcheck --base no-such-ref add-reset
  check "$RC,$(jqval .unreadable)" "3,--base no-such-ref is not a commit"
  pcheck --base HEAD add-reset
  check "$RC,$(prules)" "0,"
  cd "$T" && mkdir not-git && cd not-git
  pcheck add-reset
  check "$RC,$(jqval .unreadable)" "3,not inside a git repository"
}

propose_probe_reeve() {
  pr_repo
  local fake=$T/fakereeve
  mkdir -p "$fake"
  if ! command -v reeve >/dev/null 2>&1; then
    env -u REEVE_CLI -u REEVE_CONFIG -u LINEAR_API_KEY -u ANTHROPIC_API_KEY "$BIN/ccm-propose-check" --probe-reeve >"$T/probe"
    check "$(jq -c . "$T/probe")" '{"cli":null,"repo":"acme/app","grade":false,"missing":["reeve","REEVE_CONFIG","LINEAR_API_KEY","ANTHROPIC_API_KEY"]}'
    OUT=$(env -u REEVE_CONFIG -u LINEAR_API_KEY -u ANTHROPIC_API_KEY REEVE_CLI="npx tsx /r/src/cli.ts" "$BIN/ccm-propose-check" --probe-reeve)
    check "$(jqval .cli),$(jqval '.missing | join(" ")')" "npx tsx /r/src/cli.ts,REEVE_CONFIG LINEAR_API_KEY ANTHROPIC_API_KEY"
  fi
  printf '#!/bin/sh\nexit 0\n' >"$fake/reeve" && chmod +x "$fake/reeve"
  echo 'linear: {}' >"$T/reeve.yml"
  OUT=$(PATH="$fake:$PATH" REEVE_CONFIG=$T/reeve.yml LINEAR_API_KEY=k ANTHROPIC_API_KEY=k "$BIN/ccm-propose-check" --probe-reeve)
  check "$(jq -c . <<<"$OUT")" '{"cli":"reeve","repo":"acme/app","grade":true,"missing":[]}'
  [[ $OUT != *'"k"'* ]] || { echo "    a key value is printed"; return 1; }
  # Without REEVE_CONFIG, reeve.yml at the repository root is the config.
  echo 'linear: {}' >reeve.yml
  OUT=$(env -u REEVE_CONFIG PATH="$fake:$PATH" LINEAR_API_KEY=k ANTHROPIC_API_KEY=k "$BIN/ccm-propose-check" --probe-reeve)
  check "$(jqval .grade)" "true"
  pcheck --probe-reeve add-reset
  check "$RC" "4"
}

skills_propose_write_grants() {
  local f=$ROOT/skills/propose/SKILL.md tools writes
  tools=$(awk 'NR > 1 && /^---$/ { exit } /^allowed-tools:/ { sub(/^allowed-tools:[ ]*/, ""); print }' "$f")
  writes=$(grep -oE '(Write|Edit|MultiEdit|NotebookEdit)(\([^)]*\))?' <<<"$tools" | LC_ALL=C sort | paste -sd' ' -)
  check "$writes" "Edit(openspec/changes/**) Write(openspec/changes/**)"
  if grep -qE '(^|, )Bash(\(\*\))?(,|$)' <<<"$tools"; then echo "    unrestricted Bash grant"; return 1; fi
  [[ $tools != *"Agent(*)"* && $tools != *"Task(*)"* ]] || { echo "    agents not limited"; return 1; }
  # Merging is never granted.
  [[ $tools != *"gh pr merge"* && $tools != *"gh:*"* && $tools != *"git push --force"* ]] || { echo "    merge or force-push grant"; return 1; }
}

skills_propose_workflow() {
  local d=$ROOT/skills/propose missing=
  grep -qF '**Stop 1.**' "$d/SKILL.md" || missing+=" stop1"
  grep -qF '**Stop 2.**' "$d/SKILL.md" || missing+=" stop2"
  grep -qF 'openspec validate' "$d/SKILL.md" && grep -qF -- '--strict --no-interactive' "$d/SKILL.md" || missing+=" validate"
  grep -qF 'openspec render --dir . --change' "$d/SKILL.md" || missing+=" render"
  grep -qF 'REEVE_CLI' "$d/SKILL.md" || missing+=" reeve-cli"
  grep -qF 'ccm-propose-check' "$d/SKILL.md" || missing+=" check"
  grep -qF 'Never merge' "$d/SKILL.md" || missing+=" never-merge"
  grep -qF '## Coverage' "$d/change-format.md" || missing+=" coverage"
  grep -qF 'new-capability-purpose' "$d/change-format.md" || missing+=" purpose"
  grep -qF 'actionability' "$d/ticket-format.md" || missing+=" rubric"
  grep -qF '`/ccmagic:propose' "$ROOT/README.md" || missing+=" readme"
  grep -qF 'ccm-propose-check' "$ROOT/README.md" || missing+=" readme-script"
  grep -qF '/ccmagic:propose' "$ROOT/skills/help/SKILL.md" || missing+=" help"
  grep -qF 'RV-99' "$ROOT/CHANGELOG.md" || missing+=" changelog"
  check "${missing# }" ""
}

# ---- ccm-spec-polish and /ccmagic:spec-polish (RV-90) -----------------------

SP=openspec/changes/add-reset
# The files hash Reeve's polishFilesHash (src/openspec/polish.ts) gives the
# propose fixture's add-reset on disk, computed with Reeve on 2026-10-15. A
# change to the hash rule on either side breaks this check.
SP_FIXTURE_HASH=00da6621ca4335ca

sp() { run "$BIN/ccm-spec-polish" "$@"; }

specpolish_hash_matches_reeve() {
  pr_repo
  # design.md and the record itself are not hashed.
  echo design >"$SP/design.md"
  sp hash add-reset
  check "$RC,$(jqval .files_hash),$(jqval '.files | keys | join(" ")')" \
    "0,$SP_FIXTURE_HASH,.openspec.yaml proposal.md specs/counting/spec.md specs/resetting/spec.md tasks.md"
  echo 'polish: {}' >"$SP/.reeve.yml"
  sp hash add-reset
  check "$(jqval .files_hash)" "$SP_FIXTURE_HASH"
  # A symlinked spec.md or capability folder is never hashed; a dot-named capability is.
  mkdir -p "$T/elsewhere/linked" && echo s >"$T/elsewhere/linked/spec.md"
  ln -s "$T/elsewhere/linked" "$SP/specs/linked"
  ln -s "$T/elsewhere/linked/spec.md" "$SP/specs/counting/spec.md.lnk"
  sp hash add-reset
  check "$(jqval .files_hash)" "$SP_FIXTURE_HASH"
  mkdir -p "$SP/specs/.dotted" && echo d >"$SP/specs/.dotted/spec.md"
  sp hash add-reset
  check "$(jqval '.files | has("specs/.dotted/spec.md")')" "true"
  command rm -rf "$SP/specs/.dotted" "$SP/specs/linked" "$SP/specs/counting/spec.md.lnk"
  # A tasks.md edit changes it.
  echo '' >>"$SP/tasks.md"
  sp hash add-reset
  [ "$(jqval .files_hash)" != "$SP_FIXTURE_HASH" ]
}

# A symlinked kept file is a blob of its target's path in git, so Reeve never
# counts the change as polished: hash lists it, write refuses, check is malformed.
specpolish_symlinked_kept_file() {
  pr_repo
  mkdir -p "$T/elsewhere"
  command cp -f "$SP/specs/resetting/spec.md" "$T/elsewhere/spec.md"
  command rm -f "$SP/specs/resetting/spec.md"
  ln -s "$T/elsewhere/spec.md" "$SP/specs/resetting/spec.md"
  sp hash add-reset
  check "$RC,$(jq -c .links <<<"$OUT"),$(jqval '.files | has("specs/resetting/spec.md")')" '0,["specs/resetting/spec.md"],false'
  sp write add-reset 3 2 abcd1234abcd1234
  check "$RC,$(jqval .unreadable),$([ -e "$SP/.reeve.yml" ] && echo written || echo none)" \
    "3,kept file specs/resetting/spec.md is a symlink, which a polish record cannot cover,none"
  sp check add-reset
  check "$RC,$(jqval .status)" "1,none"
  printf 'polish:\n  rounds: 3\n  clean_rounds: 2\n  files_hash: %s\n  rubric_hash: r\n' "$SP_FIXTURE_HASH" >"$SP/.reeve.yml"
  sp check add-reset
  check "$RC,$(jqval .status),$(jqval .reason)" "1,malformed,a kept file is a symlink: specs/resetting/spec.md"
  # Two links, joined in path order.
  command cp -f "$SP/tasks.md" "$T/elsewhere/tasks.md"
  command rm -f "$SP/tasks.md"
  ln -s "$T/elsewhere/tasks.md" "$SP/tasks.md"
  sp hash add-reset
  check "$RC,$(jq -c .links <<<"$OUT")" '0,["specs/resetting/spec.md","tasks.md"]'
  sp check add-reset
  check "$(jqval .reason)" "a kept file is a symlink: specs/resetting/spec.md, tasks.md"
  # A symlinked capability folder is not a kept file, so it is no link.
  command rm -f "$SP/tasks.md" "$SP/specs/resetting/spec.md" "$SP/.reeve.yml"
  command cp -f "$T/elsewhere/tasks.md" "$SP/tasks.md"
  command cp -f "$T/elsewhere/spec.md" "$SP/specs/resetting/spec.md"
  mkdir -p "$T/elsewhere/linked" && echo s >"$T/elsewhere/linked/spec.md"
  ln -s "$T/elsewhere/linked" "$SP/specs/linked"
  sp hash add-reset
  check "$RC,$(jq -c .links <<<"$OUT"),$(jqval .files_hash)" "0,[],$SP_FIXTURE_HASH"
  sp write add-reset 3 2 abcd1234abcd1234
  sp check add-reset
  check "$RC,$(jqval .status)" "0,polished"
}

specpolish_write_and_check() {
  pr_repo
  sp check add-reset
  check "$RC,$(jqval .status)" "1,none"
  sp write add-reset 4 2 abcd1234abcd1234
  check "$RC,$(jqval .files_hash),$(jqval .rounds),$(jqval .clean_rounds)" "0,$SP_FIXTURE_HASH,4,2"
  check "$(cat "$SP/.reeve.yml")" "$(printf 'polish:\n  rounds: 4\n  clean_rounds: 2\n  files_hash: %s\n  rubric_hash: abcd1234abcd1234' "$SP_FIXTURE_HASH")"
  sp check add-reset
  check "$RC,$(jqval .status),$(jqval .files_match)" "0,polished,true"
  # An edit after the record makes it stale.
  echo '' >>"$SP/proposal.md"
  sp check add-reset
  check "$RC,$(jqval .status),$(jqval .files_match)" "1,stale,false"
  # Fewer than two clean rounds did not converge, whatever the files.
  sp write add-reset 6 1 abcd1234abcd1234
  sp check add-reset
  check "$RC,$(jqval .status)" "1,unconverged"
}

specpolish_check_malformed() {
  pr_repo
  local body want
  while IFS='|' read -r body want; do
    printf '%b' "$body" >"$SP/.reeve.yml"
    sp check add-reset
    check "$RC,$(jqval .status),$(jqval .reason)" "1,malformed,$want"
  done <<'EOF2'
other: 1\n|the file has no polish mapping
polish:\n  rounds: 0\n  clean_rounds: 0\n  files_hash: 0123456789abcdef\n  rubric_hash: r\n|polish.rounds is not a whole number of at least 1
polish:\n  rounds: 2\n  clean_rounds: 3\n  files_hash: 0123456789abcdef\n  rubric_hash: r\n|polish.clean_rounds is not a whole number between 0 and polish.rounds
polish:\n  rounds: 2\n  clean_rounds: 2\n  files_hash: ABC\n  rubric_hash: r\n|polish.files_hash is not 16 lowercase hex characters
polish:\n  rounds: 2\n  clean_rounds: 2\n  files_hash: 0123456789abcdef\n|polish.rubric_hash is missing
polish:\n  rounds: 1234567890\n  clean_rounds: 2\n  files_hash: 0123456789abcdef\n  rubric_hash: r\n|polish.rounds is not a whole number of at least 1
polish:\n  # a comment\n  rounds: 2\n  clean_rounds: 2\n  files_hash: 0123456789abcdef\n  rubric_hash: r\n|the record holds a line outside the form ccm-spec-polish write produces
polish:\n  rounds: 2\n  clean_rounds: 1\n  clean_rounds: 2\n  files_hash: 0123456789abcdef\n  rubric_hash: r\n|the record repeats clean_rounds:
EOF2
}

specpolish_usage_and_unreadable() {
  pr_repo
  sp write add-reset 0 0 r
  check "$RC" "4"
  sp write add-reset 2 3 r
  check "$RC" "4"
  sp write add-reset 2 2 'bad hash'
  check "$RC" "4"
  sp write add-reset 1234567890 2 r
  check "$RC" "4"
  # A record that is a symlink is never written through.
  ln -s ../../../outside.txt "$SP/.reeve.yml"
  sp write add-reset 2 2 r
  check "$RC,$([ -e outside.txt ] && echo written || echo untouched)" "3,untouched"
  command rm -f "$SP/.reeve.yml"
  sp hash ../add-reset
  check "$RC" "4"
  sp nope add-reset
  check "$RC" "4"
  sp hash no-such-change
  check "$RC,$(jqval .unreadable)" "3,no change folder openspec/changes/no-such-change"
  [ ! -e openspec/changes/no-such-change ]
}

specpolish_preflight() {
  pr_repo
  sp preflight add-reset
  check "$RC,$(jqval .ok),$(jqval .base)" "0,true,main"
  sp preflight add_reset
  check "$RC,$(jqval '[.findings[].rule] | join(",")')" "1,change-name,no-change-folder"
  # Once the change is on the default branch, Reeve has planned it.
  gcommit 'docs(openspec): propose add-reset'
  git checkout -q main && git merge -q --ff-only feat/add-reset
  sp preflight add-reset
  check "$RC,$(jqval '[.findings[].rule] | join(",")')" "1,planned"
  sp preflight --base nope add-reset
  check "$RC" "3"
}

specpolish_record_passes_openspec_and_propose_check() {
  pr_repo
  sp write add-reset 3 2 abcd1234abcd1234
  pcheck add-reset
  check "$RC,$(prules)" "0,"
  if ! command -v openspec >/dev/null 2>&1; then
    echo "    skipped the validate half: openspec CLI not on PATH (CI installs @fission-ai/openspec@1.14.1)"
    return 0
  fi
  OPENSPEC_TELEMETRY=0 DO_NOT_TRACK=1 openspec validate add-reset --strict --no-interactive >"$T/validate" 2>&1 || { sed 's/^/    /' "$T/validate"; return 1; }
}

skills_spec_polish_write_grants() {
  local f=$ROOT/skills/spec-polish/SKILL.md tools writes
  tools=$(awk 'NR > 1 && /^---$/ { exit } /^allowed-tools:/ { sub(/^allowed-tools:[ ]*/, ""); print }' "$f")
  writes=$(grep -oE '(Write|Edit|MultiEdit|NotebookEdit)(\([^)]*\))?' <<<"$tools" | LC_ALL=C sort | paste -sd' ' -)
  check "$writes" "Edit(openspec/changes/**) Write(openspec/changes/**)"
  if grep -qE '(^|, )Bash(\(\*\))?(,|$)' <<<"$tools"; then echo "    unrestricted Bash grant"; return 1; fi
  [[ $tools != *"Agent(*)"* && $tools != *"Task(*)"* ]] || { echo "    agents not limited"; return 1; }
  [[ $tools != *"gh pr merge"* && $tools != *"gh:*"* && $tools != *"--force"* ]] || { echo "    merge or force-push grant"; return 1; }
}

skills_spec_polish_workflow() {
  local d=$ROOT/skills/spec-polish missing=
  grep -qF '**Final stop.**' "$d/SKILL.md" || missing+=" stop"
  grep -qF 'two consecutive rounds are clean' "$d/SKILL.md" || missing+=" convergence"
  grep -qF 'model: "opus"' "$d/SKILL.md" || missing+=" model"
  grep -qF 'openspec validate <change> --strict --no-interactive' "$d/SKILL.md" || missing+=" validate"
  grep -qF -- '--grade' "$d/SKILL.md" || missing+=" grade"
  grep -qF 'ccm-spec-polish" write' "$d/SKILL.md" || missing+=" write"
  grep -qF 'ccm-spec-polish" preflight' "$d/SKILL.md" || missing+=" preflight"
  grep -qF '# polish: polished:' "$d/SKILL.md" || missing+=" reeve-line"
  grep -qF 'Never merge' "$d/SKILL.md" || missing+=" never-merge"
  grep -qF 'List every problem you find, however many' "$d/review-prompt.md" || missing+=" long-list"
  grep -qF 'owner rejected' "$d/review-prompt.md" || missing+=" rejected"
  grep -qF '`/ccmagic:spec-polish' "$ROOT/README.md" || missing+=" readme"
  grep -qF 'ccm-spec-polish' "$ROOT/README.md" || missing+=" readme-script"
  grep -qF '/ccmagic:spec-polish' "$ROOT/skills/help/SKILL.md" || missing+=" help"
  grep -qF 'RV-90' "$ROOT/CHANGELOG.md" || missing+=" changelog"
  check "${missing# }" ""
}

# ---- ccm-spec-delta: a plain ticket's spec delta (RV-100) --------------------

SD_FIXTURE=$ROOT/tests/fixtures/spec-delta
SDC=openspec/changes/rv-12-count-display

# sd_repo: the propose fixture on main (the counting spec and the active change
# add-reset, whose delta modifies "Increment"), then a branch holding the
# plain delta rv-12-count-display (modifying "Count display"), written and not
# yet archived, as work-ticket has it before the archive.
sd_repo() {
  cp -R "$PROPOSE_FIXTURE/." .
  gcommit base
  git checkout -q -b fix/rv-12
  sd_delta
}
sd_delta() { mkdir -p "$SDC" && cp -R "$SD_FIXTURE/rv-12-count-display/." "$SDC/"; }
sd() { run "$BIN/ccm-spec-delta" "$@"; }
need_openspec() {
  command -v openspec >/dev/null 2>&1 && return 0
  echo "    skipped: openspec CLI not on PATH (CI installs @fission-ai/openspec@1.14.1)"
  return 1
}
# sd_archive: archive the delta and commit it with a code change, as
# work-ticket does; SDF is the archive folder.
sd_archive() {
  OPENSPEC_TELEMETRY=0 DO_NOT_TRACK=1 openspec archive rv-12-count-display --yes >"$T/archive" 2>&1 ||
    { sed 's/^/    /' "$T/archive"; return 1; }
  echo '// zero reads "no items"' >>src/counter.js
  gcommit 'fix: zero items'
  SDF=openspec/changes/archive/$(command ls openspec/changes/archive | grep rv-12-count-display)
}
sd_reset() { git checkout -q -- openspec && git clean -qfd -- openspec; }
# git_state: what a run must leave as it found it: .git (without the index,
# which git status refreshes, and the logs), the worktree list, and status.
git_state() {
  (cd "$(git rev-parse --git-dir)" && /usr/bin/find . \( -path ./index -o -path ./logs \) -prune -o -type f -print | LC_ALL=C sort |
    while IFS= read -r f; do shasum "$f"; done | shasum)
  git worktree list --porcelain
  git status --porcelain
}

specdelta_name_rules() {
  sd_repo
  sd name RV-12 "Fix the count display for zero items" main
  check "$RC,$(jqval .name)" "0,rv-12-fix-the-count-display-for-zero"
  # A word that would put a Cyrus routing marker or "linear" in the name is dropped.
  sd name ENG-4 "Sync Linear profiles as refine" main
  check "$RC,$(jqval .name)" "0,eng-4-sync-as"
  sd name '#42' "Fix it" main
  check "$RC,$(jqval .name)" "0,issue-42-fix-it"
  sd name LINEAR-1 "Fix it" main
  check "$RC,$(jqval .rule)" "1,change-name"
  # A name an archive folder already holds gets -2, still within 40 characters.
  mkdir -p openspec/changes/archive/2026-01-01-rv-12-fix-it openspec/changes/archive/2026-01-02-rv-12-a-much-longer-title-for-cut
  touch openspec/changes/archive/2026-01-01-rv-12-fix-it/proposal.md openspec/changes/archive/2026-01-02-rv-12-a-much-longer-title-for-cut/proposal.md
  sd name RV-12 "Fix it" main
  check "$RC,$(jqval .name)" "0,rv-12-fix-it-2"
  sd name RV-12 "A much longer title for cutting words" main
  check "$RC,$(jqval .name)" "0,rv-12-a-much-longer-title-for-cutting"
  sd name RV-12 "A much longer title for cut" main
  check "$RC,$(jqval .name)" "0,rv-12-a-much-longer-title-for-cut-2"
  sd name rv "x" main
  check "$RC" "4"
  # A title that starts with a dash is a title, and "--" ends the flags.
  sd name RV-12 "-1 shown as negative" main
  check "$RC,$(jqval .name)" "0,rv-12-1-shown-as-negative"
  sd name -- RV-12 "--verbose flag ignored" main
  check "$RC,$(jqval .name)" "0,rv-12-verbose-flag-ignored"
  # A key Reeve's change-name rule refuses fails that rule, exit 1.
  sd name MY_PROJ-12 "Fix it" main
  check "$RC,$(jqval .rule)" "1,change-name"
}

specdelta_applies() {
  sd_repo
  sd applies main
  check "$RC,$(jqval .applies),$(jq -c .capabilities <<<"$OUT")" '0,true,["counting"]'
  git checkout -q --orphan bare && git rm -rqf . && echo x >README.md && gcommit bare
  sd applies bare
  check "$RC,$(jqval .applies)" "0,false"
}

specdelta_collision() {
  sd_repo
  sd collision rv-12-count-display main
  check "$RC,$(jqval .pass),$(jq -c .collisions <<<"$OUT")" "0,true,[]"
  # The same requirement as add-reset's delta, in another case, collides.
  printf '\n### Requirement: increment\nThe system SHALL add two.\n\n#### Scenario: Add\n- **WHEN** incremented\n- **THEN** it grows by two\n' >>"$SDC/specs/counting/spec.md"
  sd collision rv-12-count-display main
  check "$RC,$(jqval .rule),$(jq -c .collisions <<<"$OUT")" '1,delta-collision,[{"change":"add-reset","capability":"counting","requirement":"increment"}]'
  # Before the folder exists, from stdin; a RENAMED TO name counts too.
  run "$BIN/ccm-spec-delta" collision --stdin rv-12-other main <<<$'resetting\tReset to zero'
  check "$RC,$(jqval '.collisions[0].change')" "1,add-reset"
  run "$BIN/ccm-spec-delta" collision --stdin rv-12-other main <<<$'counting\tCount display'
  check "$RC" "0"
  sd_reset
  sd_delta
  # shellcheck disable=SC2016 # literal backticks in the delta
  printf '## RENAMED Requirements\n\n- FROM: `### Requirement: Counter start`\n- TO: `### Requirement: Increment`\n' >"$SDC/specs/counting/spec.md"
  sd collision rv-12-count-display main
  check "$RC,$(jqval '.collisions[0].requirement')" "1,increment"
}

specdelta_check_rules() {
  sd_repo
  sd check --worktree rv-12-count-display main
  check "$RC,$(jqval .pass),$(jqval '.findings | length')" "0,true,0"
  # Not committed, so HEAD has no folder.
  sd check rv-12-count-display main
  check "$RC,$(jqval '[.findings[].rule] | unique | join(",")')" "1,files"
  gcommit 'wip: delta'
  sd check rv-12-count-display main
  check "$RC" "0"
  mkdir -p "$SDC/specs/billing"
  printf '## ADDED Requirements\n\n### Requirement: Bill\nThe system SHALL bill.\n\n#### Scenario: Bill\n- **WHEN** billed\n- **THEN** a bill\n' >"$SDC/specs/billing/spec.md"
  sed 's/Requirement: Count display/Requirement: Count displays/' "$SD_FIXTURE/rv-12-count-display/specs/counting/spec.md" >"$SDC/specs/counting/spec.md"
  echo '- [ ] 1.1 nothing' >"$SDC/tasks.md"
  printf 'Asked by someone@example.com \xe2\x80\x94 today\n' >>"$SDC/proposal.md"
  sd check --worktree rv-12-count-display main
  check "$RC,$(jqval '[.findings[].rule] | unique | join(",")')" "1,capability-new,dash,files,personal-identifier,requirement-not-found"
  sd check --worktree add-reset main
  check "$RC,$(jqval '[.findings[].rule] | index("name-collision") != null')" "1,true"
}

specdelta_scope_no_openspec_change_is_none() {
  sd_repo
  command rm -rf "$SDC"
  echo '// refactor' >>src/counter.js
  gcommit 'refactor: counter'
  # No openspec CLI is needed outside delta mode.
  PATH="$ROOT/tests/stubs:/usr/bin:/bin:$(dirname "$(command -v jq)"):$(dirname "$(command -v git)")" sd scope RV-12 main
  check "$RC,$(jqval .delta),$(jqval .spec_delta),$(jqval .rule)" "0,false,none,null"
  # A new proposal folder alone is not delta mode either, as at the gate.
  mkdir -p openspec/changes/add-thing && echo '# Proposal' >openspec/changes/add-thing/proposal.md
  sd scope --worktree RV-12 main
  check "$RC,$(jqval .spec_delta)" "0,none"
}

specdelta_scope_true_archive_passes() {
  need_openspec || return 0
  sd_repo
  OPENSPEC_TELEMETRY=0 DO_NOT_TRACK=1 openspec archive rv-12-count-display --yes >"$T/archive" 2>&1
  # Uncommitted, with --worktree.
  sd scope --worktree RV-12 main
  check "$RC,$(jqval .delta),$(jq -c .capabilities <<<"$OUT")" '0,true,["counting"]'
  sd_reset
  sd_delta
  sd_archive
  mkdir -p "$T/tmp"
  local before
  before=$(git_state)
  TMPDIR=$T/tmp sd scope RV-12 main
  check "$RC,$(jqval .spec_delta),$(jqval .folder)" "0,$SDF,$SDF"
  check "$(git_state)" "$before"
  check "$(command ls -A "$T/tmp")" ""
}

specdelta_scope_file_rules() {
  need_openspec || return 0
  sd_repo
  sd_archive
  mkdir -p openspec/changes/left-behind && echo '# Proposal' >openspec/changes/left-behind/proposal.md
  sd scope --worktree RV-12 main; check "$RC,$(jqval .rule)" "1,delta-active"; sd_reset
  echo 'extra: 1' >>openspec/config.yaml
  sd scope --worktree RV-12 main; check "$RC,$(jqval .rule)" "1,delta-outside"; sd_reset
  mkdir -p openspec/changes/archive/2026-01-01-rv-12-other && echo x >openspec/changes/archive/2026-01-01-rv-12-other/proposal.md
  sd scope --worktree RV-12 main; check "$RC,$(jqval .rule)" "1,delta-folders"; sd_reset
  sd scope RV-13 main; check "$RC,$(jqval .rule)" "1,delta-name"
  echo note >"$SDF/notes.txt"
  sd scope --worktree RV-12 main; check "$RC,$(jqval .rule),$(jqval .file)" "1,delta-content,$SDF/notes.txt"; sd_reset
  mkdir -p openspec/specs/billing && echo '# billing' >openspec/specs/billing/spec.md
  sd scope --worktree RV-12 main; check "$RC,$(jqval .rule),$(jqval .file)" "1,delta-specs,openspec/specs/billing/spec.md"; sd_reset
  git show main:openspec/specs/counting/spec.md >|openspec/specs/counting/spec.md
  sd scope --worktree RV-12 main; check "$RC,$(jqval .rule)" "1,delta-specs"; sd_reset
  # A spec edit with no archive folder at all.
  git checkout -q main && git checkout -q -b fix/rv-14
  echo 'hand edit' >>openspec/specs/counting/spec.md
  sd scope --worktree RV-14 main; check "$RC,$(jqval .rule)" "1,delta-folders"; sd_reset
  # An archive folder already on the base cannot be edited.
  mkdir -p openspec/changes/archive/2026-01-01-rv-14-old && echo old >openspec/changes/archive/2026-01-01-rv-14-old/proposal.md
  gcommit 'old archive'
  git checkout -q main && git merge -q --ff-only fix/rv-14 && git checkout -q fix/rv-14
  echo edited >>openspec/changes/archive/2026-01-01-rv-14-old/proposal.md
  sd scope --worktree RV-14 main; check "$RC,$(jqval .rule)" "1,delta-folders"
}

specdelta_scope_collision_and_not_applied() {
  need_openspec || return 0
  sd_repo
  sd_archive
  echo 'hand edit' >>openspec/specs/counting/spec.md
  sd scope --worktree RV-12 main; check "$RC,$(jqval .rule)" "1,delta-not-applied"; sd_reset
  # The base gains an unrelated edit to the same spec.md while the PR waits:
  # the replay starts from the merge base, so the branch still passes.
  git checkout -q main
  sed 's/limited to the cap of 100 (a fixed value)\./limited to the cap of 100 (a fixed value), and SHALL reject a negative start./' openspec/specs/counting/spec.md >"$T/spec" && cp "$T/spec" openspec/specs/counting/spec.md
  gcommit 'base: negative start'
  git checkout -q fix/rv-12
  sd scope RV-12 main; check "$RC,$(jqval .pass)" "0,true"
  # A delta that also changes add-reset's requirement collides.
  git checkout -q main && git checkout -q -b fix/rv-15
  mkdir -p openspec/changes/rv-15-both/specs/counting
  { command cat "$SD_FIXTURE/rv-12-count-display/specs/counting/spec.md"; echo
    sed -n '/^### Requirement: Increment/,/^### Requirement: Count display/p' openspec/specs/counting/spec.md | sed '$d'; } >openspec/changes/rv-15-both/specs/counting/spec.md
  OPENSPEC_TELEMETRY=0 DO_NOT_TRACK=1 openspec archive rv-15-both --yes >"$T/archive" 2>&1 || { sed 's/^/    /' "$T/archive"; return 1; }
  sd scope --worktree RV-15 main
  check "$RC,$(jqval .rule),$(jqval '.collisions[0].change')" "1,delta-collision,add-reset"
}

specdelta_reopen() {
  need_openspec || return 0
  sd_repo
  sd_archive
  sd reopen main
  check "$RC,$(jqval .change),$(jq -c .capabilities <<<"$OUT")" '0,rv-12-count-display,["counting"]'
  check "$(diff -r "$SD_FIXTURE/rv-12-count-display" "$SDC" && echo same)" "same"
  check "$(git diff --quiet main -- openspec/specs && echo restored)" "restored"
  check "$([ -e "$SDF" ] || echo gone)" "gone"
  # A correction on a fix pass: the restore brings the committed archive
  # back, so reopen runs again before the rewrite (work-ticket Step 5).
  sd_reset
  check "$([ -e "$SDF" ] && echo back)" "back"
  local before
  before=$(git_state)
  sd reopen main
  check "$RC" "0"
  check "$(git_state | sed -n 1,2p)" "$(sed -n 1,2p <<<"$before")"
  sd check --worktree rv-12-count-display main
  check "$RC" "0"
  # The fix pass edits the delta and archives again; the result passes.
  OPENSPEC_TELEMETRY=0 DO_NOT_TRACK=1 openspec archive rv-12-count-display --yes >"$T/archive" 2>&1
  mkdir -p "$T/tmp"
  before=$(git_state | sed -n 1,2p)
  TMPDIR=$T/tmp sd scope --worktree RV-12 main
  check "$RC,$(jqval .pass)" "0,true"
  check "$(git_state | sed -n 1,2p)" "$before"
  check "$(command ls -A "$T/tmp")" ""
}

specdelta_unreadable_and_usage() {
  sd_repo
  sd scope RV-12 nope; check "$RC" "3"
  TMPDIR=$T/missing sd scope RV-12 main; check "$RC,$(jqval .detail)" "3,cannot make a scratch directory under $T/missing"
  # A directory without write permission stops only a user who is not root:
  # root writes into it anyway (CI runs as a user, a container often as root).
  if [ "$(id -u)" -eq 0 ]; then
    echo "    skipped: the unwritable TMPDIR check, since root can write into a mode 555 directory"
  else
    mkdir -p "$T/ro" && chmod 555 "$T/ro"
    TMPDIR=$T/ro sd scope RV-12 main; check "$RC" "3"
    chmod 755 "$T/ro"
  fi
  sd frobnicate; check "$RC" "4"
  sd scope RV-12; check "$RC" "4"
  sd name RV-12 "x" main --worktree; check "$RC" "4"
  # A replay that fails is exit 3, not a rule failure.
  mkdir -p "$T/fake" && printf '#!/bin/sh\nexit 1\n' >"$T/fake/openspec" && chmod +x "$T/fake/openspec"
  mkdir -p openspec/changes/archive/2026-01-01-rv-12-count-display && command mv "$SDC"/* openspec/changes/archive/2026-01-01-rv-12-count-display/
  echo edit >>openspec/specs/counting/spec.md
  PATH="$T/fake:$PATH" sd scope --worktree RV-12 main; check "$RC" "3"
}

# sd_archive_ticket CHANGE: the description Reeve's archiveTicket writes for a
# requirements approval's archive ticket (src/requirements/approve.ts, RV-121).
sd_archive_ticket() {
  # shellcheck disable=SC2016 # literal backticks
  printf '%s\n' "## $1: archive" '' \
    "This ticket archives the OpenSpec change $1 in acme/app. It starts after every other ticket of the approval has merged, and needs the spec change pull request merged first." \
    '' '### Steps' '' \
    "* Run \`openspec archive $1 --yes\` at the repository root." \
    '* Open a pull request carrying only the result of that command.' '* Change nothing else.' \
    '' '### Acceptance criteria' '' \
    "* openspec/changes/$1 has moved to a dated folder under openspec/changes/archive/." \
    '* `openspec validate --all --strict --no-interactive` passes.' \
    "* openspec/specs changed to hold the change's requirements." \
    '' '### From requirements' '' 'Requirements session 7, draft revision 3.'
}
sd_approval() { OUT=$("$BIN/ccm-spec-delta" approval "$@" 2>"$T/stderr") && RC=0 || RC=$?; }

# The archive ticket is recognized by its exact step line naming an active
# change at the base tip (RV-136).
specdelta_approval_detects_archive_ticket() {
  sd_repo
  sd_approval main < <(sd_archive_ticket add-reset)
  check "$RC,$(jqval .approval),$(jqval .change),$(jqval .detail)" "0,true,add-reset,null"
  # Linear may turn the "*" list marker into "-", and line endings into CRLF.
  sd_approval main < <(sd_archive_ticket add-reset | sed 's/^\* /- /; s/$/\r/')
  check "$RC,$(jqval .approval),$(jqval .change)" "0,true,add-reset"
  # A step line naming a change that is not active at the base is not it.
  sd_approval main < <(sd_archive_ticket add-nothing)
  check "$RC,$(jqval .approval),$(jqval .change)" "0,false,null"
  [[ $(jqval .detail) == *"openspec/changes/add-nothing is not an active change at main"* ]]
  # The change is read from the base tip, not the working tree.
  sd_approval main < <(sd_archive_ticket rv-12-count-display)
  check "$(jqval .approval)" "false"
  # Two step lines naming different changes are not it.
  sd_approval main < <(sd_archive_ticket add-reset; sd_archive_ticket rv-12-count-display)
  check "$RC,$(jqval .approval)" "0,false"
  check "$(sd_approval main < <(sd_archive_ticket add-reset; sd_archive_ticket add-reset); jqval .approval)" "true"
  sd_approval; check "$RC" "4"
  sd_approval nope </dev/null; check "$RC" "3"
}

# A plain ticket that only mentions openspec archive keeps the plain-delta
# path: anything but the exact step line is not the archive ticket.
specdelta_approval_negative_mentions() {
  sd_repo
  local d
  # shellcheck disable=SC2016 # literal backticks
  for d in \
    'Fix the counter, then run openspec archive add-reset --yes once it merges.' \
    'Run `openspec archive add-reset --yes` at the repository root, then fix the counter.' \
    'Run `openspec archive add-reset` at the repository root.' \
    'Run openspec archive add-reset --yes at the repository root.' \
    '* Do not run `openspec archive add-reset --yes` at the repository root.' \
    '1. Run `openspec archive add-reset --yes` at the repository root.' \
    'Run `openspec archive add-reset --yes --skip-specs` at the repository root.' \
    'Run `openspec archive Add_Reset --yes` at the repository root.' \
    ''; do
    sd_approval main <<<"$d"
    check "$RC,$(jqval .approval),$(jqval .change)" "0,false,null" || { echo "    description: $d"; return 1; }
  done
}

# Done-when of ccmagic issue 113: on a repository with openspec/specs/, the
# archive ticket's branch carries only the archive result, passes strict
# validation and the gate's archive rules for an approval with every task
# still unchecked, and its spec_delta is the archive folder; the plain-delta
# scope rules would have failed it.
specdelta_approval_archive_end_to_end() {
  need_openspec || return 0
  sd_repo
  sd_reset
  command rm -rf "$SDC"
  sd applies main
  check "$(jqval .applies)" "true"
  sd_approval main < <(sd_archive_ticket add-reset)
  check "$(jqval .approval),$(jqval .change)" "true,add-reset"
  OPENSPEC_TELEMETRY=0 DO_NOT_TRACK=1 openspec archive add-reset --yes >"$T/archive" 2>&1 || { sed 's/^/    /' "$T/archive"; return 1; }
  OPENSPEC_TELEMETRY=0 DO_NOT_TRACK=1 openspec validate --all --strict --no-interactive >"$T/validate" 2>&1 || { sed 's/^/    /' "$T/validate"; return 1; }
  local folder
  folder=openspec/changes/archive/$(command ls openspec/changes/archive | grep -- '-add-reset$')
  scope --worktree --approval add-reset archive main
  check "$(rule),$(jqval .folder)" "pass,$folder"
  # The plain-delta rules would park it.
  sd scope --worktree RV-12 main
  check "$RC,$(jqval .rule)" "1,delta-active"
  # Every task stays unchecked, as approval wrote them.
  check "$(git show main:openspec/changes/add-reset/tasks.md | shasum)" "$(shasum <"$folder/tasks.md")"
  g add -A && g commit -qm 'chore: archive add-reset'
  scope --approval add-reset archive main
  check "$(rule),$(jqval .folder)" "pass,$folder"
  # Only the archive result: the change's move and the specs.
  check "$(git diff --name-only main HEAD | grep -cv -e '^openspec/changes/add-reset/' -e "^$folder/" -e '^openspec/specs/')" "0"
}

# sd_hand_archive FOLDER: archive the rv-12 delta by hand (no openspec CLI):
# move it under openspec/changes/archive/FOLDER and edit the capability spec,
# as openspec archive does, then commit it with a code change.
sd_hand_archive() {
  mkdir -p "openspec/changes/archive/$1"
  command mv "$SDC"/* "openspec/changes/archive/$1/"
  rmdir "$SDC"
  echo 'Shown as "no items" at zero.' >>openspec/specs/counting/spec.md
  echo '// zero reads "no items"' >>src/counter.js
  gcommit 'fix: zero items'
}

# Ccmagic issue 111, RD-42: a second run resumes a branch whose archive an
# earlier run made, archives nothing itself, and its run record still names
# the archive folder the PR head carries.
specdelta_record_names_archive_from_an_earlier_run() {
  sd_repo
  local folder=openspec/changes/archive/2026-10-24-rv-12-count-display first
  sd_hand_archive 2026-10-24-rv-12-count-display
  first=$(git rev-parse HEAD)
  sd record "$first" main
  check "$RC,$(jqval .touches_openspec),$(jqval .spec_delta),$(jqval .detail)" "0,true,$folder,null"
  # Attempt 1 parked. main moves on; the second run merges it into the
  # branch and changes only code.
  git checkout -q main
  echo 'unrelated' >README.md && gcommit 'docs: readme'
  git checkout -q fix/rv-12
  g merge -q --no-edit main
  echo '// retry' >>src/counter.js && gcommit 'fix: retry'
  check "$(git diff --name-only "$first" HEAD -- openspec)" ""
  sd record "$(git rev-parse HEAD)" main
  check "$RC,$(jqval .spec_delta),$(jqval .head)" "0,$folder,$(git rev-parse HEAD)"
  # The record reads the commit it is given, not the checkout.
  git checkout -q main
  sd record "$first" main
  check "$RC,$(jqval .spec_delta)" "0,$folder"
}

specdelta_record_without_one_added_folder() {
  sd_repo
  command rm -rf "$SDC"
  echo '// refactor' >>src/counter.js && gcommit 'refactor: counter'
  sd record HEAD main
  check "$RC,$(jqval .touches_openspec),$(jqval .spec_delta)" "0,false,null"
  echo 'hand edit' >>openspec/specs/counting/spec.md && gcommit 'spec edit'
  sd record HEAD main
  check "$RC,$(jqval .touches_openspec),$(jqval .spec_delta),$(jqval .detail)" "0,true,null,the PR changes openspec/ and touches no archive folder"
  mkdir -p openspec/changes/archive/2026-01-01-rv-12-a openspec/changes/archive/2026-01-02-rv-12-b
  echo a >openspec/changes/archive/2026-01-01-rv-12-a/proposal.md
  echo b >openspec/changes/archive/2026-01-02-rv-12-b/proposal.md
  gcommit 'two archives'
  sd record HEAD main
  check "$RC,$(jqval .spec_delta)" "0,null"
  [[ $(jqval .detail) == "the PR touches 2 archive folders"* ]]
  # An archive folder the base already has, edited, is not this PR's archive.
  git checkout -q main && git merge -q --ff-only fix/rv-12 && git checkout -q -b fix/rv-13
  echo edit >>openspec/changes/archive/2026-01-01-rv-12-a/proposal.md && gcommit 'edit old archive'
  sd record HEAD main
  check "$RC,$(jqval .spec_delta),$(jqval .detail)" "0,null,openspec/changes/archive/2026-01-01-rv-12-a/proposal.md is not added; the PR changes an archive folder the base already has"
  sd record nope main; check "$RC" "3"
  sd record main; check "$RC" "4"
  sd record --worktree HEAD main; check "$RC" "4"
}

# The orchestrator sets the run record's spec_delta from the PR head with
# ccm-spec-delta record, for a run that archived nothing itself (issue 111).
skills_run_record_spec_delta_from_pr_head() {
  local f missing=
  for f in skills/auto-ticket/SKILL.md skills/auto-ticket/autonomous-contract.md; do
    awk '$0 == "<!-- ccmagic:plain-delta -->" { b = 1 } $0 == "<!-- /ccmagic:plain-delta -->" { b = 0 } b' "$ROOT/$f" |
      qgrep -F 'ccm-spec-delta" record' || missing+=" $f"
  done
  # shellcheck disable=SC2016 # a literal ${CLAUDE_PLUGIN_ROOT}
  grep -qF 'Bash(${CLAUDE_PLUGIN_ROOT}/bin/ccm-spec-delta *), Bash(ccm-spec-delta *)' "$ROOT/skills/auto-ticket/SKILL.md" || missing+=" auto-ticket-grant"
  grep -qF 'whichever run archived it' "$ROOT/skills/work-ticket/spec-delta.md" || missing+=" work-ticket-resume"
  check "${missing# }" ""
}

# ---- pre-tool-use-guard: run record spec_delta (RD-174) -----------------------

# sdg_repo: the rv-12 branch with its delta archived by hand, the PR #7 base
# main (from the gh stub), and SDG_HEAD the PR head.
sdg_repo() {
  sd_repo
  sd_hand_archive 2026-12-03-rv-12-count-display
  SDG_FOLDER=openspec/changes/archive/2026-12-03-rv-12-count-display
  SDG_HEAD=$(git rev-parse HEAD)
  sdg_pr "$(git rev-parse main)"
}
# sdg_pr OID: PR #7's gh view, with base main at OID as GitHub reports it.
sdg_pr() { fx pr-view "{\"number\":7,\"state\":\"OPEN\",\"baseRefName\":\"main\",\"baseRefOid\":\"$1\",\"headRefOid\":\"$SDG_HEAD\"}"; }
# sdg_record [EXTRA]: a version 2 run record for PR #7 at SDG_HEAD; EXTRA is
# appended inside ccmagic after follow_ups (with its leading comma).
sdg_record() {
  printf '{"ccmagic": {"version": 2, "run_id": "r1", "ticket": "RV-12", "repo": "acme/app", "pr": 7, "head_sha": "%s", "outcome": "handed-off", "classification": "bug", "merge_owner": "reeve", "review_passes": 1, "feedback_passes": 0, "ci_attempts": 1, "findings": {"critical": 0, "high": 0}, "steps": [{"step": "work-ticket", "status": "done"}], "follow_ups": []%s}}' "$SDG_HEAD" "${1:-}"
}
# sdg_post RECORD: the summary comment as Step 6 posts it, through a heredoc.
sdg_post() {
  # shellcheck disable=SC2016 # literal backticks in the markdown being posted
  printf 'gh pr comment 7 --body-file - <<'"'"'CCM_SUMMARY_EOF'"'"'\n## Autonomous run summary\n\n### Run record\n```json\n%s\n```\nCCM_SUMMARY_EOF' "$1"
}
sdg_reason() { jq -r '.hookSpecificOutput.permissionDecisionReason // empty' <<<"$OUT"; }

guard_spec_delta_missing_is_denied() {
  sdg_repo
  hook "$(sdg_post "$(sdg_record)")"
  check "$(denied)" "deny"
  [[ $(sdg_reason) == *"has no spec_delta key"*"\"spec_delta\": \"$SDG_FOLDER\" as the last key inside ccmagic, right after follow_ups (before ci, when present)"*CCMAGIC_ALLOW_SPEC_DELTA=1* ]]
  # Autonomous agents get the same answer, with no override.
  hook "$(sdg_post "$(sdg_record)")" ccmagic:auto-finish
  check "$(denied)" "deny"
  [[ $(sdg_reason) != *CCMAGIC_ALLOW_SPEC_DELTA* ]]
}

# The interactive override, which an autonomous run never gets.
guard_spec_delta_interactive_override() {
  sdg_repo
  hook "CCMAGIC_ALLOW_SPEC_DELTA=1 $(sdg_post "$(sdg_record)")"
  check "$(denied)" "allow"
  hook "CCMAGIC_ALLOW_SPEC_DELTA=1 $(sdg_post "$(sdg_record)")" ccmagic:auto-finish
  check "$(denied)" "deny"
}

# The reason names what the record has, by its JSON type.
guard_spec_delta_reason_by_type() {
  sdg_repo
  hook "$(sdg_post "$(sdg_record ', "spec_delta": null')")"
  check "$(denied)" "deny"
  [[ $(sdg_reason) == *'has "spec_delta": null,'* ]]
  hook "$(sdg_post "$(sdg_record ', "spec_delta": ""')")"
  check "$(denied)" "deny"
  [[ $(sdg_reason) == *'has an empty spec_delta,'* ]]
  hook "$(sdg_post "$(sdg_record ', "spec_delta": 3')")"
  check "$(denied)" "deny"
  [[ $(sdg_reason) == *'has "spec_delta": 3,'* ]]
}

# A summary bigger than the pipe buffer is still read (a pipe into grep -q
# could lose the match to SIGPIPE).
guard_spec_delta_long_body() {
  sdg_repo
  local pad
  pad=$(head -c 70000 /dev/zero | tr '\0' 'x')
  hook "$(sdg_post "$pad
$(sdg_record)
$pad")"
  check "$(denied)" "deny"
  hook "$(sdg_post "$pad
$(sdg_record ", \"spec_delta\": \"$SDG_FOLDER\"")")"
  check "$(denied)" "allow"
}

# A local base ref that is behind the PR's base on GitHub: Reeve merged a newer
# main, with another PR's archive folder, into a branch that archives nothing.
# The merge base with the stale ref would count that folder as this PR's.
guard_spec_delta_uses_the_github_base() {
  sd_repo
  command rm -rf "$SDC"
  echo '// refactor' >>src/counter.js && gcommit 'refactor: counter'
  local old new
  old=$(git rev-parse main)
  git checkout -q main
  mkdir -p openspec/changes/archive/2026-12-02-rv-99-other
  echo other >openspec/changes/archive/2026-12-02-rv-99-other/proposal.md
  gcommit 'feat: rv-99 (#99)'
  new=$(git rev-parse HEAD)
  git checkout -q fix/rv-12
  g merge -q --no-edit main
  SDG_HEAD=$(git rev-parse HEAD)
  git update-ref refs/heads/main "$old"
  # Against the stale local main the other folder looks like this PR's.
  sd record "$SDG_HEAD" main
  check "$(jqval .spec_delta)" "openspec/changes/archive/2026-12-02-rv-99-other"
  sdg_pr "$new"
  hook "$(sdg_post "$(sdg_record)")"
  check "$(denied)" "allow"
}

guard_spec_delta_matching_is_allowed() {
  sdg_repo
  hook "$(sdg_post "$(sdg_record ", \"spec_delta\": \"$SDG_FOLDER\"")")"
  check "$(denied)" "allow"
}

guard_spec_delta_wrong_folder_is_denied() {
  sdg_repo
  hook "$(sdg_post "$(sdg_record ', "spec_delta": "openspec/changes/archive/2026-12-01-rv-12-other"')")"
  check "$(denied)" "deny"
  [[ $(sdg_reason) == *'has "spec_delta": "openspec/changes/archive/2026-12-01-rv-12-other"'*"$SDG_FOLDER"* ]]
  hook "$(sdg_post "$(sdg_record ', "spec_delta": "none"')")"
  check "$(denied)" "deny"
}

guard_spec_delta_no_archive_is_allowed() {
  sd_repo
  command rm -rf "$SDC"
  echo '// refactor' >>src/counter.js && gcommit 'refactor: counter'
  SDG_HEAD=$(git rev-parse HEAD)
  sdg_pr "$(git rev-parse main)"
  hook "$(sdg_post "$(sdg_record)")"
  check "$(denied)" "allow"
  hook "$(sdg_post "$(sdg_record ', "spec_delta": "none"')")"
  check "$(denied)" "allow"
}

guard_spec_delta_other_posts_are_allowed() {
  sdg_repo
  # A comment with no run record, and a body that only names ccmagic.
  hook "$(sdg_post 'Looks good; see "ccmagic" docs.')"
  check "$(denied)" "allow"
  hook 'gh pr comment 7 --body "Rebased on main."'
  check "$(denied)" "allow"
  # A Reeve spec ticket's record carries openspec and no spec_delta.
  hook "$(sdg_post "$(sdg_record ', "openspec": {"change": "add-reset", "section": "archive", "tasks_done": []}')")"
  check "$(denied)" "allow"
  # A version 1 fallback record has no head to check.
  hook "$(sdg_post '{"ccmagic": {"version": 1, "run_id": "r1", "fallback_reason": "x", "ticket": "RV-12"}}')"
  check "$(denied)" "allow"
}

guard_spec_delta_reads_body_files_and_quoted_bodies() {
  sdg_repo
  sdg_record >"$T/body.md"
  hook "gh pr comment 7 --body-file $T/body.md"
  check "$(denied)" "deny"
  hook "gh pr edit 7 -F $T/body.md"
  check "$(denied)" "deny"
  hook "gh api repos/acme/app/issues/7/comments -F body=@$T/body.md"
  check "$(denied)" "deny"
  # The record inside a double-quoted --body, its quotes escaped, with a $
  # and backticks in it, escaped as the shell needs.
  local rec
  # shellcheck disable=SC2016 # a literal $5 and backticks in the record
  rec=$(sdg_record | sed 's/"r1"/"cost $5, `x`"/')
  # shellcheck disable=SC2001 # one bracket class; ${rec//} would need four
  rec=$(sed 's/[\\"$`]/\\&/g' <<<"$rec")
  hook "gh pr comment 7 --body \"$rec\""
  check "$(denied)" "deny"
  # Inside a single-quoted --body, with an apostrophe written '\''.
  rec=$(sdg_record | sed "s/\"r1\"/\"the run's\"/")
  hook "gh pr comment 7 --body '${rec//\'/\'\\\'\'}'"
  check "$(denied)" "deny"
}

# Fails open: a base it cannot read, or a head the checkout does not have.
guard_spec_delta_fails_open() {
  sdg_repo
  fx_err pr-view 'HTTP 502' 1
  hook "$(sdg_post "$(sdg_record)")"
  check "$(denied)" "allow"
  # A base tip the checkout lacks and cannot fetch (no origin here).
  sdg_pr 1111111111111111111111111111111111111111
  hook "$(sdg_post "$(sdg_record)")"
  check "$(denied)" "allow"
  sdg_pr "$(git rev-parse main)"
  SDG_HEAD=0123456789abcdef0123456789abcdef01234567
  hook "$(sdg_post "$(sdg_record)")"
  check "$(denied)" "allow"
}

# ---- ccm-acceptance: Reeve's acceptance tests (RV-134, ccmagic issue 111) ------

acc() { run "$BIN/ccm-acceptance" "$@"; }
AD=e2e/acceptance/RD-41 AM=acceptance-pending/RD-41
# acc_repo: main with an app file.
acc_repo() { mkdir -p src && echo 'export const paused = false' >src/app.js && gcommit base; }
# acc_write_tests: what RD-41's tests ticket adds: tests citing AC-1 and AC-3,
# and the marker.
acc_write_tests() {
  mkdir -p "$AD" acceptance-pending
  printf '%s\n' 'acceptance("RD-41", "AC-1", "shows the pause confirmation", async ({ page }) => {})' \
    'acceptance("RD-41", "AC-3", "lists each tripped repo", async ({ page }) => {})' >"$AD/pause.spec.ts"
  echo '{"repos": []}' >"$AD/breakers.json"
  : >"$AM"
}

# Mode 1: the tests ticket (a reeve:acceptance block) adds only the tests and
# the marker, with a test title per criterion.
acceptance_tests_ticket_mode() {
  acc_repo
  git checkout -q -b feature/RD-50-acceptance-tests
  acc_write_tests
  acc tests --worktree --ids AC-1,AC-2,AC-3,AC-31 "$AD" "$AM" main
  check "$RC,$(jqval .pass),$(jqval .parent),$(jq -c .uncited <<<"$OUT")" '0,true,RD-41,["AC-2","AC-31"]'
  check "$(jq -c .tests <<<"$OUT")" "[\"$AD/breakers.json\",\"$AD/pause.spec.ts\"]"
  gcommit 'test: RD-41 acceptance tests'
  acc tests --ids AC-1,AC-3 "$AD" "$AM" main
  check "$RC,$(jq -c .uncited <<<"$OUT")" "0,[]"
  # Anything outside the directory and the marker breaks scope.
  echo 'export const paused = true' >src/app.js
  acc tests --worktree "$AD" "$AM" main
  check "$RC,$(jqval .rule),$(jqval .file)" "1,scope,src/app.js"
  git checkout -q -- src/app.js
  mkdir -p acceptance-pending && : >acceptance-pending/RD-77
  acc tests --worktree "$AD" "$AM" main
  check "$RC,$(jqval .rule),$(jqval .file)" "1,scope,acceptance-pending/RD-77"
  command rm -f acceptance-pending/RD-77
  # No marker: the tests would run as expected to pass against main.
  git rm -q "$AM"
  acc tests --worktree "$AD" "$AM" main
  check "$RC,$(jqval .rule)" "1,marker-missing"
  git checkout -q HEAD -- "$AM"
  # A marker alone is not a tests PR.
  git checkout -q main && git checkout -q -b feature/RD-51-empty
  mkdir -p acceptance-pending && : >"$AM"
  acc tests --worktree "$AD" "$AM" main
  check "$RC,$(jqval .rule)" "1,tests-missing"
  command rm -f "$AM"
  # Once the tests are on main, a second tests ticket for RD-41 is refused.
  git checkout -q main && git merge -q --ff-only feature/RD-50-acceptance-tests && git checkout -q -b feature/RD-52-again
  acc tests "$AD" "$AM" main
  check "$RC,$(jqval .rule)" "1,exists"
  acc tests "$AD" acceptance-pending/RD-42 main; check "$RC" "4"
  acc tests ../x/RD-41 acceptance-pending/RD-41 main; check "$RC" "4"
  acc tests e2e/acceptance/RD-41 e2e/acceptance/RD-41/RD-41 main; check "$RC" "4"
  acc tests --ids 3 "$AD" "$AM" main; check "$RC" "4"
}

# Mode 2: the build of a ticket whose tests merged deletes the marker, edits
# no test, and fails while the marker stays.
acceptance_build_mode() {
  acc_repo
  acc_write_tests
  gcommit 'test: RD-41 acceptance tests'
  git checkout -q -b feature/RD-41-pause-confirmation
  acc find RD-41 main
  check "$RC,$(jqval .applies),$(jqval .source),$(jqval .dir),$(jqval .marker),$(jqval .marker_present)" "0,true,detected,$AD,$AM,true"
  check "$(jq -c .tests <<<"$OUT")" "[\"$AD/breakers.json\",\"$AD/pause.spec.ts\"]"
  echo 'export const paused = true' >src/app.js
  acc build --worktree RD-41 main
  check "$RC,$(jqval .rule),$(jqval .file)" "1,still-pending,$AM"
  git rm -q "$AM"
  acc build --worktree RD-41 main
  check "$RC,$(jqval .pass)" "0,true"
  # Loosening a test, or touching another ticket's tests or marker, fails.
  echo 'test.skip("AC-1")' >>"$AD/pause.spec.ts"
  acc build --worktree RD-41 main
  check "$RC,$(jqval .rule),$(jqval .file)" "1,tests-changed,$AD/pause.spec.ts"
  git checkout -q -- "$AD/pause.spec.ts"
  mkdir -p e2e/acceptance/RD-60 && echo x >e2e/acceptance/RD-60/new.spec.ts
  acc build --worktree RD-41 main
  check "$RC,$(jqval .rule),$(jqval .file)" "1,tests-changed,e2e/acceptance/RD-60/new.spec.ts"
  command rm -rf e2e/acceptance/RD-60
  gcommit 'feat: pause confirmation'
  acc build RD-41 main
  check "$RC,$(jqval .pass)" "0,true"
  # Another ticket has no tests; its build is unaffected.
  acc find RD-99 main; check "$RC,$(jqval .applies)" "0,false"
  acc build RD-99 main; check "$RC,$(jqval .applies),$(jqval .pass)" "0,false,true"
  acc find 41 main; check "$RC,$(jqval .applies)" "0,false"
}

acceptance_find_needs_marker_or_config() {
  acc_repo
  mkdir -p docs/RD-60 && echo notes >docs/RD-60/notes.md && gcommit 'docs: RD-60 notes'
  acc find RD-60 main
  check "$RC,$(jqval .applies)" "0,false"
  [[ $(jqval .detail) == "docs/RD-60 exists at main with no marker file named RD-60 beside it"* ]]
  # Two candidate directories are ambiguous.
  acc_write_tests
  mkdir -p docs/RD-41 && echo notes >docs/RD-41/notes.md && gcommit 'tests and notes'
  acc find RD-41 main
  check "$RC,$(jqval .rule)" "1,ambiguous"
  # The config names the directories, and wins over detection; a built
  # ticket (no marker) still has its tests, read-only.
  config $'acceptance_path: e2e/acceptance\nacceptance_pending: acceptance-pending'
  git rm -q "$AM" && git rm -rq docs/RD-41 && gcommit 'feat: RD-41 built'
  git checkout -q -b feature/RD-41-follow-up
  acc find RD-41 main
  check "$RC,$(jqval .applies),$(jqval .source),$(jqval .marker_present)" "0,true,config,false"
  acc build RD-41 main; check "$RC" "0"
  echo 'loosened' >>"$AD/pause.spec.ts"
  acc build --worktree RD-41 main; check "$RC,$(jqval .rule)" "1,tests-changed"
  config 'acceptance_path: e2e/acceptance'
  acc find RD-41 main; check "$RC" "3"
  config $'acceptance_path: e2e/acceptance\nacceptance_pending: e2e/acceptance/pending'
  acc find RD-41 main; check "$RC" "3"
  acc frob; check "$RC" "4"
  acc find RD-41; check "$RC" "4"
}

stop_handshake_accepts_spec_delta() {
  run_stop_hook $'Opened PR #7.\n\n```\nstatus: done\nreason: https://github.com/acme/app/pull/7\nfollow_ups: []\nspec_delta: openspec/changes/archive/2026-10-14-eng-1-fix\nrequested_state: In Review\n```' ccmagic:auto-work
  check "$(blocked)" "allow"
}

# ---- ccm-openspec-version (RV-87) --------------------------------------------

# ov_run OUTPUT [EXIT]: put a stub `openspec` printing OUTPUT first on PATH and
# run the helper; with no argument, no stub (and no other openspec) on PATH.
ov_run() {
  mkdir -p "$T/ovbin" "$T/ovempty"
  command rm -f "$T/ovbin/openspec"
  local p=$T/ovempty:/usr/bin:/bin
  if [ $# -gt 0 ]; then
    printf '#!/bin/sh\nprintf "%%s\\n" %q\n' "$1" >|"$T/ovbin/openspec"
    chmod +x "$T/ovbin/openspec"
    p=$T/ovbin:$p
  fi
  OUT=$(PATH=$p "$BIN/ccm-openspec-version" 2>"$T/stderr") && RC=0 || RC=$?
}

openspecver_ok() {
  ov_run 1.14.1
  check "$RC,$OUT" '0,{"version": "1.14.1", "tested": "1.14.1", "status": "ok"}'
}

openspecver_newer() {
  local v got=
  for v in 1.14.2 1.20.0 1.15.0; do
    ov_run "$v"
    got+="$RC,$(jq -r .status <<<"$OUT"),$(jq -r .version <<<"$OUT");"
  done
  check "$got" "0,newer,1.14.2;0,newer,1.20.0;0,newer,1.15.0;"
}

openspecver_too_old() {
  local v got=
  for v in 1.13.2 1.14.0 1.9.9 0.99.0; do
    ov_run "$v"
    got+="$RC,$(jq -r .status <<<"$OUT");"
  done
  check "$got" "1,too-old;1,too-old;1,too-old;1,too-old;"
}

openspecver_unsupported() {
  local v got=
  for v in 2.0.0 10.1.1 garbage "1.14" "v1.14.1" "1.14.1-beta.1" ""; do
    ov_run "$v"
    got+="$RC,$(jq -r .status <<<"$OUT");"
  done
  check "$got" "1,unsupported;1,unsupported;1,unsupported;1,unsupported;1,unsupported;1,unsupported;1,unsupported;"
  ov_run 2.0.0
  check "$(jq -c '[.version,.tested]' <<<"$OUT")" '["2.0.0","1.14.1"]'
  ov_run garbage
  check "$(jq -c '.version' <<<"$OUT")" 'null'
}

openspecver_missing() {
  ov_run
  check "$RC,$OUT" '1,{"version": null, "tested": "1.14.1", "status": "missing"}'
}

openspecver_usage() {
  OUT=$("$BIN/ccm-openspec-version" extra 2>/dev/null) && RC=0 || RC=$?
  check "$RC" "4"
}

# The version lives in the helper alone: no skill or script repeats it.
openspecver_version_in_one_place() {
  local hits
  hits=$(git -C "$ROOT" grep -lE '1\.14\.1' -- skills agents hooks bin | grep -v '^bin/ccm-openspec-version$' || true)
  check "$hits" ""
}

# ---- ccm-harness -----------------------------------------------------------

harness_check_absent() {
  run "$BIN/ccm-harness" check
  check "$RC,$(jqval .status)" "2,absent"
}

harness_check_ok() {
  need_compose || return 0
  harness_file
  run "$BIN/ccm-harness" check
  check "$RC,$(jqval .status),$(jqval .declaration.app.port),$(jqval .declaration.runner.workdir)" "0,ok,80,w"
}

harness_check_rejects_interpolation() {
  need_compose || return 0
  # shellcheck disable=SC2016  # literal $ is the point of this test
  harness_file '    environment: [ "TOKEN=${GH_TOKEN}" ]'
  run "$BIN/ccm-harness" check
  check "$RC,$(jqval .rule)" "1,interpolation"
}

harness_check_allows_escaped_dollar() {
  need_compose || return 0
  # shellcheck disable=SC2016  # literal $ is the point of this test
  harness_file '    command: [ "sh", "-c", "echo $$HOME" ]'
  run "$BIN/ccm-harness" check
  check "$(jqval .status)" "ok"
}

harness_check_rejects_env_file() {
  need_compose || return 0
  mkdir -p .ccmagic && echo 'A=1' >.ccmagic/app.env
  harness_file '    env_file: [ app.env ]'
  run "$BIN/ccm-harness" check
  check "$RC,$(jqval .rule)" "1,env-file"
}

# A missing env file is still the env-file rule, not a Compose failure.
harness_check_rejects_missing_env_file() {
  need_compose || return 0
  harness_file '    env_file: [ missing.env ]'
  run "$BIN/ccm-harness" check
  check "$RC,$(jqval .rule)" "1,env-file"
}

# Review focus 2: a bare key would take the caller's value.
harness_check_rejects_environment_passthrough() {
  need_compose || return 0
  harness_file '    environment: [ GH_TOKEN ]'
  GH_TOKEN=leak run "$BIN/ccm-harness" check
  check "$RC,$(jqval .rule)" "1,environment-passthrough"
  [[ $OUT != *leak* ]] || { echo "    the token reached the output"; return 1; }
}

harness_check_rejects_published_port() {
  need_compose || return 0
  harness_file '    ports: [ "8080:80" ]'
  run "$BIN/ccm-harness" check
  check "$RC,$(jqval .rule)" "1,published-port"
}

harness_check_rejects_privileged() {
  need_compose || return 0
  harness_file '    privileged: true'
  run "$BIN/ccm-harness" check
  check "$RC,$(jqval .rule)" "1,forbidden-key"
}

harness_check_rejects_network_mode_host() {
  need_compose || return 0
  harness_file '    network_mode: host'
  run "$BIN/ccm-harness" check
  check "$RC,$(jqval .rule)" "1,forbidden-key"
}

harness_check_bind_mount_only_under_flag() {
  need_compose || return 0
  harness_file '    volumes: [ "./app:/srv" ]'
  run "$BIN/ccm-harness" check
  check "$(jqval .status)" "ok"
  CCM_HARNESS_NO_BIND_MOUNTS=1 run "$BIN/ccm-harness" check
  check "$RC,$(jqval .rule)" "1,bind-mount"
}

harness_check_missing_declaration() {
  need_compose || return 0
  mkdir -p .ccmagic && printf 'services:\n  web:\n    image: nginx:1.27-alpine\n' >.ccmagic/harness.compose.yml
  run "$BIN/ccm-harness" check
  check "$RC,$(jqval .rule)" "1,declaration"
}

harness_check_playwright_needs_lockfile() {
  need_compose || return 0
  harness_file
  echo '{"name":"w","devDependencies":{"@playwright/test":"^1.48.0"}}' >w/package.json
  run "$BIN/ccm-harness" check
  check "$RC,$(jqval .rule)" "1,playwright-lockfile"
}

harness_check_playwright_version_must_match() {
  need_compose || return 0
  harness_file
  sed -i.bak 's#node:22-alpine#mcr.microsoft.com/playwright:v1.48.0-noble#' .ccmagic/harness.compose.yml && rm -f .ccmagic/harness.compose.yml.bak
  echo '{"name":"w","devDependencies":{"@playwright/test":"^1.48.0"}}' >w/package.json
  echo '{"lockfileVersion":3,"packages":{"node_modules/@playwright/test":{"version":"1.61.1"}}}' >w/package-lock.json
  git add -A && git -c user.email=t@t -c user.name=t commit -qm lock
  run "$BIN/ccm-harness" check
  check "$RC,$(jqval .rule)" "1,playwright-version"
  sed -i.bak 's#v1.48.0#v1.61.1#' .ccmagic/harness.compose.yml && rm -f .ccmagic/harness.compose.yml.bak
  run "$BIN/ccm-harness" check
  check "$(jqval .status)" "ok"
}

harness_check_rejects_interpolation_in_include() {
  need_compose || return 0
  mkdir -p .ccmagic
  # shellcheck disable=SC2016  # literal ${...} is the point of this test
  printf 'services:\n  other:\n    image: nginx:1.27-alpine\n    environment: [ "TOKEN=${GH_TOKEN}" ]\n' >.ccmagic/inc.yml
  harness_file
  { echo 'include: [ inc.yml ]'; cat .ccmagic/harness.compose.yml; } >.ccmagic/h2.yml && mv -f .ccmagic/h2.yml .ccmagic/harness.compose.yml
  GH_TOKEN=leak run "$BIN/ccm-harness" check
  check "$RC,$(jqval .rule)" "1,interpolation"
  [[ $OUT != *leak* ]] || { echo "    the token reached the output"; return 1; }
}

harness_check_rejects_yaml_escaped_interpolation() {
  need_compose || return 0
  harness_file '    environment: [ "TOKEN=\x24{GH_TOKEN}" ]'
  run "$BIN/ccm-harness" check
  check "$RC,$(jqval .rule)" "1,interpolation"
}

harness_check_allows_dollar_in_comment() {
  need_compose || return 0
  # shellcheck disable=SC2016  # literal $ is the point of this test
  harness_file '    # set $HOME later'
  run "$BIN/ccm-harness" check
  check "$(jqval .status)" "ok"
}

harness_check_rejects_hsts_tld_service_name() {
  need_compose || return 0
  local name
  for name in app dev; do
    harness_file
    sed -i.bak -e "s#^  web:#  $name:#" -e "s#service: web#service: $name#" .ccmagic/harness.compose.yml && rm -f .ccmagic/harness.compose.yml.bak
    run "$BIN/ccm-harness" check
    check "$RC,$(jqval .rule)" "1,service-name" || return 1
    git checkout -q -- . 2>/dev/null
    git reset -q --hard HEAD~1
  done
  harness_file
  run "$BIN/ccm-harness" check
  check "$RC,$(jqval .status)" "0,ok"
}

harness_check_rejects_app_not_a_mapping() {
  need_compose || return 0
  harness_file
  sed -i.bak 's#^  app: {.*#  app: nope#' .ccmagic/harness.compose.yml && rm -f .ccmagic/harness.compose.yml.bak
  run "$BIN/ccm-harness" check
  check "$RC,$(jqval .rule)" "1,declaration"
}

harness_check_rejects_runner_not_a_mapping() {
  need_compose || return 0
  harness_file
  sed -i.bak 's#^  runner: {.*#  runner: [ x ]#' .ccmagic/harness.compose.yml && rm -f .ccmagic/harness.compose.yml.bak
  run "$BIN/ccm-harness" check
  check "$RC,$(jqval .rule)" "1,declaration"
}

# Review focus 1: Compose refuses uppercase project names.
harness_project_name_is_lowercase() {
  need_compose || return 0
  harness_file
  run "$BIN/ccm-harness" check AIE-317
  check "$(jqval .project)" "ccm-aie-317"
  run "$BIN/ccm-harness" check '#42'
  check "$(jqval .project)" "ccm--42"
}

harness_up_down_round_trip() {
  need_docker || return 0
  harness_file
  run "$BIN/ccm-harness" up ENG-9
  check "$RC,$(jqval .status),$(jqval .app_url),$(jqval .published_url)" "0,up,http://web:80,null"
  docker exec ccm-eng-9-runner node -e 'fetch(process.env.APP_BASE_URL).then(r => r.text()).then(t => process.exit(t.includes("harness ok") ? 0 : 1))'
  run "$BIN/ccm-harness" down ENG-9
  check "$(jqval .status)" "down"
  check "$(docker ps -aq --filter label=com.docker.compose.project=ccm-eng-9 | wc -l | tr -d ' ')" "0"
  check "$(docker ps -aq --filter label=ccm.project=ccm-eng-9 | wc -l | tr -d ' ')" "0"
}

# A failed up takes its stack down: no container with either label remains.
no_stack_left() {
  check "$(docker ps -aq --filter "label=com.docker.compose.project=$1" | wc -l | tr -d ' ')" "0"
  check "$(docker ps -aq --filter "label=ccm.project=$1" | wc -l | tr -d ' ')" "0"
}

harness_up_reports_unhealthy_with_logs() {
  need_docker || return 0
  harness_file
  sed -i.bak 's#health: /,#health: /missing,#; s#health_timeout_seconds: 120#health_timeout_seconds: 10#' .ccmagic/harness.compose.yml && rm -f .ccmagic/harness.compose.yml.bak
  git -c user.email=t@t -c user.name=t commit -qam unhealthy
  local t0 t1
  t0=$(date +%s)
  run "$BIN/ccm-harness" up ENG-10
  t1=$(date +%s)
  check "$RC,$(jqval .status)" "1,unhealthy"
  # The health clock starts after the build, so the whole call is the build
  # plus 10 seconds plus one probe and slack.
  [ $((t1 - t0)) -lt 120 ] || { echo "    up took $((t1 - t0))s"; return 1; }
  [[ $(jqval .logs) == *nginx* ]] || { echo "    no service logs in the result"; return 1; }
  no_stack_left ccm-eng-10
}

harness_up_reports_build_failure() {
  need_docker || return 0
  harness_file
  echo 'RUN false' >>.ccmagic/app/Dockerfile
  git -c user.email=t@t -c user.name=t commit -qam broken
  run "$BIN/ccm-harness" up ENG-11
  check "$RC,$(jqval .status)" "1,build-failed"
  no_stack_left ccm-eng-11
}

harness_up_reports_runner_failure() {
  need_docker || return 0
  harness_file
  sed -i.bak 's#image: "node:22-alpine"#image: "ccm-harness-test-no-such-image:0"#' .ccmagic/harness.compose.yml && rm -f .ccmagic/harness.compose.yml.bak
  git -c user.email=t@t -c user.name=t commit -qam no-runner
  run "$BIN/ccm-harness" up ENG-19
  check "$RC,$(jqval .status)" "1,runner-failed"
  no_stack_left ccm-eng-19
}

harness_up_publishes_only_on_request() {
  need_docker || return 0
  harness_file
  CCM_HARNESS_PUBLISH=1 run "$BIN/ccm-harness" up ENG-12
  [[ $(jqval .published_url) == http://127.0.0.1:* ]] || { echo "    published_url: $(jqval .published_url)"; return 1; }
  curl -fsS "$(jqval .published_url)/" | qgrep 'harness ok'
  "$BIN/ccm-harness" down ENG-12 >/dev/null
}

harness_up_twice_starts_fresh() {
  need_docker || return 0
  harness_file
  "$BIN/ccm-harness" up ENG-13 >/dev/null
  docker exec ccm-eng-13-runner sh -c 'echo stale > /work/marker'
  run "$BIN/ccm-harness" up ENG-13
  check "$(jqval .status)" "up"
  docker exec ccm-eng-13-runner test ! -e /work/marker
  "$BIN/ccm-harness" down ENG-13 >/dev/null
}

harness_seed_and_shoot() {
  need_docker || return 0
  harness_file '' '  seed: { command: [ node, seed.js ] }
  env: { GREETING: hello }'
  echo 'require("fs").writeFileSync("/work/seeded", process.env.GREETING)' >w/seed.js
  git add -A && git -c user.email=t@t -c user.name=t commit -qm seed
  "$BIN/ccm-harness" up ENG-30 >/dev/null
  run "$BIN/ccm-harness" seed ENG-30
  check "$RC,$(jqval .status)" "0,seeded"
  check "$(docker exec ccm-eng-30-runner cat /work/seeded)" "hello"
  cat >"$T/shoot.js" <<'EOS'
const fs = require('fs');
fetch(process.env.APP_BASE_URL).then(r => r.text()).then(t => {
  fs.writeFileSync(process.env.OUT_DIR + '/home.png', t);
  fs.writeFileSync(process.env.OUT_DIR + '/notes.txt', 'not a png');
});
EOS
  TMPDIR=$T run "$BIN/ccm-harness" shoot ENG-30 "$T/shoot.js"
  check "$RC,$(jqval .status),$(jqval '.files | length')" "0,shot,1"
  grep -q 'harness ok' "$(jqval '.files[0]')"
  "$BIN/ccm-harness" down ENG-30 >/dev/null
}

# Review focus 4: the sandbox masks some tracked dotfiles with /dev/null; a
# FIFO replacing a committed file stands in for that device node here.
harness_seed_skips_non_regular_files() {
  need_docker || return 0
  harness_file
  echo real >w/.masked
  git add -A && git -c user.email=t@t -c user.name=t commit -qm masked
  command rm -f w/.masked
  mkfifo w/.masked
  "$BIN/ccm-harness" up ENG-31 >/dev/null
  run "$BIN/ccm-harness" seed ENG-31
  check "$RC,$(jqval .status)" "0,seeded"
  docker exec ccm-eng-31-runner test -f /work/package.json
  docker exec ccm-eng-31-runner test ! -e /work/.masked
  "$BIN/ccm-harness" down ENG-31 >/dev/null
}

harness_seed_reports_failing_step() {
  need_docker || return 0
  harness_file '' '  seed: { command: [ node, -e, "process.exit(3)" ] }'
  "$BIN/ccm-harness" up ENG-32 >/dev/null
  run "$BIN/ccm-harness" seed ENG-32
  check "$RC,$(jqval .status),$(jqval .step),$(jqval .exit_code)" "1,seed-failed,seed-command,3"
  "$BIN/ccm-harness" down ENG-32 >/dev/null
}

harness_seed_needs_up() {
  need_compose || return 0
  harness_file
  run "$BIN/ccm-harness" seed ENG-33
  check "$RC,$(jqval .status)" "1,not-up"
}

harness_seed_sql_runs_in_the_database_service() {
  need_docker || return 0
  harness_file '  db:
    image: postgres:16-alpine
    environment: [ "POSTGRES_PASSWORD=pw" ]
    healthcheck: { test: [ "CMD-SHELL", "pg_isready -U postgres" ], interval: 2s, timeout: 3s, retries: 30 }' '  seed: { sql: { service: db, file: seed.sql } }'
  echo "create table t (n int); insert into t values (42);" >seed.sql
  git add -A && git -c user.email=t@t -c user.name=t commit -qm sql
  "$BIN/ccm-harness" up ENG-34 >/dev/null
  run "$BIN/ccm-harness" seed ENG-34
  check "$RC,$(jqval .status),$(jqval '.steps[0].name')" "0,seeded,seed-sql"
  check "$(docker exec "$(docker ps -q --filter label=com.docker.compose.project=ccm-eng-34 --filter label=com.docker.compose.service=db)" psql -U postgres -tAc 'select n from t')" "42"
  "$BIN/ccm-harness" down ENG-34 >/dev/null
}

harness_down_works_without_a_valid_harness_file() {
  need_docker || return 0
  harness_file
  "$BIN/ccm-harness" up ENG-14 >/dev/null
  rm -f .ccmagic/harness.compose.yml
  run "$BIN/ccm-harness" down ENG-14
  check "$RC,$(jqval .status)" "0,down"
  check "$(docker ps -aq --filter label=com.docker.compose.project=ccm-eng-14 | wc -l | tr -d ' ')" "0"
  check "$(docker ps -aq --filter label=ccm.project=ccm-eng-14 | wc -l | tr -d ' ')" "0"
}

harness_sweep_removes_old_stacks_only() {
  need_docker || return 0
  docker run -d --name ccm-sweep-old --label com.docker.compose.project=ccm-sweep-old alpine:3.20 sleep 600 >/dev/null
  docker run -d --name other-sweep --label com.docker.compose.project=other-sweep alpine:3.20 sleep 600 >/dev/null
  run "$BIN/ccm-harness" sweep 0
  [[ $(jqval '.removed | join(",")') == *ccm-sweep-old* ]] || { echo "    removed: $(jqval .removed)"; return 1; }
  check "$(docker ps -aq --filter name=ccm-sweep-old | wc -l | tr -d ' ')" "0"
  check "$(docker ps -aq --filter name=other-sweep | wc -l | tr -d ' ')" "1"
  docker rm -f other-sweep >/dev/null
  run "$BIN/ccm-harness" sweep 6
  check "$(jqval '.removed | length')" "0"
}

# Review focus 3: a prepare replaces any earlier result before --wait reads.
harness_wait_never_reads_previous_result() {
  need_compose || return 0
  harness_file
  local s
  s="$(git rev-parse --path-format=absolute --git-dir)/ccmagic/harness/ccm-eng-20"
  mkdir -p "$s"
  echo '{"run":"old","prepared_at":1,"claimed_at":1,"heartbeat_at":1,"final":{"status":"up"},"exit_code":0}' >"$s/up.json"
  run "$BIN/ccm-harness" up ENG-20 --prepare
  check "$(jqval .status)" "prepared"
  CCM_HARNESS_STALE_SECONDS=30 run "$BIN/ccm-harness" up ENG-20 --wait 1
  check "$RC,$(jqval .status)" "6,running"
}

harness_wait_reports_unattached_run_dead() {
  need_compose || return 0
  harness_file
  "$BIN/ccm-harness" up ENG-21 --prepare >/dev/null
  sleep 3
  CCM_HARNESS_STALE_SECONDS=3 run "$BIN/ccm-harness" up ENG-21 --wait 1
  check "$RC,$(jqval .status)" "1,dead"
}

harness_attach_refuses_wrong_or_claimed_run() {
  need_compose || return 0
  harness_file
  "$BIN/ccm-harness" up ENG-22 --prepare >/dev/null
  run "$BIN/ccm-harness" up ENG-22 --attach not-the-run
  check "$RC,$(jqval .status)" "4,refused"
}

harness_prepare_attach_wait_round_trip() {
  need_docker || return 0
  harness_file
  local run_id
  run "$BIN/ccm-harness" up ENG-23 --prepare
  run_id=$(jqval .run)
  "$BIN/ccm-harness" up ENG-23 --attach "$run_id" >/dev/null 2>&1 &
  run "$BIN/ccm-harness" up ENG-23 --wait 300
  check "$RC,$(jqval .status)" "0,up"
  wait
  run "$BIN/ccm-harness" up ENG-23 --attach "$run_id"
  check "$RC,$(jqval .status)" "4,refused"
  "$BIN/ccm-harness" down ENG-23 >/dev/null
}

# A lock holder killed mid-write leaves its lock directory; later calls break it.
harness_prepare_survives_a_stale_lock() {
  need_compose || return 0
  harness_file
  local s
  s="$(git rev-parse --path-format=absolute --git-dir)/ccmagic/harness/ccm-eng-24"
  mkdir -p "$s/lock"
  run "$BIN/ccm-harness" up ENG-24 --prepare
  check "$RC,$(jqval .status)" "0,prepared"
}

# A harness whose health never passes, so an attached up stays running.
hx_slow_health() {
  harness_file
  sed -i.bak -e 's#health: /,#health: /missing,#' -e "s#health_timeout_seconds: 120#health_timeout_seconds: ${1:-600}#" .ccmagic/harness.compose.yml
  command rm -f .ccmagic/harness.compose.yml.bak
  git add -A && git -c user.email=t@t -c user.name=t commit -qm slow
}

# Wait until up.json of PROJECT has a claim, up to 30 s.
hx_wait_claimed() {
  local f i
  f="$(git rev-parse --path-format=absolute --git-dir)/ccmagic/harness/$1/up.json"
  for i in $(seq 1 60); do
    [ "$(jq -r '.claimed_at // empty' "$f" 2>/dev/null)" != "" ] && return 0
    sleep 0.5
  done
  return 1
}

# Review fix 1: a SIGKILLed attach leaves do_up running; the run stays live
# until it ends, then goes dead.
harness_wait_reports_killed_attach_dead() {
  need_docker || return 0
  hx_slow_health 25
  local run_id pid kids k t0 elapsed
  run "$BIN/ccm-harness" up ENG-25 --prepare
  run_id=$(jqval .run)
  CCM_HARNESS_STALE_SECONDS=6 "$BIN/ccm-harness" up ENG-25 --attach "$run_id" >/dev/null 2>&1 &
  pid=$!
  hx_wait_claimed ccm-eng-25 || { kill -9 "$pid"; return 1; }
  kids=$(pgrep -P "$pid" || true)
  t0=$(date +%s)
  kill -9 "$pid"
  wait "$pid" 2>/dev/null || true
  sleep 9
  CCM_HARNESS_STALE_SECONDS=6 run "$BIN/ccm-harness" up ENG-25 --prepare
  check "$RC,$(jqval .status)" "6,running"
  CCM_HARNESS_STALE_SECONDS=6 run "$BIN/ccm-harness" up ENG-25 --wait 90
  elapsed=$(($(date +%s) - t0))
  for k in $kids; do pkill -9 -P "$k" 2>/dev/null || true; kill -9 "$k" 2>/dev/null || true; done
  "$BIN/ccm-harness" down ENG-25 >/dev/null
  check "$RC,$(jqval .status)" "1,dead"
  # do_up's health wait (25 s) had to finish first.
  [ "$elapsed" -ge 25 ] || { echo "    dead after only ${elapsed}s"; return 1; }
}

# Review fix 2: a live run is never replaced.
harness_prepare_refuses_while_run_is_live() {
  need_docker || return 0
  hx_slow_health
  local run_id pid kids k s before
  s="$(git rev-parse --path-format=absolute --git-dir)/ccmagic/harness/ccm-eng-26/up.json"
  run "$BIN/ccm-harness" up ENG-26 --prepare
  run_id=$(jqval .run)
  "$BIN/ccm-harness" up ENG-26 --attach "$run_id" >/dev/null 2>&1 &
  pid=$!
  hx_wait_claimed ccm-eng-26 || { kill -9 "$pid"; return 1; }
  kids=$(pgrep -P "$pid" || true)
  before=$(jq -S -c 'del(.heartbeat_at)' "$s")
  run "$BIN/ccm-harness" up ENG-26 --prepare
  local rc_status
  rc_status="$RC,$(jqval .status),$(jqval .run)"
  local after
  after=$(jq -S -c 'del(.heartbeat_at)' "$s")
  kill "$pid" 2>/dev/null
  for k in $kids; do pkill -9 -P "$k" 2>/dev/null || true; kill -9 "$k" 2>/dev/null || true; done
  wait "$pid" 2>/dev/null || true
  "$BIN/ccm-harness" down ENG-26 >/dev/null
  check "$rc_status" "6,running,$run_id"
  check "$after" "$before"
}

# Review fix 2: a run declared dead cannot be attached late, and can be replaced.
harness_dead_run_cannot_be_attached() {
  need_compose || return 0
  harness_file
  local run_id
  run "$BIN/ccm-harness" up ENG-27 --prepare
  run_id=$(jqval .run)
  sleep 3
  CCM_HARNESS_STALE_SECONDS=3 run "$BIN/ccm-harness" up ENG-27 --wait 1
  check "$RC,$(jqval .status)" "1,dead"
  run "$BIN/ccm-harness" up ENG-27 --attach "$run_id"
  check "$RC,$(jqval .status)" "4,refused"
  run "$BIN/ccm-harness" up ENG-27 --prepare
  check "$RC,$(jqval .status)" "0,prepared"
}

# A late failure of a run --wait declared dead leaves the newer run's stack up:
# do_up's cleanup takes the stack down only while up.json still names its run.
harness_dead_run_failure_spares_newer_stack() {
  need_docker || return 0
  hx_slow_health 40
  local s a b pid_a pid_b i b_status runner up_a=
  s="$(git rev-parse --path-format=absolute --git-dir)/ccmagic/harness/ccm-eng-28"
  run "$BIN/ccm-harness" up ENG-28 --prepare
  a=$(jqval .run)
  "$BIN/ccm-harness" up ENG-28 --attach "$a" >/dev/null 2>&1 &
  pid_a=$!
  # Wait until A's runner is up, so A is in its health wait.
  for i in $(seq 1 120); do
    [ "$(docker inspect -f '{{.State.Running}}' ccm-eng-28-runner 2>/dev/null)" = true ] && { up_a=1; break; }
    sleep 0.5
  done
  # Mark A dead the way mark_dead does, then make the health check pass for B.
  jq --arg r "$a" '.final = {status: "dead", run: $r, reason: "test"} | .exit_code = 1 | .abandoned = true' \
    "$s/up.json" >|"$s/up.json.tmp" && command mv -f "$s/up.json.tmp" "$s/up.json"
  sed -i.bak 's#health: /missing,#health: /,#' .ccmagic/harness.compose.yml && command rm -f .ccmagic/harness.compose.yml.bak
  git -c user.email=t@t -c user.name=t commit -qam healthy
  run "$BIN/ccm-harness" up ENG-28 --prepare
  b=$(jqval .run)
  "$BIN/ccm-harness" up ENG-28 --attach "$b" >/dev/null 2>&1 &
  pid_b=$!
  run "$BIN/ccm-harness" up ENG-28 --wait 120
  b_status="$RC,$(jqval .status)"
  wait "$pid_b" 2>/dev/null || true
  # A's health wait (40 s from its runner start) ends in unhealthy and cleanup.
  wait "$pid_a" 2>/dev/null || true
  runner=$(docker inspect -f '{{.State.Running}}' ccm-eng-28-runner 2>/dev/null || echo missing)
  "$BIN/ccm-harness" down ENG-28 >/dev/null
  check "$up_a" "1"
  check "$b_status" "0,up"
  check "$runner" "true"
}

evidence_setup() {
  git init -q --bare "$T/remote.git"
  git remote add origin "$T/remote.git"
  printf 'png-1' >"$T/a.png"
  printf 'png-2' >"$T/b.png"
}

harness_evidence_parentless_commit() {
  need_compose || return 0
  harness_file
  evidence_setup
  fx repo-view '{"nameWithOwner":"acme/app","visibility":"PRIVATE","defaultBranchRef":{"name":"main"}}'
  local head before
  head=$(git rev-parse HEAD)
  before=$(git status --porcelain; git rev-parse HEAD; git branch --show-current)
  run "$BIN/ccm-harness" evidence ENG-40 "$head" "$T/a.png" "$T/b.png"
  check "$RC,$(jqval .status),$(jqval .ref)" "0,pushed,refs/heads/ccmagic-evidence/ENG-40"
  check "$(git -C "$T/remote.git" rev-list --parents -n1 refs/heads/ccmagic-evidence/ENG-40 | wc -w | tr -d ' ')" "1"
  check "$(git -C "$T/remote.git" ls-tree -r --name-only refs/heads/ccmagic-evidence/ENG-40 | tr '\n' ' ')" "$head/a.png $head/b.png "
  check "$(jqval '.urls[0].url')" "https://github.com/acme/app/blob/$(jqval .commit)/$head/a.png?raw=true"
  check "$(git status --porcelain; git rev-parse HEAD; git branch --show-current)" "$before"
}

harness_evidence_replaces_previous_round() {
  need_compose || return 0
  harness_file
  evidence_setup
  fx repo-view '{"nameWithOwner":"acme/app","visibility":"PRIVATE","defaultBranchRef":{"name":"main"}}'
  "$BIN/ccm-harness" evidence ENG-41 "$(git rev-parse HEAD)" "$T/a.png" >/dev/null
  run "$BIN/ccm-harness" evidence ENG-41 "$(git rev-parse HEAD)" "$T/b.png"
  check "$(git -C "$T/remote.git" ls-tree -r --name-only refs/heads/ccmagic-evidence/ENG-41 | sed 's#.*/##')" "b.png"
}

# Review focus 5.
harness_evidence_skipped_on_public_repo() {
  need_compose || return 0
  harness_file
  evidence_setup
  fx repo-view '{"nameWithOwner":"acme/app","visibility":"PUBLIC","defaultBranchRef":{"name":"main"}}'
  run "$BIN/ccm-harness" evidence ENG-42 "$(git rev-parse HEAD)" "$T/a.png"
  check "$RC,$(jqval .status)" "0,skipped"
  check "$(git -C "$T/remote.git" for-each-ref | wc -l | tr -d ' ')" "0"
}

harness_evidence_push_failure_is_reported() {
  need_compose || return 0
  harness_file
  git remote add origin "$T/missing.git"
  printf 'png' >"$T/a.png"
  fx repo-view '{"nameWithOwner":"acme/app","visibility":"PRIVATE","defaultBranchRef":{"name":"main"}}'
  run "$BIN/ccm-harness" evidence ENG-43 "$(git rev-parse HEAD)" "$T/a.png"
  check "$RC,$(jqval .status)" "1,failed"
}

harness_evidence_temp_index_removed_on_every_path() {
  need_compose || return 0
  harness_file
  evidence_setup
  fx repo-view '{"nameWithOwner":"acme/app","visibility":"PRIVATE","defaultBranchRef":{"name":"main"}}'
  local head tmp
  head=$(git rev-parse HEAD)
  tmp=$(mktemp -d)
  TMPDIR=$tmp run "$BIN/ccm-harness" evidence ENG-44 "$head" "$T/a.png" "$T/missing.png"
  check "$RC,$(jqval .status)" "1,failed"
  check "$(find "$tmp" -mindepth 1 | wc -l | tr -d ' ')" "0"
  TMPDIR=$tmp run "$BIN/ccm-harness" evidence ENG-44 "$head" "$T/a.png"
  check "$RC,$(jqval .status)" "0,pushed"
  check "$(find "$tmp" -mindepth 1 | wc -l | tr -d ' ')" "0"
  rm -rf "$tmp"
}

harness_evidence_png_name_with_spaces() {
  need_compose || return 0
  harness_file
  evidence_setup
  fx repo-view '{"nameWithOwner":"acme/app","visibility":"PRIVATE","defaultBranchRef":{"name":"main"}}'
  local head
  head=$(git rev-parse HEAD)
  printf 'png-3' >"$T/my shot.png"
  run "$BIN/ccm-harness" evidence ENG-45 "$head" "$T/my shot.png"
  check "$RC,$(jqval .status)" "0,pushed"
  check "$(git -C "$T/remote.git" ls-tree -r --name-only refs/heads/ccmagic-evidence/ENG-45)" "$head/my shot.png"
  check "$(jqval '.urls[0].url')" "https://github.com/acme/app/blob/$(jqval .commit)/$head/my%20shot.png?raw=true"
}

harness_evidence_rejects_invalid_ref_name() {
  need_compose || return 0
  harness_file
  evidence_setup
  fx repo-view '{"nameWithOwner":"acme/app","visibility":"PRIVATE","defaultBranchRef":{"name":"main"}}'
  local head t
  head=$(git rev-parse HEAD)
  for t in "ENG 46" "ENG..46" 'ENG~46'; do
    run "$BIN/ccm-harness" evidence "$t" "$head" "$T/a.png"
    check "$RC,$(jqval .status),$(jqval .error | grep -c 'not a valid git ref')" "1,failed,1"
  done
  check "$(git -C "$T/remote.git" for-each-ref | wc -l | tr -d ' ')" "0"
}

harness_evidence_rejects_bad_head_sha() {
  need_compose || return 0
  harness_file
  evidence_setup
  fx repo-view '{"nameWithOwner":"acme/app","visibility":"PRIVATE","defaultBranchRef":{"name":"main"}}'
  local h
  for h in "abc/def" "a b" "abc123"; do
    run "$BIN/ccm-harness" evidence ENG-47 "$h" "$T/a.png"
    check "$RC,$(jqval .status),$(jqval .error)" "1,failed,HEAD_SHA must be a full commit SHA"
  done
  check "$(git -C "$T/remote.git" for-each-ref | wc -l | tr -d ' ')" "0"
}

harness_docker_env_passes_proxy_not_secrets() {
  local bin=$T/fakebin
  mkdir -p "$bin"
  printf '#!/bin/sh\nenv >>"%s/docker-env.txt"\nexit 0\n' "$T" >"$bin/docker"
  chmod +x "$bin/docker"
  PATH="$bin:$PATH" HTTPS_PROXY=http://proxy.example:3128 SSL_CERT_FILE=/x.pem GH_TOKEN=secret \
    run "$BIN/ccm-harness" sweep 0
  check "$RC" "0"
  check "$(sort -u "$T/docker-env.txt" | grep -cx 'HTTPS_PROXY=http://proxy.example:3128')" "1"
  check "$(sort -u "$T/docker-env.txt" | grep -cx 'SSL_CERT_FILE=/x.pem')" "1"
  check "$(grep -c 'GH_TOKEN' "$T/docker-env.txt" || true)" "0"
}

# ---- ccm-ext (docs/extensions.md) ------------------------------------------

EXT_SAMPLE=$ROOT/tests/stubs/ext-sample

ext_list_none_named_none_registered() {
  CCM_EXTENSIONS='' run "$BIN/ccm-ext" list
  check "$RC,$(jqc .)" '0,{"required":[],"active":[],"inactive":[],"missing":[],"errors":[]}'
}

ext_registered_but_not_named_is_inactive() {
  CCM_EXTENSIONS=$EXT_SAMPLE run "$BIN/ccm-ext" list
  check "$RC,$(jqval '.active | length'),$(jqval '.inactive[0]')" "0,0,sample"
  CCM_EXTENSIONS=$EXT_SAMPLE run "$BIN/ccm-ext" run check before-work
  check "$RC,$(jqval '.results | length'),$(jqval .pass)" "0,0,true"
}

ext_named_and_registered_is_active() {
  config 'extensions: [sample]'
  CCM_EXTENSIONS=/nowhere:$EXT_SAMPLE run "$BIN/ccm-ext" list
  check "$RC,$(jqval '.active[0].name'),$(jqval '.active[0].addenda["work-ticket"]')" "3,sample,$EXT_SAMPLE/addenda/work-ticket.md"
  check "$(jqval '.errors[0].error')" "the registered directory does not exist"
  CCM_EXTENSIONS=$EXT_SAMPLE run "$BIN/ccm-ext" list
  check "$RC,$(jqval '.active[0].handshake_keys[0]'),$(jqval '.active[0].record_keys[0]')" "0,sample_key,sample"
}

ext_config_forms() {
  local form
  for form in 'extensions: sample' 'extensions: "sample"' 'extensions: [sample, sample]' 'extensions: [ sample ]'; do
    config "$form"
    CCM_EXTENSIONS=$EXT_SAMPLE run "$BIN/ccm-ext" list
    check "$(jqc .required),$(jqval '.active | length')" '["sample"],1'
  done
}

ext_missing_required_fails_closed() {
  config 'extensions: [sample, other]'
  CCM_EXTENSIONS=$EXT_SAMPLE run "$BIN/ccm-ext" list
  check "$RC,$(jqc .missing)" '3,["other"]'
  CCM_EXTENSIONS=$EXT_SAMPLE run "$BIN/ccm-ext" run check before-work
  check "$RC,$(jqval '.results[1].extension'),$(jqval '.results[1].status'),$(jqval '.results[1].detail')" \
    "3,other,error,required by the config and not installed"
}

ext_named_from_base_branch_wins() {
  config 'extensions: [sample]'
  git add -A && git -c user.email=t@t -c user.name=t commit -qm cfg
  git update-ref refs/remotes/origin/main HEAD
  git switch -qc feature/ENG-1-x
  config 'extensions: []'
  CCM_EXTENSIONS=$EXT_SAMPLE CCM_CONFIG_BASE_REF=origin/main run "$BIN/ccm-ext" list
  check "$(jqc .required)" '["sample"]'
}

ext_run_passes_args_stdin_and_env() {
  config 'extensions: [sample]'
  CCM_EXTENSIONS=$EXT_SAMPLE run "$BIN/ccm-ext" run env a 'b c'
  check "$RC,$(jqval '.results[0].output.args'),$(jqval '.results[0].output.ccm_root'),$(jqval '.results[0].output.ext_root')" \
    "0,a b c,$ROOT,$EXT_SAMPLE"
  OUT=$(printf 'text\nSAMPLE-BLOCK\n' | CCM_EXTENSIONS=$EXT_SAMPLE "$BIN/ccm-ext" run --stdin classify)
  check "$(jqc '.results[0].output')" '{"grounding":{"sample":{"kind":"block"}}}'
  OUT=$(printf 'plain ticket\n' | CCM_EXTENSIONS=$EXT_SAMPLE "$BIN/ccm-ext" run --stdin classify)
  check "$(jqc '.results[0].output')" '{}'
}

ext_run_check_failure_and_handler_errors() {
  config 'extensions: [sample]'
  CCM_EXTENSIONS=$EXT_SAMPLE SAMPLE_CHECK_FAIL='tasks.md changed' run "$BIN/ccm-ext" run check pre-push
  check "$RC,$(jqval .pass),$(jqval '.results[0].output.rule')" "1,false,sample-pre-push"
  CCM_EXTENSIONS=$EXT_SAMPLE run "$BIN/ccm-ext" run nothing-here
  check "$RC,$(jqval '.results[0].status')" "0,skipped"
  CCM_EXTENSIONS=$EXT_SAMPLE run "$BIN/ccm-ext" run crash
  check "$RC,$(jqval '.results[0].status'),$(jqval '.results[0].detail')" "3,error,handler exited 5: boom"
  run "$BIN/ccm-ext" run 'Bad Point'
  check "$RC" "4"
}

ext_manifest_errors() {
  local bad=$T/bad
  mkdir -p "$bad"
  config 'extensions: [sample]'
  echo '{"name":"sample","api":2,"handlers":"x"}' >"$bad/extension.json"
  CCM_EXTENSIONS=$bad run "$BIN/ccm-ext" list
  check "$RC,$(jqval '.errors[0].error'),$(jqc .missing)" '3,extension.json has api 2; this ccmagic reads api 1,["sample"]'
  echo 'not json' >"$bad/extension.json"
  CCM_EXTENSIONS=$bad run "$BIN/ccm-ext" list
  check "$(jqval '.errors[0].error')" "extension.json is not valid JSON"
  rm "$bad/extension.json"
  CCM_EXTENSIONS=$bad run "$BIN/ccm-ext" list
  check "$(jqval '.errors[0].error')" "no extension.json"
}

ext_rejects_paths_outside_the_root_and_duplicate_names() {
  local bad=$T/bad twin=$T/twin
  mkdir -p "$bad" "$twin"
  config 'extensions: [sample]'
  echo '{"name":"sample","api":1,"handlers":"../../bin/x"}' >"$bad/extension.json"
  CCM_EXTENSIONS=$bad run "$BIN/ccm-ext" list
  check "$RC,$(jqval '.errors[0].error')" "3,extension.json names a path outside the plugin root"
  echo '{"name":"sample","api":1,"handlers":"bin/x","addenda":{"work-ticket":"/etc/passwd"}}' >"$bad/extension.json"
  CCM_EXTENSIONS=$bad run "$BIN/ccm-ext" list
  check "$(jqval '.errors[0].error')" "extension.json names a path outside the plugin root"
  cp -R "$EXT_SAMPLE/." "$twin/"
  CCM_EXTENSIONS=$EXT_SAMPLE:$twin run "$BIN/ccm-ext" list
  check "$RC,$(jqc .missing),$(jqval '.errors | length'),$(jqval '.errors[0].error')" \
    '3,["sample"],2,another registered root also claims this name'
  chmod -x "$twin/bin/sample-ext"
  CCM_EXTENSIONS=$twin run "$BIN/ccm-ext" run check x
  check "$RC,$(jqval '.results[0].detail')" "3,the handlers file is missing or not executable"
}

ext_context_lists_extensions() {
  config 'extensions: [sample]'
  CCM_EXTENSIONS=$EXT_SAMPLE run "$BIN/ccm-context" --offline
  check "$RC,$(jqval '.extensions.active[0].name'),$(jqval '.config.extensions')" "0,sample,[sample]"
  CCM_EXTENSIONS='' run "$BIN/ccm-context" --offline
  check "$RC,$(jqc .extensions.missing)" '0,["sample"]'
}

ext_handshake_accepts_declared_keys_only_when_active() {
  local msg=$'Done.\n\n```\nstatus: done\nreason: built it\nfollow_ups: []\nsample_key: 1\n```'
  CCM_EXTENSIONS=$EXT_SAMPLE run_stop_hook "$msg" ccmagic:auto-work
  check "$(blocked)" "block"
  config 'extensions: [sample]'
  CCM_EXTENSIONS=$EXT_SAMPLE run_stop_hook "$msg" ccmagic:auto-work
  check "$(blocked)" "allow"
  CCM_EXTENSIONS=$EXT_SAMPLE run_stop_hook "${msg/sample_key/other_key}" ccmagic:auto-work
  check "$(blocked)" "block"
}

ext_ci_policy_from_extension() {
  config 'extensions: [sample]'
  pr_open
  fx pr-checks '[{"name":"test","state":"SUCCESS","bucket":"pass"},{"name":"advice","state":"FAILURE","bucket":"fail"}]' 1
  fx check-runs '{"check_runs":[{"name":"test","app":{"slug":"github-actions"}},{"name":"advice","app":{"slug":"github-actions"}}]}'
  CCM_EXTENSIONS=$EXT_SAMPLE SAMPLE_CI_POLICY='{"required":[],"ignore":[{"name":"advice","app":"github-actions"}]}' \
    run "$BIN/ccm-ci-status" 7
  check "$(jqval .status),$(jqval '.advisory[0].name')" "green,advice"
  CCM_EXTENSIONS=$EXT_SAMPLE SAMPLE_CI_POLICY='{"error":"policy unreadable"}' run "$BIN/ccm-ci-status" 7
  check "$(jqval .status),$(jqval .policy_note)" "failed,ci.ignore not applied: policy unreadable"
}

ext_doctor_reports_extensions() {
  config 'extensions: [sample, other]'
  CCM_EXTENSIONS=$EXT_SAMPLE run "$BIN/ccm-doctor" --quick
  check "$RC" "1"
  check "$(grep '"area":"Extensions"' <<<"$OUT" | jq -r '.level + " " + .message' | sed "s|$EXT_SAMPLE|ROOT|")" \
    "OK sample: active (ROOT)
FAIL other: named in extensions and not installed; ticket skills refuse to run without it"
}

# ---- run -------------------------------------------------------------------

MIRRORS=$(mktemp -d)
trap 'rm -rf "$MIRRORS"' EXIT

for fn in $(declare -F | awk '{print $3}' | grep -E '^(context|ext|ci|merge_gate|guard|post|postreview|stop|threads|reply|validate|route|guide|doctor|extreview|skills|spec_block|scope|finish|baseline|propose|specpolish|specdelta|openspecver|harness|followup|acceptance|basesync)_'); do
  t "$fn" "$fn"
done

echo
echo "$PASS passed, $FAIL failed"
if [ "$FAIL" -gt 0 ]; then
  printf '  %s\n' "${FAILED[@]}"
  exit 1
fi
