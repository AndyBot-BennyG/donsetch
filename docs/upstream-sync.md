# Upstream sync runbook

This document explains how the automated upstream sync works, how to review and
merge a sync PR, and what to do when something goes wrong. It is written for
Ben (the maintainer), who is the only person who merges these PRs.

---

## 1. What the automation does

The `.github/workflows/sync-upstream.yml` workflow watches for new release tags
on the upstream repo (`dondai44423/donsetch`) and opens a pull request against
our fork's `master` branch whenever a new tag is found. It never merges
anything. Every sync lands in a PR that a human reads and merges.

**Trigger schedule:** Daily at 06:30 UTC. Can also be triggered manually at any
time (see section 3).

**What happens on each run:**

1. The workflow reads the current checkpoint from `.upstream-sync-ref` (a
   single-line file on `master` tracking the last tag we merged).
2. It fetches the latest upstream release tag (or uses the pinned tag you
   provided on manual dispatch).
3. If the tags are equal, the run exits cleanly with no PR.
4. If the tags differ, it runs a **GitHub Compare API ancestry check** before
   doing anything else (see below).
5. Assuming the check passes, it creates a branch named
   `sync/upstream-<version>` (e.g. `sync/upstream-4.11.0`), merges the upstream
   tag into it, and opens a PR.

**The ancestry check (why it matters):** The workflow calls the GitHub Compare
API to verify that the candidate upstream tag is a *strict forward descendant*
of the current checkpoint. If the API returns anything other than `"ahead"` -
including `"behind"`, `"diverged"`, `"identical"`, or an API error - the run
exits without creating a branch or opening a PR. This is a fail-closed design:
it is impossible to accidentally roll the checkpoint backward by pinning an
out-of-order or older tag, and a transient API failure never causes a spurious
sync.

**Clean vs conflict PR outcomes:**

- **Clean merge:** The PR is opened in a normal, ready-for-review state. Title:
  `chore(sync): merge upstream <tag>`.
- **Merge conflicts:** The PR is opened as a **draft**. Conflict markers are
  committed to the branch so you can see exactly what needs resolving. Title:
  `chore(sync): CONFLICTS -- upstream <tag> needs manual resolution`. The
  workflow also exits with a non-zero status to make the failed run visible in
  the Actions tab.

**The automation never auto-merges.** Its job ends the moment the PR is open and
ready for review. Merging is always a manual human action.

**Idempotency and recovery:** If a branch named `sync/upstream-<tag>` already
exists on the remote (e.g. from a previous run), the workflow does not merge or
push again, but it also does **not** skip silently. The "Check for existing sync
PR" step looks for a PR whose head is that branch in any state (open, merged or
closed):

- **A PR exists** -> nothing more is done, and no duplicate is opened. The job
  summary shows the existing PR. (A closed-but-unmerged PR counts as existing;
  the workflow will not reopen something a human deliberately closed.)
- **No PR exists** (typically because an earlier run pushed the branch and then
  failed at "Open PR") -> the run opens the PR from the existing branch, using
  the same `.github/scripts/open-sync-pr.py`. Whether it is a draft is derived
  from the branch's tip commit subject and is **fail-safe**: it is ready only
  if the subject is exactly `chore(sync): merge upstream <tag> into fork` for
  this run's tag. The `CONFLICTS` subject, an unreadable tip, and any other
  subject (unknown provenance, a different tag) -> draft. If that PR is a conflict draft the run also
  ends red, as for a fresh conflict.

