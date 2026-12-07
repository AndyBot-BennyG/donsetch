#!/usr/bin/env python3
"""
open-sync-pr.py  --  Open (or find) the reviewable upstream-sync PR via the GitHub CLI.

Called from .github/workflows/sync-upstream.yml.
All input comes from environment variables (passed by the workflow).

Modes:
  (default)  Open the PR for SYNC_BRANCH. Idempotent: if any PR (open, merged
             or closed) already has SYNC_BRANCH as its head, nothing is created.
             Writes pr_url, pr_created and merge_clean to GITHUB_OUTPUT.
  --check    Only look for an existing PR for SYNC_BRANCH; never creates one.
             Writes pr_exists, pr_state and pr_url to GITHUB_OUTPUT.

Every `gh` call passes `--repo <fork>` explicitly (GITHUB_REPOSITORY). The
workflow adds a git remote named `upstream` (the upstream project), and without
an explicit repo `gh` can resolve the base repository to the wrong remote or
refuse to pick one non-interactively. The script also refuses to run if the
resolved repo equals UPSTREAM_REPO. It never merges anything (no `gh pr merge`,
no auto-merge).

Environment variables consumed:
  GH_TOKEN       - GitHub token (for `gh` CLI auth)
  GITHUB_REPOSITORY - the fork, e.g. AndyBot-BennyG/donsetch (set by Actions)
  SYNC_BRANCH    - branch to open the PR from  (e.g. sync/upstream-4.11.0)
  UPSTREAM_TAG   - new upstream tag being synced to  (e.g. v4.11.0)
  CURRENT_REF    - the tag we were last synced to    (e.g. v4.10.2)
  MERGE_CLEAN    - 'true' if the merge was conflict-free, else 'false'. Empty
                   when the branch was pushed by an earlier run (recovery path);
                   then it is derived from the branch tip's commit subject:
                   ready ONLY if it is exactly
                   'chore(sync): merge upstream <UPSTREAM_TAG> into fork';
                   conflict, unreadable or any other subject -> draft.
  PATCH_TOUCHED  - 'true' if src/spec.rs or fetch_tool.rs were changed upstream
  PATCH_STAT     - `git diff --stat` output for the two patched files
  RELEASE_NOTES  - upstream release-notes body text (may be empty)
  COMMIT_RANGE   - e.g. v4.10.2..v4.11.0
  UPSTREAM_REPO  - e.g. dondai44423/donsetch
"""

import json
import os
import subprocess
import sys
import textwrap


def env(key: str, default: str = "") -> str:
    return os.environ.get(key, default).strip()


def annotate_error(message: str) -> None:
    """Emit a GitHub Actions error annotation (readable without log access)."""
    escaped = message.replace("%", "%25").replace("\r", "%0D").replace("\n", "%0A")
    print(f"::error::{escaped}")


def gh(*args: str) -> str:
    """Run gh; on failure surface the real stderr (log AND annotation) and exit 1."""
    cmd = ["gh", *args]
    result = subprocess.run(cmd, capture_output=True, text=True)
    if result.returncode != 0:
        stderr = result.stderr.strip()
        print(f"ERROR running: {' '.join(cmd[:4])} ... (exit {result.returncode})", file=sys.stderr)
        print(stderr, file=sys.stderr)
        annotate_error(f"`gh {' '.join(args[:2])}` failed (exit {result.returncode}): {stderr}")
        sys.exit(1)
    return result.stdout.strip()


def fork_repo() -> str:
    """The fork (where the PR must be opened). Fail closed if unknown/ambiguous."""
    repo = env("GITHUB_REPOSITORY") or env("GH_REPO")
    if not repo:
        annotate_error("GITHUB_REPOSITORY is not set; refusing to guess the target repository.")
        sys.exit(1)
    upstream = env("UPSTREAM_REPO")
    if upstream and repo.lower() == upstream.lower():
        annotate_error(f"Target repo {repo} is the upstream repo; refusing to open a PR there.")
        sys.exit(1)
    return repo


