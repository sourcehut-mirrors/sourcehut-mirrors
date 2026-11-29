# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this repo is

This is the `sourcehut-mirrors` GitHub organization's control repo. It mirrors a fixed list of
SourceHut (`git.sr.ht`) repositories to GitHub, one GitHub repo per mirrored project, with
documented permission from both the upstream project owners and SourceHut. It is not sponsored,
endorsed, or affiliated with SourceHut. There is no application code — the repo is config
(`repos.txt`), four small scripts under `scripts/`, and one GitHub Actions workflow that runs them.

The mirror runs on **GitHub Actions** (`.github/workflows/mirror.yml`): a single scheduled job that
walks `repos.txt` **one repo at a time**, so `git.sr.ht` is never hit by a parallel burst of clones.
That constraint is the reason for the design — an earlier workflow fanned the mirror out as a
parallel matrix and was removed for it, and a self-hosted Docker loop (with a VPN sidecar) ran in
between. Whatever you change, keep it one-clone-at-a-time: no matrix, no backgrounded loop.

## Architecture

The workflow has one job with three steps: restore the bare-clone cache, run
`scripts/mirror-all.sh`, save the cache. It runs every 2 hours (`23 */2 * * *`, deliberately off the
top of the hour, where GitHub delays or drops scheduled runs), on manual dispatch, and on pushes to
`master` that touch `repos.txt`, `scripts/`, or the workflow. A `concurrency` group queues runs
instead of overlapping them.

1. **`scripts/gen-matrix.py`** parses and validates `repos.txt`. It emits JSON
   (`{"repos": [{owner, repo, github_repo}, …]}`) by default, or one tab-separated line per entry
   with `--tsv` (what `mirror-all.sh` reads). It exits non-zero with a line-numbered `::error::` on
   a malformed config (bad field count, invalid GitHub repo name, or a duplicate
   source/destination) — the single place a config mistake is fatal, so a bad line aborts the run
   before anything is mirrored. (The name is a holdover from when it fed an Actions matrix.)
2. **`scripts/mirror-all.sh`** is what the workflow runs. It loops over the entries sequentially,
   calling `mirror-one.sh` for each, with a short pause between repos. A repo that fails gets a
   **second pass** after all the others are done (default 2 minutes later), which absorbs short
   SourceHut/GitHub blips. The run ends red only if a repo is still failing after that, or if a repo
   is gone upstream. It also prunes cached clones of repos no longer in `repos.txt`, writes a job
   summary, and calls `update-badge.sh`. `MIRROR_DRY_RUN=1` prints the order and exits.
3. **`scripts/mirror-one.sh`** is the resilience layer that actually mirrors the one repo it's
   handed: `git clone --mirror` / `git fetch --prune --prune-tags` from
   `https://git.sr.ht/~<owner>/<repo>`, then `git push --mirror` to
   `https://github.com/sourcehut-mirrors/<github_repo>.git`, authenticated with `GH_MIRROR_TOKEN`.
   It's worth reading in full before touching it. Exit codes matter to `mirror-all.sh`: **0**
   mirrored, **1** a failure worth retrying, **2** upstream gone (404). Per repo, it:

- Retries clone/fetch/push up to 4 times with backoff (15s, 45s, 135s), each attempt bounded by a
  `timeout` (5 minutes; 15 for a from-scratch clone) and a stalled-transfer abort
  (`http.lowSpeedLimit`/`http.lowSpeedTime`), so one hung connection can't eat the run.
- Treats an upstream 404 (`repository '...' not found`) as terminal: exits 2 without wasting the
  retry budget on a deterministic outcome, and leaves any existing GitHub mirror untouched rather
  than deleting it. The other repos in the run are unaffected, but the run ends red until someone
  removes the line from `repos.txt` — this is deliberate, so a vanished upstream gets noticed.
  (`~kovmir/arm-assembly-intro` sat in that state for seven weeks under the old Docker loop,
  failing every tick with nobody looking.)
- Detects a corrupted local cache (bad/missing objects) and self-heals by discarding it and
  re-cloning, versus a plain transient fetch failure, where it leaves the cache alone so the next
  attempt can retry from where it left off.
- Best-effort syncs the local bare repo's `HEAD`, and GitHub's configured default branch (via the
  GitHub API, using `GH_MIRROR_TOKEN`), to match upstream's default branch before pushing. This
  matters beyond cosmetics: GitHub refuses to let `push --mirror` delete whatever branch is
  currently set as the repo's default, so if upstream renames its default branch (old one deleted,
  new one created), the push fails on that one ref *every run*, not just transiently, until
  GitHub's default branch setting is repointed away from the now-deleted branch. The sync runs
  proactively before the push and again reactively (with one retry) if the push is rejected with
  "refusing to delete the current branch" — this exact failure mode hit `arm-assembly-intro` in
  production, where GitHub's default branch was stuck on a deleted `dev` after upstream moved to
  `master`. Requires `GH_MIRROR_TOKEN` to have permission to edit repo settings (Administration:
  write for fine-grained PATs, or `repo` scope for classic ones); if it doesn't, the sync
  no-ops with a warning and the underlying push failure surfaces instead. Regular (non-default)
  branch renames/deletes need no special handling: `fetch --prune --prune-tags` + `push --mirror`
  already force-update and delete refs to match upstream exactly.
- `GIT_TERMINAL_PROMPT=0` ensures a bad URL/credential fails fast instead of hanging on a prompt.

