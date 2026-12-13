#!/usr/bin/env bash
# Test harness for .github/scripts/open-sync-pr.py and the PR-recovery wiring in
# .github/workflows/sync-upstream.yml.
#
# Regression context: the first real "Open PR" step failed (run 47538519259)
# after the sync branch was pushed, and every later daily run then skipped
# green because the branch already existed -- so no PR ever appeared.
#
# Asserted here, with a stub `gh` on PATH (no network, no runner needed):
#   - every gh call passes `--repo <fork>` explicitly (GH_REPO is unset in the
#     test environment, so the script itself must do it) and `--head <branch>`
#   - branch exists + no PR  -> --check reports pr_exists=false and the default
#     mode creates the PR (recovery); clean/conflict state is derived from the
#     pushed branch when MERGE_CLEAN is empty. Fail-safe allowlist: ready ONLY
#     for exactly 'chore(sync): merge upstream <UPSTREAM_TAG> into fork'; the
#     conflict subject, unreadable tips and ANY other subject (arbitrary text,
#     other tag, extra text, empty tag) => --draft
#   - branch exists + PR (open | merged | closed) -> nothing is created
#   - PRs from other forks that reuse the branch name are ignored
#   - gh failures fail the run and surface gh's stderr as an ::error:: annotation
#   - refuses to run without GITHUB_REPOSITORY or when the target is the upstream repo
#   - the PR body is not indented (multi-line release notes must not break it)
#   - the workflow wires the recovery path and never auto-merges
#   - patch-file banner is FAIL-SAFE: only an explicit PATCH_TOUCHED=false says
#     "no overlap"; unknown/empty/garbage says "overlap check failed, assume touched"
#   - check-patch-overlap.sh runs against real throwaway git repos: base tag
#     missing from the checkout (the real-world false "no overlap") => unknown,
#     base fetched => true/false; any git failure never yields "no overlap"
#   - stacked sync PRs: older OPEN sync/upstream-* PRs are named in the new PR
#     body and commented on ("superseded by #N"); never closed/merged/edited;
#     newer, same-version, unparseable, cross-fork and non-sync PRs are ignored
#
# The mock directory is created in $HOME (not /tmp) because /tmp is noexec in
# some environments.
#
# Usage:  bash scripts/test-sync-pr.sh
# Exit code: 0 = all assertions passed; non-zero = at least one failure.
set -euo pipefail

PASS=0
FAIL=0
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPT="${REPO_ROOT}/.github/scripts/open-sync-pr.py"
WORKFLOW="${REPO_ROOT}/.github/workflows/sync-upstream.yml"

FORK="AndyBot-BennyG/donsetch"
UPSTREAM="dondai44423/donsetch"
BRANCH="sync/upstream-5.7.8"

MOCK_BASE="${HOME}/.sync-pr-test-$$"
mkdir -p "$MOCK_BASE"
trap 'rm -rf "$MOCK_BASE"' EXIT

# ---------------------------------------------------------------------------
# Stub gh. Behaviour is driven by env vars:
#   STUB_PR_LIST      JSON printed by `gh pr list`        (default: [])
#   STUB_OPEN_LIST    JSON printed by `gh pr list` WITHOUT --head (the open
#                     sync-PR listing used for supersede)  (default: [])
#   STUB_LIST_RC      exit code of `gh pr list`           (default: 0)
#   STUB_COMMENT_RC   exit code of `gh pr comment`        (default: 0)
#   STUB_CREATE_RC    exit code of `gh pr create`         (default: 0)
#   GH_LOG            file receiving one %q-quoted line per invocation
#   GH_BODY_FILE      file receiving the --body value of `gh pr create`
# Any subcommand other than `pr list` / `pr create` / `pr comment` exits 99
# (e.g. `pr merge`, `pr close`, `pr edit`).
# ---------------------------------------------------------------------------
STUB_DIR="${MOCK_BASE}/bin"
mkdir -p "$STUB_DIR"
cat > "${STUB_DIR}/gh" << 'STUB'
#!/usr/bin/env bash
printf '%q ' "$@" >> "$GH_LOG"; echo >> "$GH_LOG"
if [ "${1:-}" = "pr" ] && [ "${2:-}" = "list" ]; then
  if [ "${STUB_LIST_RC:-0}" -ne 0 ]; then
    echo "HTTP 403: Resource not accessible by personal access token" >&2
    exit "$STUB_LIST_RC"
  fi
  case " $* " in
    *" --head "*) echo "${STUB_PR_LIST:-[]}" ;;
    *)            echo "${STUB_OPEN_LIST:-[]}" ;;
  esac
  exit 0