def find_existing_pr(repo: str, branch: str) -> dict | None:
    """Return the PR (any state) whose head is `branch` in `repo`, or None."""
    out = gh(
        "pr", "list",
        "--repo", repo,
        "--head", branch,
        "--state", "all",
        "--json", "number,url,state,isCrossRepository",
        "--limit", "20",
    )
    try:
        prs = json.loads(out or "[]")
    except json.JSONDecodeError:
        annotate_error(f"Could not parse `gh pr list` output: {out[:200]}")
        sys.exit(1)
    # Ignore PRs from forks that merely reuse the branch name.
    prs = [p for p in prs if not p.get("isCrossRepository")]
    if not prs:
        return None
    # Prefer an OPEN PR, then MERGED, then CLOSED.
    rank = {"OPEN": 0, "MERGED": 1, "CLOSED": 2}
    prs.sort(key=lambda p: rank.get(p.get("state", ""), 3))
    return prs[0]


def expected_clean_subject(upstream_tag: str) -> str:
    """The exact subject the workflow gives a CLEAN merge commit for this tag.

    Must stay identical to the `git commit -m` in the "Create sync branch and
    merge" step of sync-upstream.yml (asserted by scripts/test-sync-pr.sh).
    """
    return f"chore(sync): merge upstream {upstream_tag} into fork"


def branch_merge_is_clean(branch: str, upstream_tag: str) -> bool:
    """Recovery path: infer cleanliness from the pushed merge commit's subject.

    Allowlist, fail safe: ONLY a tip whose subject is exactly the clean subject
    for `upstream_tag` counts as clean. The known conflict subject, an
    unreadable tip, an empty tag, and any other subject (unknown provenance, a
    different tag, extra text) are all NOT clean, so the PR is opened as a
    draft for a human to look at.
    """
    if not upstream_tag:
        print("WARNING: UPSTREAM_TAG is empty; cannot validate branch tip; opening as draft.", file=sys.stderr)
        return False
    result = subprocess.run(
        ["git", "log", "-1", "--format=%s", f"refs/remotes/origin/{branch}"],
        capture_output=True, text=True,
    )
    if result.returncode != 0:
        print(f"WARNING: cannot read tip of origin/{branch}; opening as draft.", file=sys.stderr)
        return False
    subject = result.stdout.strip()
    expected = expected_clean_subject(upstream_tag)
    if subject != expected:
        print(
            f"WARNING: tip of origin/{branch} is {subject!r}, not the expected clean "
            f"merge subject {expected!r}; opening as draft.",
            file=sys.stderr,
        )
        return False
    return True


def write_output(key: str, value: str) -> None:
    github_output = os.environ.get("GITHUB_OUTPUT", "")
    if github_output:
        with open(github_output, "a") as f:
            f.write(f"{key}={value}\n")


def check_only(repo: str, sync_branch: str) -> None:
    pr = find_existing_pr(repo, sync_branch)
    if pr is None:
        print(f"No PR found with head {sync_branch} in {repo}.")
        write_output("pr_exists", "false")
        return
    print(f"Existing PR for {sync_branch}: {pr['url']} ({pr['state']})")
    write_output("pr_exists", "true")
    write_output("pr_state", pr["state"])
    write_output("pr_url", pr["url"])