**Stacked sync PRs (several releases while one PR is unmerged):** the
checkpoint (`.upstream-sync-ref`) only advances when a sync PR is **merged**. So
while a sync PR sits open, each new upstream release opens one more PR from the
same checkpoint: `sync/upstream-5.7.10`, `-5.7.11`, `-5.7.13` ... Each one
contains the changes of the older ones (#10 is a strict subset of #11, which is a
subset of #12). "No duplicates" therefore holds **per tag**, not per checkpoint.
To make the stack obvious, when the workflow opens the PR for tag X it:

- lists every **open** same-repo PR whose head is `sync/upstream-<older version>`
  in the new PR body under `### Supersedes #A, #B` (versions are compared
  numerically; newer, same-version, cross-fork and non-sync PRs are never listed);
- leaves a comment on each of them: "Superseded by #N (vX)".

It **never closes, merges or edits** the older PRs: humans decide what to close.
Normally merge the newest PR that is green and reviewed, then close the older
ones it supersedes. A failure to post the comment is a `::warning::`, not a failed run, because the PR already exists.

**Closing a sync PR and re-syncing:** a closed-but-unmerged PR still counts as
"a PR exists" for its `sync/upstream-<tag>` branch, and the branch itself makes
the workflow skip that tag. If you close a sync PR (for example a conflict draft)
and want the workflow to try that tag again, **also delete the branch**
`sync/upstream-<tag>` (`git push origin --delete sync/upstream-<tag>`, or the
"Delete branch" button on the closed PR). The next scheduled run then re-syncs
from the current checkpoint. Closing the PR without deleting the branch leaves
that tag permanently skipped (the run is green and nothing happens).

So a failed "Open PR" heals itself on the next scheduled run (or a manual
dispatch) instead of leaving an orphan branch behind a green run. If the lookup
or the PR creation fails, the run fails and the `gh` error text is shown in the
step's `::error::` annotation. Every `gh` call targets this fork explicitly
(`--repo $GITHUB_REPOSITORY`), because the workflow adds an `upstream` git remote
that `gh` could otherwise resolve as the PR base. The workflow still never
merges anything.

---

## 2. Our patch files and why they need extra scrutiny

PR #1 added an opt-in raw HTML passthrough feature to this fork. The feature
lives entirely in two files:

- `src/spec.rs` - adds the `raw: bool` field / `--raw` CLI flag to the tool
  spec and schema.
- `src/mcp/server/fetch_tool.rs` - implements tier-1 HTTP body passthrough and
  tier-2 post-challenge DOM passthrough; contains the `DONSETCH_GHOST_MOCK_HTML`
  test seam (a `#[cfg(test)]` env-var bypass used by `raw_passthrough_tests`).

These are our only changes from upstream. They are purely additive (7 isolated
hunks, no deletions of upstream logic), so most syncs will not disturb them. But
upstream historically touches these exact files roughly 60 times per 90-day
window, meaning a routine-looking sync can silently graze the patch without an
obvious conflict marker.

**The sync PR body tells you upfront whether these files were touched.** Look
for one of these banners at the top:

- `:white_check_mark: Patch-file status: no overlap` - upstream did not touch
  either file in this sync window. Standard review is sufficient.
- `:warning: Patch-file alert: upstream touched our patched files` - upstream
  modified `src/spec.rs` or `src/mcp/server/fetch_tool.rs`. Extra scrutiny
  required (see section 4).
- `:warning: Patch-file status: overlap check failed, assume touched` - the
  automated check could not run (for example a tag could not be fetched). It is
  **not** a "no overlap" result: treat both files as touched and give them the
  same extra scrutiny as the alert banner. The text under the banner says why.

"No overlap" is only printed when the check actually ran (`git diff` between
the last-synced tag and the new tag, both fetched from upstream) and found
nothing. Any error shows the "check failed" banner instead. (Before this was
fixed, the last-synced tag was missing from the checkout and the error was
swallowed, so PRs #10 and #11 said "no overlap" although `fetch_tool.rs` had
changed.) The check lives in `.github/scripts/check-patch-overlap.sh`.

Do not assume "no merge conflict" means "patch is intact." A clean merge that
touches our patch files can still silently drop or alter our additions if the
upstream change and our hunk happen to compose without a textual conflict.

---

## 3. Manual dispatch

To trigger a sync check on demand:

1. Go to **Actions -> Sync Upstream -> Run workflow**.
2. Fill in the optional fields:
   - **upstream_tag:** Leave blank to auto-detect the latest upstream release.
     Enter a specific tag (e.g. `v4.11.0`) to pin to that version.
   - **dry_run:** Check this box to detect without pushing or opening a PR. The
     run will print what it would do and exit cleanly. Useful for checking
     whether a specific tag is a valid forward sync candidate.
3. Click **Run workflow**.

**What happens when you pin a tag equal to or older than the checkpoint:**
The Compare API check fires. If the pinned tag resolves to the same commit as
the checkpoint (`"identical"`) or is behind it (`"behind"`), the run exits
cleanly with `needed=false` and no PR is opened. There is no error - it is a
deliberate, safe rejection. If the API call itself fails (network error, bad
token), the workflow also exits safely with no PR (`"error"` path).

The exact decision logic and all edge cases (ahead, behind, diverged, identical,
API failure, dry-run propagation) are covered by the 19 assertions in
`scripts/test-sync-decision.sh`. That script is the source of truth for the
decision logic; run it locally to verify any change to the decision block before
pushing. The PR-opening script and the branch-exists-without-PR recovery path
are covered by `scripts/test-sync-pr.sh` (stub `gh`, no network).

---

## 4. Reviewing and merging a sync PR

### Step 1 - Read the patch-file banner first

Open the PR body and look at the patch-file banner (section 2 above). This
determines the rest of the review path.

### Step 2 - If the patch-file banner is :warning: (files were touched)

Before reading anything else, pull the branch and run the tests locally:

```
git fetch origin
git checkout sync/upstream-<version>
cargo nextest run -E 'test(raw_passthrough)'
cargo clippy --all-targets -- -Dwarnings
```

If either command fails, the sync has broken our patch. Stop here and resolve
the issue before proceeding. Do not merge a sync that fails these checks.

### Step 3 - Review the upstream diff for behavioral risk

Read the diff itself (the **Commit range** link in the PR body points to the
GitHub compare view). Look for anything behaviorally risky, not just in our
patched files:

- New Cargo dependencies or version bumps
- Changed default configuration values
- Deprecated API usage that might break at the next compiler update
- Logic changes in request routing, authentication, or error handling
- Changes to the tool spec table or CLI flag parsing

This step applies to all sync PRs, not only the flagged ones.

### Step 4 - Resolve conflicts if the PR is a draft

If the PR was opened as a draft (the `:rotating_light:` banner is present),
the merge had conflicts. The workflow commits the conflict markers to the branch
so you can inspect them. To resolve:

1. `git fetch origin && git checkout sync/upstream-<version>`
2. Open each conflicted file, find the conflict markers (`<<<<<<<`, `=======`,
   `>>>>>>>`), and resolve them manually. Preserve our patch additions.
3. After resolving, run `cargo nextest run -E 'test(raw_passthrough)'` and
   `cargo clippy --all-targets -- -Dwarnings` to confirm the patch is intact.
4. `git add` the resolved files and `git commit`.
5. `git push origin sync/upstream-<version>`.

Pushing the resolved branch does not automatically flip the PR out of draft.
After pushing, go to the PR on GitHub and click **Ready for review** to mark it
non-draft before merging.

### Step 5 - Merge

Once the PR is ready (non-draft, CI green, patch verified if applicable), merge
it via the normal GitHub PR merge button. No special process. After merging, the
`.upstream-sync-ref` file on `master` will contain the new upstream tag, which
becomes the checkpoint for the next sync run.

If the PR had a `### Supersedes ...` section, the older sync PRs it names are now
redundant: close them (the workflow only comments on them, it never closes). Their
`sync/upstream-<older tag>` branches can be deleted too; that does not affect
later syncs because the checkpoint has moved past those tags.

---

## 5. Recommended cadence

The daily schedule means a sync PR can appear any morning, but you do not need
to review it the same day. Upstream moves fast (roughly 12 commits per day,
releasing approximately once every 0.8 days), but our footprint is small and
additive, so most syncs are low-risk.

**Batching:** Reviewing and merging every 1-2 weeks is a reasonable default.
Letting a few syncs accumulate is fine; the workflow will not open a second PR
for the same tag. Note that each new release while one is unmerged opens another
PR from the same checkpoint (see *Stacked sync PRs* in section 1); the newest PR
names the older ones as superseded, so review the newest one and close the rest.

**Exception:** If the PR carries the `:warning:` patch-file banner, review it
promptly rather than letting it sit. Letting a potentially broken patch linger
on a branch is riskier than the extra 20 minutes it takes to run the tests.

---

## 6. Hermes-side monitoring

A companion cron script (`hermes/scripts/donsetch-sync-check.sh` in the
`BennyG93/agent-stack` repo) runs on a schedule and polls the fork for:

- Open `sync/upstream-*` PRs awaiting review
- Recent workflow runs that failed
- Workflow runs that have gone stale (no run in the last 48 hours)

It only wakes up and sends a notification when one of those conditions is true.
Under normal operation (no open sync PRs, workflow ran recently and passed) it
stays silent. This means you will get an active nudge when a sync PR is waiting
or something has broken, rather than needing to check the Actions tab manually.

The internal implementation of that script lives in the `agent-stack` repo and
is out of scope for this runbook.

---

## 7. The `SYNC_PAT` secret (setup and rotation)

The workflow pushes the `sync/upstream-<version>` branch and opens the PR with a
personal access token (PAT) stored in the repository secret **`SYNC_PAT`**. It
does not use the built-in `GITHUB_TOKEN` for this, because `GITHUB_TOKEN` can
never push changes under `.github/workflows/`. GitHub rejects the push with
`refusing to allow a GitHub App to create or update workflow ... without
`workflows` permission`, so any upstream release that touches a workflow file
would fail. A PAT with the `workflows` permission avoids that.

If `SYNC_PAT` is missing or empty, the first step of the run fails immediately
with an `::error::` message naming the secret. There is no fallback to
`GITHUB_TOKEN`. This applies to dry runs too, because checkout needs the PAT.

### Which token is deployed today

**`SYNC_PAT` currently holds the same value as the engineer's
`AndyBot-BennyG` classic PAT** (`repo` + `workflow` scopes, the `GITHUB_TOKEN`
used by the Hermes `engineer` profile on the VPS). The founder approved this
reuse on 2026-12-02 as a **temporary** arrangement, to validate the sync flow
before a dedicated token is minted. It is *not* the fine-grained, single-repo
token described in Option A below. The reviewer profile uses a different
token (`REVIEWER_GITHUB_TOKEN`), which must never be stored as `SYNC_PAT`.

**Rotation obligation:** because this is one shared credential, rotating it
means updating every copy. When the engineer PAT rotates, you must also update
the DonSeTch `SYNC_PAT` secret (Settings -> Secrets and variables -> Actions ->
`SYNC_PAT` -> Update secret), in addition to the VPS source credential
(`~/.hermes/.env`) and the per-profile copies made by
`hermes/deploy/copy-profile-env.sh`. If `SYNC_PAT` is skipped, the next sync run
fails at "Require SYNC_PAT secret" or at checkout/push with an authentication
error. The full step-by-step procedure, including how to verify with a dry run,
is in the agent-stack rotation doc,
[`docs/credential-rotation.md`](https://github.com/BennyG93/agent-stack/blob/main/docs/credential-rotation.md#rotation-procedure-engineer-token-github_token)
(section "Rotation procedure (engineer token, `GITHUB_TOKEN`)").

When a dedicated fine-grained token replaces the shared one, update this
section and the agent-stack rotation doc together.

**Create the token** (sign in as `AndyBot-BennyG`, the account that owns the
fork). Pick one option.

Option A - fine-grained PAT (preferred, scoped to this one repo):

1. Open https://github.com/settings/personal-access-tokens/new
2. Token name: `donsetch-sync-upstream`. Expiration: your choice (for example
   90 days; see the note on expiry below).
3. Resource owner: `AndyBot-BennyG`.
4. Repository access: **Only select repositories**, then pick
   `AndyBot-BennyG/donsetch`.
5. Under **Repository permissions**, set:
   - **Contents**: Read and write
   - **Pull requests**: Read and write
   - **Workflows**: Read and write
   (Metadata: Read-only is added automatically.)
6. Click **Generate token** and copy it. It is shown only once.

Option B - classic PAT:

1. Open https://github.com/settings/tokens/new
2. Note: `donsetch-sync-upstream`. Choose an expiration.
3. Tick the scopes **`repo`** and **`workflow`**.
4. Click **Generate token** and copy it.

**Store it as a repository secret:**

1. Open https://github.com/AndyBot-BennyG/donsetch/settings/secrets/actions
   (Settings -> Secrets and variables -> Actions).
2. Click **New repository secret**.
3. Name: `SYNC_PAT` (exactly, uppercase). Secret: paste the token.
4. Click **Add secret**.

**Verify:** run **Actions -> Sync Upstream -> Run workflow** with `dry_run`
checked. The "Require SYNC_PAT secret" step should print `SYNC_PAT is present.`
and the run should go green. Then check the next scheduled or real run reaches
"Push sync branch".

**Notes:**

- A PAT expires. When it does, the push step (or checkout) fails with an
  authentication error. Regenerate the token and update the `SYNC_PAT` secret
  (while the shared engineer PAT is in use, follow the rotation procedure linked
  in "Which token is deployed today" so every copy is updated).
  Set a calendar reminder for the expiry date.
- Pushes made with a PAT trigger the normal CI workflow on the sync branch, which
  pushes made with `GITHUB_TOKEN` did not.
- The workflow's own `GITHUB_TOKEN` is now read-only (`contents: read`) and is
  used only for read-only API calls against the public upstream repository.

---

## Quick reference

| Situation | What to do |
|---|---|
| Sync PR, no patch-file warning | Review upstream diff, merge if clean |
| Sync PR, patch-file warning | Run tests + clippy locally first, then review diff |
| Several open sync PRs at once | The newest one has a `Supersedes` section and the older ones have a "Superseded by" comment. Review and merge the newest green PR, then close the older ones (the workflow never closes anything). |
| Closed a sync PR and want it re-synced | Delete its `sync/upstream-<tag>` branch too, otherwise that tag stays skipped (section 1, *Closing a sync PR and re-syncing*). |
| Banner says "overlap check failed, assume touched" | Not a pass. Treat `src/spec.rs` and `src/mcp/server/fetch_tool.rs` as touched and review them as for the `:warning:` alert. |
| Draft sync PR (conflicts) | Checkout branch, resolve markers, push, mark ready, then review |
| No PR after a scheduled run | Check Actions tab; if `needed=false` in the summary, nothing was needed. A Compare API error (network/auth) also exits `needed=false` and leaves the run green — check the decision step logs for a `compare status … error` line. |
| Workflow run failed | Check the Actions log and identify the failing step. Two common causes are: (1) the merge produced conflicts (`exit 1` after opening a draft PR — look for the draft PR in pull requests) or (2) a pinned `upstream_tag` that does not exist on the upstream repo. Other steps can also fail — e.g. network errors during latest-release detection, fetch/push failures, or `gh pr create` errors — so always inspect the failing step's log output for the actual error (`open-sync-pr.py` also repeats `gh`'s stderr in an `::error::` annotation, which is visible on the run page even without log access). A transient Compare API error is **not** a failed run — it exits successfully with `needed=false` (see row above). **If the run failed at "Open PR" after "Push sync branch" succeeded**, `sync/upstream-<tag>` is already on origin with no PR: do not delete the branch. Re-run the workflow (or wait for the next scheduled run) — the "Check for existing sync PR" step sees the branch has no PR and opens it (section 1, *Idempotency and recovery*). You can also open the PR by hand from that branch. |
| Run fails at "Require SYNC_PAT secret", or at checkout / push with an auth error | The `SYNC_PAT` secret is missing, expired or lacks permissions. See section 7. |
| Want to check a specific tag | Manual dispatch with `upstream_tag` filled in and `dry_run` checked |
