#!/usr/bin/env bash
# check-patch-overlap.sh BASE TAG
#
# Did upstream touch our two patched files between the last-synced tag (BASE)
# and the tag being synced (TAG)?  Called from the "Check patch-file overlap"
# step of .github/workflows/sync-upstream.yml; tested by scripts/test-sync-pr.sh.
#
# Both tags must already exist as refs/tags/<tag> in the current checkout (the
# workflow fetches them from the upstream remote first).
#
# Output (stdout, and appended to $GITHUB_OUTPUT when that is set):
#   touched=true     the diff is non-empty            -> PR shows the alert banner
#   touched=false    the diff ran and is EMPTY        -> PR shows "no overlap"
#   touched=unknown  the check could not run          -> PR shows "check failed,
#                    assume touched" (same scrutiny as true)
#   stat=<text>      diff --stat for true; the reason for unknown; a one-line
#                    note for false
#
# FAIL-SAFE: "no overlap" is reported ONLY when git diff ran successfully and
# produced no output. A missing tag, a bad ref or any git error yields
# touched=unknown. (The old step ran `git diff ... 2>/dev/null || true`, so a
# BASE tag that was missing from the checkout was reported as "no overlap".)
#
# Exit code: 0 for all three outcomes (unknown is reported through the PR body,
# not by failing the sync); 2 only on a usage error.
set -uo pipefail

PATCH_FILES=(src/spec.rs src/mcp/server/fetch_tool.rs)

BASE="${1:-}"
TAG="${2:-}"
if [ -z "$BASE" ] || [ -z "$TAG" ]; then
  echo "usage: $0 BASE TAG" >&2
  exit 2
fi

emit() { # touched stat
  local touched="$1" stat="$2"
  echo "touched=${touched}"
  echo "${stat}"
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    {
      echo "touched=${touched}"
      printf 'stat<<EODIFF_PATCH_STAT\n%s\nEODIFF_PATCH_STAT\n' "$stat"
    } >> "$GITHUB_OUTPUT"
  fi
}

unknown() { # reason
  echo "::warning::Patch-file overlap check failed: $1"
  emit unknown "overlap check failed, assume touched: $1"
  exit 0
}

for t in "$BASE" "$TAG"; do
  if ! git rev-parse --verify --quiet "refs/tags/${t}^{commit}" >/dev/null; then
    unknown "tag ${t} is not present in this checkout (git fetch it from upstream first)"
  fi
done

ERR_FILE="$(mktemp)"
trap 'rm -f "$ERR_FILE"' EXIT

# --stat goes BEFORE `--`: after it, git treats it as a pathspec.
DIFF=$(git diff --stat=200 "refs/tags/${BASE}" "refs/tags/${TAG}" -- "${PATCH_FILES[@]}" 2>"$ERR_FILE")
RC=$?
if [ "$RC" -ne 0 ]; then
  unknown "git diff ${BASE}..${TAG} exited ${RC}: $(tr '\n' ' ' < "$ERR_FILE" | sed 's/ *$//')"
fi

if [ -n "$DIFF" ]; then
  emit true "$DIFF"
else
  emit false "No changes to ${PATCH_FILES[0]} or ${PATCH_FILES[1]} between ${BASE} and ${TAG}."
fi