def main() -> None:
    sync_branch = env("SYNC_BRANCH")
    if not sync_branch:
        annotate_error("SYNC_BRANCH is not set.")
        sys.exit(1)
    repo = fork_repo()

    if "--check" in sys.argv[1:]:
        check_only(repo, sync_branch)
        return

    # Idempotency: never open a second PR for a branch that already has one
    # (open, merged or closed). Re-checked here even if the workflow already
    # checked, so a manual PR opened in between cannot be duplicated.
    existing = find_existing_pr(repo, sync_branch)
    if existing is not None:
        print(f"PR already exists for {sync_branch}: {existing['url']} ({existing['state']}); not creating another.")
        write_output("pr_url", existing["url"])
        write_output("pr_created", "false")
        return

    upstream_tag = env("UPSTREAM_TAG")
    current_ref = env("CURRENT_REF")
    merge_clean_raw = env("MERGE_CLEAN").lower()
    if merge_clean_raw in ("true", "false"):
        merge_clean = merge_clean_raw == "true"
    else:
        merge_clean = branch_merge_is_clean(sync_branch, upstream_tag)
    patch_touched = env("PATCH_TOUCHED", "false").lower() == "true"
    patch_stat = env("PATCH_STAT")
    release_notes = env("RELEASE_NOTES", "No release notes available.")
    commit_range = env("COMMIT_RANGE")
    upstream_repo = env("UPSTREAM_REPO")

    # NOTE: each template is dedented BEFORE values are interpolated. Dedenting
    # an already-formatted f-string breaks as soon as a multi-line value (release
    # notes, diff stat) has a line at column 0: nothing is stripped and GitHub
    # renders the whole PR body as an indented code block.

    # ------------------------------------------------------------------ #
    # Patch-file section
    # ------------------------------------------------------------------ #
    if patch_touched:
        patch_section = textwrap.dedent("""\
            ### :warning: Patch-file alert: upstream touched our patched files

            The files carrying our raw HTML passthrough patch were modified between
            `{current_ref}` and `{upstream_tag}`. **Extra scrutiny required.**

            ```
            {patch_stat}
            ```

            Review the diff in `src/spec.rs` and `src/mcp/server/fetch_tool.rs`
            carefully to confirm our patch is intact and no semantic conflict was
            silently dropped.
        """).format(current_ref=current_ref, upstream_tag=upstream_tag, patch_stat=patch_stat)
    else:
        patch_section = textwrap.dedent("""\
            ### :white_check_mark: Patch-file status: no overlap

            Neither `src/spec.rs` nor `src/mcp/server/fetch_tool.rs` (the files
            carrying our raw HTML passthrough patch) were modified between
            `{current_ref}` and `{upstream_tag}`. Standard review is sufficient.
        """).format(current_ref=current_ref, upstream_tag=upstream_tag)

    # ------------------------------------------------------------------ #
    # Conflict section
    # ------------------------------------------------------------------ #
    if merge_clean:
        conflict_section = ""
        pr_title = f"chore(sync): merge upstream {upstream_tag}"
        draft_flag = []
    else:
        conflict_section = textwrap.dedent("""\
            ### :rotating_light: MERGE CONFLICTS -- manual resolution required

            This PR was opened as a **draft** because the automated merge produced
            conflicts. Conflict markers are committed to the branch so you can see
            exactly what needs resolving. **Do not merge until all conflict markers
            are removed.**

            Steps to resolve:
            1. `git fetch origin && git checkout {sync_branch}`
            2. Resolve each conflict marker manually.
            3. Run `cargo nextest run -E 'test(raw_passthrough)'` to verify our patch.
            4. Push the resolved branch and mark this PR ready for review.

        """).format(sync_branch=sync_branch)
        pr_title = f"chore(sync): CONFLICTS -- upstream {upstream_tag} needs manual resolution"
        draft_flag = ["--draft"]

    # ------------------------------------------------------------------ #
    # PR body
    # ------------------------------------------------------------------ #
    compare_url = f"https://github.com/{upstream_repo}/compare/{commit_range}"
    pr_body = textwrap.dedent("""\
        ## Upstream sync: {current_ref} -> {upstream_tag}

        This PR was opened automatically by the `sync-upstream` workflow.
        **Never auto-merged.** Review, resolve any conflicts, and merge manually.

        {conflict_section}
        {patch_section}
        ---

        ### Upstream release notes

        <details>
        <summary>{upstream_tag} release notes</summary>

        {release_notes}

        </details>

        **Commit range:** [`{commit_range}`]({compare_url})

        ---

        ### Review checklist

        - [ ] Conflict markers resolved (if any)
        - [ ] `src/spec.rs` raw-passthrough additions intact
        - [ ] `src/mcp/server/fetch_tool.rs` raw-passthrough additions intact
        - [ ] CI green (cargo nextest passes, clippy clean)
        - [ ] `cargo nextest run -E 'test(raw_passthrough)'` explicitly green

        ---

        *Automated by [sync-upstream.yml](.github/workflows/sync-upstream.yml)*
    """).format(
        current_ref=current_ref,
        upstream_tag=upstream_tag,
        conflict_section=conflict_section,
        patch_section=patch_section,
        release_notes=release_notes,
        commit_range=commit_range,
        compare_url=compare_url,
    )

    # ------------------------------------------------------------------ #
    # Open the PR (never merges; a human reviews and merges)
    # ------------------------------------------------------------------ #
    pr_url = gh(
        "pr", "create",
        "--repo", repo,
        "--base", "master",
        "--head", sync_branch,
        "--title", pr_title,
        "--body", pr_body,
        *draft_flag,
    )

    print(f"PR opened: {pr_url}")
    write_output("pr_url", pr_url)
    write_output("pr_created", "true")
    write_output("merge_clean", "true" if merge_clean else "false")


if __name__ == "__main__":
    main()