fi
if [ "${1:-}" = "pr" ] && [ "${2:-}" = "comment" ]; then
  if [ "${STUB_COMMENT_RC:-0}" -ne 0 ]; then
    echo "HTTP 403: comment denied" >&2
    exit "$STUB_COMMENT_RC"
  fi
  prev=""
  for a in "$@"; do
    if [ "$prev" = "--body" ]; then printf 'PR %s: %s\n' "$3" "$a" >> "$GH_COMMENT_FILE"; fi
    prev="$a"
  done
  exit 0
fi
if [ "${1:-}" = "pr" ] && [ "${2:-}" = "create" ]; then
  if [ "${STUB_CREATE_RC:-0}" -ne 0 ]; then
    echo "GraphQL: Resource not accessible by personal access token (createPullRequest)" >&2
    exit "$STUB_CREATE_RC"
  fi
  prev=""
  for a in "$@"; do
    if [ "$prev" = "--body" ]; then printf '%s' "$a" > "$GH_BODY_FILE"; fi
    prev="$a"
  done
  echo "https://github.com/${FORK_FOR_STUB}/pull/42"
  exit 0
fi
echo "stub gh: unexpected subcommand: $*" >&2
exit 99
STUB
chmod 755 "${STUB_DIR}/gh"

# A throwaway git repo whose refs/remotes/origin/<branch> tip has a given subject.
make_git_repo() { # dir subject
  local dir="$1" subject="$2"
  rm -rf "$dir"; mkdir -p "$dir"
  (
    cd "$dir"
    git init -q .
    git -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m "$subject"
    git update-ref "refs/remotes/origin/${BRANCH}" HEAD
  )
}

# ---------------------------------------------------------------------------
# run_script CASE_NAME [--check] -- runs open-sync-pr.py with the stub gh.
# Env knobs (export before calling): STUB_*, MERGE_CLEAN, WORK_DIR, and
# EXTRA_UNSET=GITHUB_REPOSITORY to drop that variable.
# Sets: OUT (GITHUB_OUTPUT contents), LOG (gh calls), STDOUT, RC, BODY.
# ---------------------------------------------------------------------------
OUT=""; LOG=""; STDOUT=""; RC=0; BODY=""; COMMENTS=""
run_script() {
  local name="$1"; shift
  local d="${MOCK_BASE}/case-${name}"
  rm -rf "$d"; mkdir -p "$d"
  : > "$d/out"; : > "$d/log"
  RC=0
  STDOUT=$(
    cd "${WORK_DIR:-$d}"
    env -u GH_REPO -u GITHUB_REPOSITORY \
      PATH="${STUB_DIR}:${PATH}" \
      GITHUB_OUTPUT="$d/out" GH_LOG="$d/log" GH_BODY_FILE="$d/body" GH_COMMENT_FILE="$d/comments" \
      FORK_FOR_STUB="$FORK" \
      ${SET_REPO:+GITHUB_REPOSITORY="$SET_REPO"} \
      GH_TOKEN=dummy \
      SYNC_BRANCH="$BRANCH" UPSTREAM_TAG="${TEST_UPSTREAM_TAG-v5.7.8}" CURRENT_REF="v5.7.7" \
      MERGE_CLEAN="${MERGE_CLEAN-}" PATCH_TOUCHED="${TEST_PATCH_TOUCHED-false}" \
      PATCH_STAT="" COMMIT_RANGE="v5.7.7..v5.7.8" UPSTREAM_REPO="$UPSTREAM" \
      RELEASE_NOTES=$'## What changed\n- thing one\n- thing two' \
      python3 "$SCRIPT" "$@" 2>&1
  ) || RC=$?
  OUT=$(cat "$d/out"); LOG=$(cat "$d/log")
  BODY=""; [ -f "$d/body" ] && BODY=$(cat "$d/body")
  COMMENTS=""; [ -f "$d/comments" ] && COMMENTS=$(cat "$d/comments")
  return 0
}

reset_knobs() {
  unset STUB_PR_LIST STUB_OPEN_LIST STUB_LIST_RC STUB_COMMENT_RC STUB_CREATE_RC WORK_DIR TEST_UPSTREAM_TAG TEST_PATCH_TOUCHED
  export SET_REPO="$FORK"
  export MERGE_CLEAN="true"
}

# ---------------------------------------------------------------------------
# Assertion helpers
# ---------------------------------------------------------------------------
ok()   { echo "  PASS: $1"; PASS=$((PASS + 1)); }
bad()  { echo "  FAIL: $1"; shift; for l in "$@"; do echo "        $l"; done; FAIL=$((FAIL + 1)); }

assert_contains() { # desc haystack needle
  if grep -qF -- "$3" <<<"$2"; then ok "$1"; else bad "$1" "Expected to find: '$3'" "Actual:" "$2"; fi
}
assert_not_contains() {
  if grep -qF -- "$3" <<<"$2"; then bad "$1" "Did not expect: '$3'" "Actual:" "$2"; else ok "$1"; fi
}
assert_rc() { # desc expected
  if [ "$RC" -eq "$2" ]; then ok "$1"; else bad "$1" "Expected exit $2, got $RC" "$STDOUT"; fi
}
assert_rc_nonzero() {
  if [ "$RC" -ne 0 ]; then ok "$1"; else bad "$1" "Expected non-zero exit" "$STDOUT"; fi
}

