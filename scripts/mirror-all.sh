#!/usr/bin/env bash
#
# Mirror every repo in repos.txt, strictly one at a time.
#
# This is what the GitHub Actions workflow runs (.github/workflows/mirror.yml).
# The repos are walked sequentially on purpose: git.sr.ht must never see a
# parallel burst of clones, so don't turn this into a matrix or background the
# loop.
#
# One flaky repo doesn't sink the run:
#   - mirror-one.sh already retries each network operation with backoff;
#   - anything that still fails gets a second pass after every other repo is
#     done, which rides out a short SourceHut/GitHub blip;
#   - the run only ends red if a repo is still failing after that, or if a
#     repo is gone upstream (a 404, which needs a human: remove the line from
#     repos.txt).
#
# Usage: mirror-all.sh
# Env:
#   GH_MIRROR_TOKEN          (required) passed through to mirror-one.sh
#   REPOS_FILE               (optional) config to mirror from, default repos.txt
#   MIRROR_CACHE_DIR         (optional) bare-clone cache, default repos
#   MIRROR_PAUSE             (optional) seconds between repos, default 5
#   MIRROR_RETRY_PASS_DELAY  (optional) seconds before the second pass, default 120
#   MIRROR_DRY_RUN=1         (optional) print what would be mirrored and exit

set -uo pipefail

# Resolve to the repo root so repos.txt, scripts/, and the repos/ cache all
# resolve regardless of where we were invoked from.
cd "$(dirname "$0")/.." || exit 1

REPOS_FILE="${REPOS_FILE:-repos.txt}"
CACHE_ROOT="${MIRROR_CACHE_DIR:-repos}"
PAUSE="${MIRROR_PAUSE:-5}"
RETRY_PASS_DELAY="${MIRROR_RETRY_PASS_DELAY:-120}"

log() { printf '[%s] %s\n' "$(date -u +%FT%TZ)" "$*"; }

# gen-matrix.py is the one validated parser; a malformed repos file aborts the
# run (exit 1, errors on stderr) before anything is mirrored.
entries="$(python3 scripts/gen-matrix.py --tsv "$REPOS_FILE" | tr -d '\r')" || exit 1
mapfile -t lines <<<"$entries"
total="${#lines[@]}"

if [ "${MIRROR_DRY_RUN:-}" = "1" ]; then
  log "dry run, would mirror $total repo(s) in this order:"
  for line in "${lines[@]}"; do
    IFS=$'\t' read -r owner repo gh <<<"$line"
    printf '  ~%s/%s => %s\n' "$owner" "$repo" "$gh"
  done
  exit 0
fi

: "${GH_MIRROR_TOKEN:?GH_MIRROR_TOKEN not set}"

# Drop cached clones of repos that are no longer in repos.txt, so the cache
# doesn't carry removed mirrors around forever.
if [ -d "$CACHE_ROOT" ]; then
  for dir in "$CACHE_ROOT"/*/; do
    [ -d "$dir" ] || continue
    name="$(basename "$dir")"
    if ! cut -f3 <<<"$entries" | grep -qxF -- "$name"; then
      log "removing cached clone of '$name' (no longer in $REPOS_FILE)"
      rm -rf "$dir"
    fi
  done
fi

# mirror_one <owner> <repo> <github-repo>; returns mirror-one.sh's exit code
# (0 ok, 2 gone upstream, anything else a failure worth retrying).
mirror_one() {
  local rc
  echo "::group::~$1/$2 => $3"
  bash scripts/mirror-one.sh "$1" "$2" "$3"
  rc=$?
  echo "::endgroup::"
  return "$rc"
}

ok=0
gone=()     # upstream 404: needs a human
retry=()    # failed the first pass
failed=()   # failed both passes

for i in "${!lines[@]}"; do
  IFS=$'\t' read -r owner repo gh <<<"${lines[$i]}"
  log "$((i + 1))/$total ~${owner}/${repo} => ${gh}"
  mirror_one "$owner" "$repo" "$gh"
  case $? in
    0) ok=$((ok + 1)) ;;
    2) gone+=("$gh") ;;
    *) retry+=("${lines[$i]}") ;;
  esac
  [ "$((i + 1))" -lt "$total" ] && sleep "$PAUSE"
done

if [ "${#retry[@]}" -gt 0 ]; then
  log "${#retry[@]} repo(s) failed, retrying them once more in ${RETRY_PASS_DELAY}s"
  sleep "$RETRY_PASS_DELAY"
  for line in "${retry[@]}"; do
    IFS=$'\t' read -r owner repo gh <<<"$line"
    log "second pass: ~${owner}/${repo} => ${gh}"
    mirror_one "$owner" "$repo" "$gh"
    case $? in
      0) ok=$((ok + 1)) ;;
      2) gone+=("$gh") ;;
      *) failed+=("$gh") ;;
    esac
    sleep "$PAUSE"
  done
fi

bad=("${gone[@]}" "${failed[@]}")
log "done: $ok/$total mirrored, ${#gone[@]} gone upstream, ${#failed[@]} failed"

for gh in "${gone[@]}"; do
  echo "::error::[$gh] upstream repo not found on SourceHut; if it's really gone, remove it from $REPOS_FILE"
done
for gh in "${failed[@]}"; do
  echo "::error::[$gh] mirror failed twice in this run"
done

if [ -n "${GITHUB_STEP_SUMMARY:-}" ]; then
  {
    echo "### Mirrored $ok of $total repos"
    [ "${#gone[@]}" -gt 0 ] && printf -- '- Gone upstream (remove from `%s`): %s\n' "$REPOS_FILE" "${gone[*]}"
    [ "${#failed[@]}" -gt 0 ] && printf -- '- Failed: %s\n' "${failed[*]}"
  } >>"$GITHUB_STEP_SUMMARY"
fi

# Best-effort status badge / heartbeat commit; never affects the run's outcome.
# No-op unless BADGE_BRANCH is set, so local runs don't publish.
if [ -n "${BADGE_BRANCH:-}" ]; then
  bash scripts/update-badge.sh "$ok" "$total" "${bad[@]}" \
    || echo "::warning::badge update failed (ignored)"
fi

[ "${#bad[@]}" -eq 0 ]