The bare mirror clones are cached between runs, one directory per `github-repo`, under
`MIRROR_CACHE_DIR` (default `repos/`, git-ignored). In the workflow that directory is carried by
`actions/cache`: every run restores the newest `mirror-v3-*` cache and saves a new one (cache keys
are immutable), including after a failed mirror step, so one bad repo doesn't force the rest to
re-clone. A missing cache is harmless — the run just clones everything from scratch, sequentially.
Bump the `mirror-v3-` prefix in the workflow to throw the cache away.

## Secrets and permissions

- **`GH_MIRROR_TOKEN`** (repo secret, required): a PAT that can push to `sourcehut-mirrors/*` and
  edit repo settings (Administration: write for fine-grained, `repo` scope for classic) so
  `mirror-one.sh` can repoint a default branch.
- The badge commit uses the job's own `GITHUB_TOKEN` (passed as `BADGE_TOKEN`), which is why the
  workflow asks for `contents: write`. The PAT does not need access to the control repo.

## `repos.txt` format

One mirror per line: `<sourcehut-owner> <sourcehut-repo> [github-repo]`, fields separated by any
amount of whitespace so columns can be space-aligned. `github-repo` is optional and defaults to
`sourcehut-repo`; set it explicitly only when the desired GitHub repo name should differ. `#`
starts a comment; blank lines are ignored.

## Adding, removing, or renaming a mirror

Edit `repos.txt` directly and push to `master` — this is the only place mirror configuration
lives, and the push itself triggers a mirror run. Removing a line stops future syncs but does not
delete the already-created GitHub repo; past removals (e.g. `Remove ~fijarom/stutui`) have been
handled as separate manual repo deletions on GitHub. Adding a line requires the destination
`sourcehut-mirrors/<github-repo>` GitHub repo to already exist and be empty — `git push --mirror`
doesn't create repos, and `mirror-one.sh` will fail loudly (not skip) if the destination is
missing. New mirror requests come in as GitHub issues on this repo.

## Status badge and uptime

At the end of each run, `mirror-all.sh` calls `scripts/update-badge.sh` (best-effort; a failure
never affects mirroring) to publish a single JSON file to the **`gh-pages`** branch of the control
repo via the GitHub Contents API — **one commit per run**. The file is a Shields.io `endpoint`
badge (`schemaVersion`/`label`/`message`/`color`) plus a `last` object of basic stats; `README.md`
renders it from the raw `gh-pages` URL. Green when every repo mirrored, orange (with the failed
repos listed under `last.failed`) otherwise.

GitHub Pages itself is **not needed** and should stay disabled in the repo settings: the badge is
read from `raw.githubusercontent.com`. With Pages enabled, every badge commit triggers GitHub's
automatic "pages build and deployment" workflow, which fails or gets cancelled at random and was
the source of most red runs in the Actions tab.

The one-commit-per-run cadence is deliberate: `gh-pages` is one of the two branches GitHub counts
toward the account's contribution graph (the other is the default branch), so the graph doubles as
a bot-uptime gauge. For that to work the commit author email (`BADGE_AUTHOR_EMAIL`, default
`sourcehut-mirrors@pm.me`) must be **verified on the GitHub account**. Don't squash the branch's
history — that would erase the contribution squares.

Configured via `BADGE_*` env: `BADGE_BRANCH` (set in the workflow; empty disables the whole thing,
so local runs never publish), `BADGE_TOKEN` (falls back to `GH_MIRROR_TOKEN`), `BADGE_REPO`,
`BADGE_PATH`, `BADGE_AUTHOR_NAME`, `BADGE_AUTHOR_EMAIL`. Set `BADGE_DRY_RUN=1` to print the intended
commit + payload instead of sending it.

## Pushing to origin

This repo can only be pushed to GitHub using the SSH key at `~/.ssh/sourcehut-mirrors` — the
default SSH key does not have write access. Either point this repo's git config at it:

```
git config core.sshCommand "ssh -i ~/.ssh/sourcehut-mirrors -o IdentitiesOnly=yes"
```

or set it per-command via `GIT_SSH_COMMAND`:

```
GIT_SSH_COMMAND="ssh -i ~/.ssh/sourcehut-mirrors -o IdentitiesOnly=yes" git push
```

## Running locally

```
python3 scripts/gen-matrix.py repos.txt                           # validate/preview the parsed config
MIRROR_DRY_RUN=1 scripts/mirror-all.sh                            # list what a run would mirror, in order
GH_MIRROR_TOKEN=<token> scripts/mirror-all.sh                     # mirror everything, one at a time
GH_MIRROR_TOKEN=<token> scripts/mirror-one.sh <owner> <repo> [github-repo]   # mirror one specific repo
```

The scripts are stdlib/POSIX-only (no dependencies to install). `mirror-one.sh` and
`update-badge.sh` require `git`, `curl`, `jq`, and GNU coreutils' `timeout` on `PATH`. `timeout`
isn't on macOS, so local runs there need a shim (e.g. `brew install coreutils` and alias
`gtimeout`).

`mirror-all.sh` resolves the repo root itself; `mirror-one.sh` creates `repos/<github-repo>`
relative to the current directory (override via `MIRROR_CACHE_DIR`). `.gitattributes` pins LF line endings so the scripts
survive a checkout on Windows. There are no tests, linter, or build step in this repo.