# Every gh invocation must carry `--repo <fork>`.
assert_every_gh_call_has_repo() { # desc
  local missing
  missing=$(grep -vF -- "--repo ${FORK}" <<<"$LOG" | sed '/^$/d' || true)
  if [ -z "$LOG" ]; then bad "$1" "no gh calls were logged"
  elif [ -z "$missing" ]; then ok "$1"
  else bad "$1" "gh calls without '--repo ${FORK}':" "$missing"; fi
}
assert_no_upstream_repo_arg() {
  if grep -qF -- "--repo ${UPSTREAM}" <<<"$LOG"; then bad "$1" "gh was pointed at the upstream repo"; else ok "$1"; fi
}

echo "=== open-sync-pr.py / sync-upstream recovery tests ==="
echo ""

# ---------------------------------------------------------------------------
echo "-- 1. Fresh sync: no PR yet -> PR created against the FORK, explicitly --"
reset_knobs
run_script fresh
assert_rc                       "exit 0"                                      0
assert_every_gh_call_has_repo   "every gh call passes --repo ${FORK} (GH_REPO unset)"
assert_no_upstream_repo_arg     "never targets the upstream repo"
assert_contains "pr list queried by head branch, all states" "$LOG" "--head ${BRANCH} --state all"
assert_contains "pr create passes --head ${BRANCH}"          "$LOG" "pr create --repo ${FORK} --base master --head ${BRANCH}"
assert_not_contains "clean merge is not a draft"             "$LOG" "--draft"
assert_contains "pr_created=true"                            "$OUT" "pr_created=true"
assert_contains "pr_url output written"                      "$OUT" "pr_url=https://github.com/${FORK}/pull/42"
assert_contains "merge_clean=true output"                    "$OUT" "merge_clean=true"
echo ""

# ---------------------------------------------------------------------------
echo "-- 2. Recovery: branch on origin, NO PR -> --check says none, then PR is created --"
reset_knobs
run_script recover-check --check
assert_rc                       "--check exits 0"                              0
assert_contains "--check reports pr_exists=false"            "$OUT" "pr_exists=false"
assert_not_contains "--check never creates a PR"             "$LOG" "pr create"
assert_every_gh_call_has_repo   "--check passes --repo ${FORK}"
# Recovery create: MERGE_CLEAN empty (merge step was skipped this run).
export MERGE_CLEAN=""
make_git_repo "${MOCK_BASE}/git-clean" "chore(sync): merge upstream v5.7.8 into fork"
export WORK_DIR="${MOCK_BASE}/git-clean"
run_script recover-create
assert_rc                       "recovery create exits 0"                      0
assert_contains "recovery creates the PR"                    "$LOG" "pr create --repo ${FORK} --base master --head ${BRANCH}"
assert_not_contains "clean branch (derived) => ready PR"     "$LOG" "--draft"
assert_contains "merge_clean=true derived from branch"       "$OUT" "merge_clean=true"
assert_every_gh_call_has_repo   "recovery calls pass --repo ${FORK}"
make_git_repo "${MOCK_BASE}/git-conf" "chore(sync): CONFLICTS merging upstream v5.7.8 -- needs manual resolution"
export WORK_DIR="${MOCK_BASE}/git-conf"
run_script recover-conflict
assert_contains "conflict branch (derived) => draft PR"      "$LOG" "--draft"
assert_contains "merge_clean=false derived from branch"      "$OUT" "merge_clean=false"
assert_contains "conflict title used"                        "$LOG" "CONFLICTS"
export WORK_DIR="${MOCK_BASE}/case-no-git"; mkdir -p "$WORK_DIR"
run_script recover-unknown
assert_contains "unreadable branch state => draft (fail safe)" "$LOG" "--draft"

