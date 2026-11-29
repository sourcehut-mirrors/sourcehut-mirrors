#!/usr/bin/env bash
#
# Publish a Shields "endpoint" badge + basic stats as a single JSON file on a
# branch of the control repo, ONE commit per call, via the GitHub Contents API.
#
# Called once per mirror run by mirror-all.sh. Each commit lands on
# BADGE_BRANCH (gh-pages) which -- like the default branch -- counts toward the
# account's GitHub contribution graph, so that graph doubles as a bot-uptime
# gauge (one commit per run the mirror was alive).
#
# Usage: update-badge.sh <ok-count> <total> [failed-github-repo...]
#
# No-op (exit 0) unless BADGE_BRANCH is set, so local/dev runs don't publish.
# BADGE_DRY_RUN=1 prints the request instead of sending it. Best-effort: the
# caller ignores failures so a badge hiccup never affects mirroring.
#
# The commit author/committer email must be verified on the GitHub account for
# the commit to count as a contribution (BADGE_AUTHOR_EMAIL). The token
# (BADGE_TOKEN, falling back to GH_MIRROR_TOKEN) needs Contents:write on
# BADGE_REPO; in the workflow it's the job's own GITHUB_TOKEN.

set -uo pipefail

OK_COUNT="${1:?usage: update-badge.sh <ok-count> <total> [failed-github-repo...]}"
TOTAL="${2:?usage: update-badge.sh <ok-count> <total> [failed-github-repo...]}"
shift 2
FAILED=("$@")

BRANCH="${BADGE_BRANCH:-}"
[ -n "$BRANCH" ] || exit 0

TOKEN="${BADGE_TOKEN:-${GH_MIRROR_TOKEN:-}}"
BADGE_REPO="${BADGE_REPO:-sourcehut-mirrors/sourcehut-mirrors}"
BADGE_PATH="${BADGE_PATH:-badge/last-mirror.json}"
AUTHOR_NAME="${BADGE_AUTHOR_NAME:-sourcehut-mirrors}"
AUTHOR_EMAIL="${BADGE_AUTHOR_EMAIL:-sourcehut-mirrors@pm.me}"

ts="$(date -u +'%Y-%m-%d %H:%M UTC')"
if [ "${#FAILED[@]}" -eq 0 ]; then ok=true; color=green; else ok=false; color=orange; fi

# One JSON file: the four shields.io endpoint fields plus a `last` object of
# human-readable stats (ignored by shields, handy for anyone who fetches it).
content="$(jq -n \
  --arg msg "${OK_COUNT}/${TOTAL} ok · ${ts}" --arg color "$color" --arg ts "$ts" \
  --argjson ok "$ok" --argjson mirrored "$OK_COUNT" --argjson total "$TOTAL" \
  '{schemaVersion: 1, label: "last mirror", message: $msg, color: $color,
    last: {at: $ts, ok: $ok, mirrored: $mirrored, total: $total,
           failed: $ARGS.positional}}' \
  --args "${FAILED[@]}")"

commit_msg="Mirror ${OK_COUNT}/${TOTAL} repos — ${ts}"

if [ "${BADGE_DRY_RUN:-}" = "1" ]; then
  printf 'PUT %s on %s:%s as %s <%s>\ncommit: %s\n%s\n' \
    "$BADGE_PATH" "$BADGE_REPO" "$BRANCH" "$AUTHOR_NAME" "$AUTHOR_EMAIL" \
    "$commit_msg" "$content"
  exit 0
fi

: "${TOKEN:?BADGE_TOKEN or GH_MIRROR_TOKEN must be set}"

api="https://api.github.com/repos/${BADGE_REPO}/contents/${BADGE_PATH}"
auth=(-H "Authorization: Bearer ${TOKEN}" -H "Accept: application/vnd.github+json")
# Retry transient API errors (5xx, timeouts) instead of losing the heartbeat.
curl_opts=(-sS --max-time 30 --retry 3 --retry-delay 5)

# Current blob sha for the file (empty => the PUT creates it). No -f: a 404
# body simply has no .sha, which we treat as "create".
sha="$(curl "${curl_opts[@]}" "${auth[@]}" "${api}?ref=${BRANCH}" | jq -r '.sha // empty')"

# base64 the content; strip newlines GNU base64 wraps in (the API wants one blob).
b64="$(printf '%s' "$content" | base64 | tr -d '\n')"

body="$(jq -n --arg m "$commit_msg" --arg c "$b64" --arg br "$BRANCH" \
  --arg an "$AUTHOR_NAME" --arg ae "$AUTHOR_EMAIL" --arg sha "$sha" \
  '{message: $m, content: $c, branch: $br,
    author: {name: $an, email: $ae}, committer: {name: $an, email: $ae}}
   + (if $sha == "" then {} else {sha: $sha} end)')"

curl -f "${curl_opts[@]}" -X PUT "${auth[@]}" "$api" -d "$body" >/dev/null