# Fail-safe: only the exact clean subject for THIS tag is ready. Everything
# else that is readable must still be a draft (unknown provenance).
assert_recovery_draft() { # case-name subject [upstream-tag-override]
  local name="$1" subject="$2"
  make_git_repo "${MOCK_BASE}/git-${name}" "$subject"
  export WORK_DIR="${MOCK_BASE}/git-${name}"
  if [ "$#" -ge 3 ]; then export TEST_UPSTREAM_TAG="$3"; else unset TEST_UPSTREAM_TAG; fi
  run_script "recover-${name}"
  assert_rc                 "[${name}] recovery exits 0"                  0
  assert_contains           "[${name}] readable non-clean subject => draft" "$LOG" "--draft"
  assert_contains           "[${name}] merge_clean=false derived"         "$OUT" "merge_clean=false"
  assert_contains           "[${name}] still opens a PR (not skipped)"    "$LOG" "pr create --repo ${FORK}"
}
assert_recovery_draft arbitrary    "manual sync branch; provenance unknown"
assert_recovery_draft other-tag    "chore(sync): merge upstream v5.7.7 into fork"
assert_recovery_draft clean-suffix "chore(sync): merge upstream v5.7.8 into fork (hand edited)"
assert_recovery_draft clean-prefix "Revert chore(sync): merge upstream v5.7.8 into fork"
assert_recovery_draft tag-prefix   "chore(sync): merge upstream v5.7.8.1 into fork"
assert_recovery_draft case-differs "Chore(sync): merge upstream v5.7.8 into fork"
assert_recovery_draft empty-tag    "chore(sync): merge upstream  into fork" ""
assert_recovery_draft conflict-other-tag "chore(sync): CONFLICTS merging upstream v5.7.7 -- needs manual resolution"
# Positive control: the exact clean subject for a non-default tag is ready.
make_git_repo "${MOCK_BASE}/git-clean-9" "chore(sync): merge upstream v5.7.9 into fork"
export WORK_DIR="${MOCK_BASE}/git-clean-9" TEST_UPSTREAM_TAG="v5.7.9"
run_script recover-clean-9
assert_not_contains "exact clean subject for the actual tag => ready"   "$LOG" "--draft"
assert_contains     "merge_clean=true for the exact tag-bound subject"  "$OUT" "merge_clean=true"
unset TEST_UPSTREAM_TAG
echo ""

# ---------------------------------------------------------------------------
echo "-- 3. Branch on origin WITH a PR (open / merged / closed) -> nothing created --"
for state in OPEN MERGED CLOSED; do
  reset_knobs
  export STUB_PR_LIST="[{\"number\":7,\"url\":\"https://github.com/${FORK}/pull/7\",\"state\":\"${state}\",\"isCrossRepository\":false}]"
  run_script "has-pr-check-${state}" --check
  assert_contains     "--check: pr_exists=true (${state})"      "$OUT" "pr_exists=true"
  assert_contains     "--check: pr_state=${state}"              "$OUT" "pr_state=${state}"
  assert_contains     "--check: pr_url reported (${state})"     "$OUT" "pr_url=https://github.com/${FORK}/pull/7"
  run_script "has-pr-create-${state}"
  assert_rc           "default mode exits 0 (${state})"          0
  assert_not_contains "no duplicate PR created (${state})"      "$LOG" "pr create"
  assert_contains     "pr_created=false (${state})"             "$OUT" "pr_created=false"
done
echo ""

# ---------------------------------------------------------------------------
echo "-- 4. PR from a different fork reusing the branch name is ignored --"
reset_knobs
export STUB_PR_LIST="[{\"number\":9,\"url\":\"https://github.com/${FORK}/pull/9\",\"state\":\"OPEN\",\"isCrossRepository\":true}]"
run_script cross-repo --check
assert_contains "cross-repo PR does not count as existing"   "$OUT" "pr_exists=false"
echo ""

# ---------------------------------------------------------------------------
echo "-- 5. gh failures are loud, with gh's real stderr in an annotation --"
reset_knobs
export STUB_LIST_RC=1
run_script list-fails --check
assert_rc_nonzero   "--check fails when gh pr list fails"
assert_contains     "annotation carries gh stderr"           "$STDOUT" "::error::"
assert_contains     "stderr text surfaced"                   "$STDOUT" "Resource not accessible by personal access token"
assert_not_contains "no pr_exists output written on failure"  "$OUT" "pr_exists"
run_script list-fails-create
assert_rc_nonzero   "default mode fails when gh pr list fails"
assert_not_contains "no PR created when existence unknown"   "$LOG" "pr create"
reset_knobs
export STUB_CREATE_RC=1
run_script create-fails
assert_rc_nonzero   "fails when gh pr create fails"
assert_contains     "create stderr surfaced in annotation"   "$STDOUT" "::error::"
assert_contains     "createPullRequest error text visible"   "$STDOUT" "createPullRequest"
echo ""

# ---------------------------------------------------------------------------
echo "-- 6. Target-repo guards --"
reset_knobs
export SET_REPO=""
run_script no-repo
assert_rc_nonzero   "refuses to run without GITHUB_REPOSITORY"
assert_contains     "explains the missing repo"              "$STDOUT" "GITHUB_REPOSITORY is not set"
assert_not_contains "no gh call made without a repo"         "$LOG" "pr"
export SET_REPO="$UPSTREAM"
run_script upstream-target
assert_rc_nonzero   "refuses to open a PR on the upstream repo"
assert_not_contains "no gh call made against upstream"       "$LOG" "pr"
echo ""

# ---------------------------------------------------------------------------
echo "-- 7. PR body is not indented (multi-line notes must not break dedent) --"
reset_knobs
run_script body
first_line=$(head -n1 <<<"$BODY")
if [ "$first_line" = "## Upstream sync: v5.7.7 -> v5.7.8" ]; then ok "body starts at column 0"; else bad "body starts at column 0" "first line: '$first_line'"; fi
if grep -qE '^ +(##|This PR|\*\*Never|---|- \[ \])' <<<"$BODY"; then bad "no template line is indented" "$BODY"; else ok "no template line is indented"; fi
assert_contains "release notes included"                     "$BODY" "- thing two"
assert_contains "never-auto-merge statement kept"            "$BODY" "Never auto-merged."
echo ""

# ---------------------------------------------------------------------------
echo "-- 8. Never auto-merges --"
reset_knobs
run_script nomerge
if grep -qE '^pr (merge|ready)|--auto' <<<"$LOG"; then bad "no gh merge / auto-merge calls" "$LOG"; else ok "no gh merge / auto-merge calls"; fi
if grep -hE 'gh pr merge|enable-auto-merge|gh .*--auto|--admin' "$SCRIPT" "$WORKFLOW" | grep -vF 'no `gh pr merge`' | grep -q .; then
  bad "script/workflow contain no merge commands"
else
  ok "script/workflow contain no merge commands"
fi
echo ""

# ---------------------------------------------------------------------------
echo "-- 9. Workflow wiring (static checks; actionlint is run separately) --"
# Extract a step block ("- name: X" up to the next "- name:").
step_block() { awk -v n="$1" '
  /^      - name: / { p = ($0 == "      - name: " n) }
  p { print }' "$WORKFLOW"; }

check_block=$(step_block "Check for existing sync PR")
open_block=$(step_block "Open PR")
merge_block=$(step_block "Create sync branch and merge")
push_block=$(step_block "Push sync branch")
conf_block=$(step_block "Fail loudly on conflicts")

assert_contains     "recovery step exists and runs --check"        "$check_block" "open-sync-pr.py --check"
assert_contains     "recovery step only when the branch exists"     "$check_block" "branch_exists == 'true'"
assert_contains     "recovery step uses the PAT"                    "$check_block" "secrets.SYNC_PAT"
assert_contains     "recovery step pins GH_REPO to the fork"        "$check_block" "GH_REPO: \${{ github.repository }}"
assert_contains     "Open PR runs when the branch has no PR"        "$open_block"  "steps.pr_check.outputs.pr_exists != 'true'"
assert_contains     "Open PR step pins GH_REPO to the fork"         "$open_block"  "GH_REPO: \${{ github.repository }}"
assert_contains     "merge step still skipped if branch exists"     "$merge_block" "branch_exists != 'true'"
assert_contains     "push step still skipped if branch exists"      "$push_block"  "branch_exists != 'true'"
assert_contains     "conflict failure keyed on the opened PR"       "$conf_block"  "steps.open_pr.outputs.pr_created == 'true'"
# The classifier's expected clean subject must match what the workflow commits.
assert_contains     "workflow clean-merge subject matches the classifier" "$merge_block" 'git commit -m "chore(sync): merge upstream ${TAG} into fork"'
assert_contains     "workflow conflict subject keeps the CONFLICTS marker" "$merge_block" 'git commit -m "chore(sync): CONFLICTS merging upstream ${TAG} -- needs manual resolution"'
assert_not_contains "old silent skip message is gone"               "$(cat "$WORKFLOW")" "already exists on remote -- skipping"
echo ""

# ---------------------------------------------------------------------------
echo "-- 10. Patch-file banner is fail-safe (only an explicit 'false' = no overlap) --"
reset_knobs
export TEST_PATCH_TOUCHED="false"
run_script banner-false
assert_contains     "false   => 'no overlap' banner"            "$BODY" "Patch-file status: no overlap"
export TEST_PATCH_TOUCHED="true"
run_script banner-true
assert_contains     "true    => alert banner"                    "$BODY" "Patch-file alert: upstream touched our patched files"
assert_not_contains "true    => not 'no overlap'"                "$BODY" "no overlap"
for v in unknown "" garbage TRUE-ish; do
  export TEST_PATCH_TOUCHED="$v"
  run_script "banner-unknown-${v:-empty}"
  assert_rc           "[PATCH_TOUCHED='${v}'] exits 0"                 0
  assert_contains     "[PATCH_TOUCHED='${v}'] says check failed, assume touched" "$BODY" "overlap check failed, assume touched"
  assert_not_contains "[PATCH_TOUCHED='${v}'] never says 'no overlap'"  "$BODY" "no overlap"
  assert_not_contains "[PATCH_TOUCHED='${v}'] no white_check_mark"       "$BODY" "white_check_mark"
done
# PATCH_TOUCHED entirely unset (env var missing) must be fail-safe too.
reset_knobs
d="${MOCK_BASE}/case-banner-unset"; rm -rf "$d"; mkdir -p "$d"; : > "$d/out"; : > "$d/log"
env -u GH_REPO -u GITHUB_REPOSITORY -u PATCH_TOUCHED PATH="${STUB_DIR}:${PATH}" GITHUB_OUTPUT="$d/out" GH_LOG="$d/log" \
  GH_BODY_FILE="$d/body" GH_COMMENT_FILE="$d/comments" FORK_FOR_STUB="$FORK" GITHUB_REPOSITORY="$FORK" GH_TOKEN=dummy \
  SYNC_BRANCH="$BRANCH" UPSTREAM_TAG=v5.7.8 CURRENT_REF=v5.7.7 MERGE_CLEAN=true UPSTREAM_REPO="$UPSTREAM" \
  COMMIT_RANGE=v5.7.7..v5.7.8 python3 "$SCRIPT" >/dev/null 2>&1 || true
assert_contains     "PATCH_TOUCHED unset => check failed, assume touched" "$(cat "$d/body" 2>/dev/null)" "overlap check failed, assume touched"
assert_not_contains "PATCH_TOUCHED unset => never 'no overlap'"           "$(cat "$d/body" 2>/dev/null)" "no overlap"
echo ""

# ---------------------------------------------------------------------------
echo "-- 11. check-patch-overlap.sh against real git repos --"
OVERLAP="${REPO_ROOT}/.github/scripts/check-patch-overlap.sh"
G="git -c user.name=t -c user.email=t@example.com"
UP="${MOCK_BASE}/overlap-upstream"; rm -rf "$UP"; mkdir -p "$UP"
(
  cd "$UP"
  git init -q .
  mkdir -p src/mcp/server
  echo a > src/spec.rs; echo a > src/mcp/server/fetch_tool.rs; echo a > other.rs
  git add -A; $G commit -q -m base;                        git tag v1.0.0
  echo b > other.rs; git add -A; $G commit -q -m other;    git tag v1.0.1     # patch files untouched
  echo b > src/mcp/server/fetch_tool.rs; git add -A; $G commit -q -m touch; git tag v1.0.2   # fetch_tool.rs touched
)
# A "fork checkout": has NEITHER upstream tag, like the Actions checkout (fork tags stop at v4.10.2).
FORKCO="${MOCK_BASE}/overlap-fork"; rm -rf "$FORKCO"; git clone -q --no-tags "$UP" "$FORKCO" 2>/dev/null
( cd "$FORKCO" && git remote add upstream "$UP" )
run_overlap() { # base tag -> sets OV_OUT (GITHUB_OUTPUT), OV_STD, OV_RC
  local f="${MOCK_BASE}/ov-out"; : > "$f"; OV_RC=0
  OV_STD=$(cd "$FORKCO" && GITHUB_OUTPUT="$f" bash "$OVERLAP" "$@" 2>&1) || OV_RC=$?
  OV_OUT=$(cat "$f")
}
# (a) The real-world bug: only the target tag is fetched, BASE is missing.
( cd "$FORKCO" && git fetch -q upstream refs/tags/v1.0.1:refs/tags/v1.0.1 --no-tags )
run_overlap v1.0.0 v1.0.1
assert_contains     "base tag missing => touched=unknown"             "$OV_OUT" "touched=unknown"
assert_contains     "base tag missing => 'assume touched' text"       "$OV_OUT" "overlap check failed, assume touched"
assert_not_contains "base tag missing => never 'No changes'"          "$OV_OUT" "No changes"
assert_not_contains "base tag missing => never touched=false"         "$OV_OUT" "touched=false"
assert_rc_zero_ov() { if [ "$OV_RC" -eq 0 ]; then ok "$1"; else bad "$1" "exit $OV_RC" "$OV_STD"; fi; }
assert_rc_zero_ov   "base tag missing => exits 0 (sync is not aborted)"
assert_contains     "base tag missing => ::warning:: annotation"      "$OV_STD" "::warning::"
# (b) Both tags present, patch files untouched => genuinely no overlap.
( cd "$FORKCO" && git fetch -q upstream refs/tags/v1.0.0:refs/tags/v1.0.0 --no-tags )
run_overlap v1.0.0 v1.0.1
assert_contains     "both tags, untouched => touched=false"           "$OV_OUT" "touched=false"
assert_contains     "both tags, untouched => 'No changes' note"       "$OV_OUT" "No changes to src/spec.rs"
# (c) Both tags present, fetch_tool.rs touched => true + stat.
( cd "$FORKCO" && git fetch -q upstream refs/tags/v1.0.2:refs/tags/v1.0.2 --no-tags )
run_overlap v1.0.0 v1.0.2
assert_contains     "touched => touched=true"                         "$OV_OUT" "touched=true"
assert_contains     "touched => stat names fetch_tool.rs"             "$OV_OUT" "src/mcp/server/fetch_tool.rs"
assert_not_contains "touched => not 'No changes'"                     "$OV_OUT" "No changes"
# (d) --stat before `--`: no 'ambiguous argument'/pathspec noise, and stat summary present.
assert_contains     "stat summary line present"                       "$OV_OUT" "1 file changed"
# (e) Garbage / empty / non-existent refs are never "no overlap".
run_overlap v1.0.0 v9.9.9
assert_contains     "unknown target tag => touched=unknown"           "$OV_OUT" "touched=unknown"
run_overlap "" v1.0.2
if [ "$OV_RC" -eq 2 ]; then ok "empty BASE => usage error (exit 2), not 'no overlap'"; else bad "empty BASE => usage error" "exit $OV_RC" "$OV_STD"; fi
# (f) git itself failing (not a repository) is never "no overlap".
NOGIT="${MOCK_BASE}/overlap-nogit"; mkdir -p "$NOGIT"; : > "${MOCK_BASE}/ov-out"
OV_STD=$(cd "$NOGIT" && GIT_DIR="${NOGIT}/nonexistent" GITHUB_OUTPUT="${MOCK_BASE}/ov-out" bash "$OVERLAP" v1.0.0 v1.0.1 2>&1) || true
assert_contains     "git failure => touched=unknown"                  "$(cat "${MOCK_BASE}/ov-out")" "touched=unknown"
assert_not_contains "git failure => never touched=false"              "$(cat "${MOCK_BASE}/ov-out")" "touched=false"
# (g) Regression guard: the OLD command (stderr hidden, || true) reports silence for the missing-BASE case.
( cd "$FORKCO" && git tag -d v1.0.0 >/dev/null )
OLD=$(cd "$FORKCO" && git diff refs/tags/v1.0.0..refs/tags/v1.0.1 -- src/spec.rs src/mcp/server/fetch_tool.rs --stat 2>/dev/null || true)
if [ -z "$OLD" ]; then ok "documented the old bug: missing BASE made the old command print nothing (= false 'no overlap')"; else bad "old-bug reproduction" "$OLD"; fi
echo ""

# ---------------------------------------------------------------------------
echo "-- 12. Workflow wiring for the overlap check (static) --"
fetch_block=$(step_block "Fetch upstream tag")
overlap_block=$(step_block "Check patch-file overlap")
assert_contains     "fetch step also fetches the BASE tag"          "$fetch_block" 'git fetch upstream "refs/tags/${BASE}:refs/tags/${BASE}" --no-tags'
assert_contains     "overlap step calls check-patch-overlap.sh"     "$overlap_block" "check-patch-overlap.sh"
assert_not_contains "overlap step no longer hides stderr"           "$overlap_block" "2>/dev/null"
assert_not_contains "overlap step no longer swallows errors"        "$overlap_block" "|| true"
assert_not_contains "no '-- ... --stat' (stat after pathspec)"       "$(cat "$WORKFLOW" "$OVERLAP")" "fetch_tool.rs --stat"
assert_contains     "check script puts --stat before --"            "$(cat "$OVERLAP")" 'git diff --stat=200 "refs/tags/${BASE}" "refs/tags/${TAG}" --'
echo ""

# ---------------------------------------------------------------------------
echo "-- 13. Stacked sync PRs: new PR supersedes older OPEN sync PRs (comment, never close) --"
open_list() { # JSON list of open PRs: "num:head[:cross]" ...
  local out="[" sep="" spec num head cross
  for spec in "$@"; do
    IFS=: read -r num head cross <<<"$spec"
    out+="${sep}{\"number\":${num},\"url\":\"https://github.com/${FORK}/pull/${num}\",\"headRefName\":\"${head}\",\"isCrossRepository\":${cross:-false}}"
    sep=","
  done
  echo "${out}]"
}
reset_knobs
export TEST_UPSTREAM_TAG="v5.7.13"
STUB_OPEN_LIST=$(open_list "10:sync/upstream-5.7.10" "11:sync/upstream-5.7.11"); export STUB_OPEN_LIST
run_script supersede
assert_rc           "creating the PR still exits 0"                       0
assert_contains     "body says 'Supersedes #10, #11'"                      "$BODY" "### Supersedes #10, #11"
assert_contains     "body states nothing was closed automatically"        "$BODY" "Nothing was closed automatically"
assert_contains     "comment posted on #10"                                "$COMMENTS" "PR 10: Superseded by #42 (v5.7.13)"
assert_contains     "comment posted on #11"                                "$COMMENTS" "PR 11: Superseded by #42 (v5.7.13)"
assert_every_gh_call_has_repo "supersede gh calls pass --repo ${FORK}"
assert_contains     "open PRs listed with --state open"                    "$LOG" "--state open"
assert_contains     "superseded output lists the numbers"                  "$OUT" "superseded=10,11"
if grep -qE '^pr (close|merge|edit|ready|reopen)|--auto|--delete-branch' <<<"$LOG"; then bad "never closes/merges/edits older PRs" "$LOG"; else ok "never closes/merges/edits older PRs"; fi
if grep -qE '^ +(##|###|This PR|\*\*Never|---|- \[ \])' <<<"$BODY"; then bad "body still not indented with supersede section" "$BODY"; else ok "body still not indented with supersede section"; fi

# Ignored: newer, same-version (own branch), unparseable, non-sync, cross-fork PRs.
reset_knobs
export TEST_UPSTREAM_TAG="v5.7.13"
STUB_OPEN_LIST=$(open_list "20:sync/upstream-5.7.14" "21:sync/upstream-5.7.13" "22:sync/upstream-weird" "23:feature/x" "24:sync/upstream-5.7.9:true" "25:sync/upstream-5.7.12"); export STUB_OPEN_LIST
run_script supersede-filter
assert_contains     "older same-repo sync PR #25 is superseded"            "$BODY" "### Supersedes #25"
assert_not_contains "newer PR #20 is not listed"                           "$BODY" "#20"
assert_not_contains "own branch #21 is not listed"                         "$BODY" "#21"
assert_not_contains "unparseable #22 is not listed"                        "$BODY" "#22"
assert_not_contains "non-sync #23 is not listed"                           "$BODY" "#23"
assert_not_contains "cross-fork #24 is not listed"                         "$BODY" "#24"
assert_not_contains "no comment on newer PR #20"                           "$COMMENTS" "PR 20"
assert_not_contains "no comment on cross-fork #24"                         "$COMMENTS" "PR 24"
assert_contains     "comment on #25"                                       "$COMMENTS" "PR 25:"
# Numeric (not lexical) version ordering: 5.7.9 < 5.7.13.
reset_knobs
export TEST_UPSTREAM_TAG="v5.7.13"
STUB_OPEN_LIST=$(open_list "30:sync/upstream-5.7.9"); export STUB_OPEN_LIST
run_script supersede-numeric
assert_contains     "5.7.9 is older than 5.7.13 (numeric compare)"         "$BODY" "### Supersedes #30"
reset_knobs
export TEST_UPSTREAM_TAG="v5.7.9"
STUB_OPEN_LIST=$(open_list "31:sync/upstream-5.7.13"); export STUB_OPEN_LIST
run_script supersede-numeric-rev
assert_not_contains "5.7.13 is not older than 5.7.9"                       "$BODY" "Supersedes"

# No older open sync PRs => body unchanged, no comments.
reset_knobs
run_script supersede-none
assert_not_contains "no older PRs => no Supersedes section"                "$BODY" "Supersedes"
assert_not_contains "no older PRs => no comment calls"                     "$LOG" "pr comment"
assert_contains     "no older PRs => superseded output empty"              "$OUT" "superseded="

# A failing comment must not fail the run (the PR already exists).
reset_knobs
export TEST_UPSTREAM_TAG="v5.7.13"
STUB_OPEN_LIST=$(open_list "10:sync/upstream-5.7.10"); export STUB_OPEN_LIST
export STUB_COMMENT_RC=1
run_script supersede-comment-fails
assert_rc           "comment failure does not fail the run"                0
assert_contains     "comment failure is a ::warning::"                     "$STDOUT" "::warning::Could not comment on superseded PR #10"
assert_contains     "PR was still created"                                 "$OUT" "pr_created=true"
# A failing open-PR listing is loud and creates nothing.
reset_knobs
export TEST_UPSTREAM_TAG="v5.7.13"
export STUB_LIST_RC=1
run_script supersede-list-fails
assert_rc_nonzero   "list failure fails the run (never silently skip)"
assert_not_contains "no PR created when listing failed"                    "$LOG" "pr create"
# Existing-PR short circuit still comes first: no supersede work, no comments.
reset_knobs
export TEST_UPSTREAM_TAG="v5.7.13"
export STUB_PR_LIST="[{\"number\":7,\"url\":\"https://github.com/${FORK}/pull/7\",\"state\":\"CLOSED\",\"isCrossRepository\":false}]"
STUB_OPEN_LIST=$(open_list "10:sync/upstream-5.7.10"); export STUB_OPEN_LIST
run_script supersede-skipped-when-pr-exists
assert_not_contains "existing PR => no comments"                           "$LOG" "pr comment"
echo ""

# ---------------------------------------------------------------------------
echo "==="
echo "Results: $PASS passed, $FAIL failed"
echo "==="
[ "$FAIL" -eq 0 ]
