#!/usr/bin/env bash
# Guards how reusable-claude.yml hands the job token to the action's branch
# setup: only in the URL of origin, which the action overwrites before the
# session starts. The copy actions/checkout persists would stay readable (#155).
set -uo pipefail

WORKFLOW="$(cd "$(dirname "$0")/../../.." && pwd)/.github/workflows/reusable-claude.yml"
STEP="Let the branch setup fetch with the job token"
FAKE="fake-job-token"
FAILED=0

# report CASE RC REASON: RC 0 is a pass; REASON is printed below a failure.
report() {
  if [ "$2" -eq 0 ]; then echo "PASS: $1"; return; fi
  printf 'FAIL: %s\n  %s\n' "$1" "$3"
  FAILED=1
}

# A commit hook's git variables would point the commands below at the real repository.
for v in $(git rev-parse --local-env-vars); do unset "$v"; done
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
WORK=$(mktemp -d "${TMPDIR:-/tmp}/test-claude-job-token.XXXXXX") || { echo "FAIL: setup (mktemp)"; exit 1; }
trap 'rm -rf "$WORK"' EXIT
{ [ -r "$WORKFLOW" ] && cd "$WORK" && git init -q . && git remote add origin https://github.example/o/r; } ||
  { echo "FAIL: setup (workflow or temporary repository)"; exit 1; }

checkouts=$(grep -Ec '^[ -]*uses: *actions/checkout@' "$WORKFLOW")
off=$(grep -Ec '^ *persist-credentials: *false *(#.*)?$' "$WORKFLOW")
on=$(grep -Ec '^ *persist-credentials: *true' "$WORKFLOW")
if [ "$checkouts" -ge 1 ] && [ "$off" -eq "$checkouts" ] && [ "$on" -eq 0 ]; then unpersisted=0; else unpersisted=1; fi
report "no checkout persists its credential" "$unpersisted" "checkouts: $checkouts, false: $off, true: $on"

# The lines of STEP, looked for only above the action's step, and its one-line run: command.
lines=$(awk -v step="$STEP" '
  /^[ -]*uses: *anthropics\/claude-code-action@/ { exit }
  /^ *- / { name = $0; sub(/^ *- name: */, "", name); found = (name == step) }
  found' "$WORKFLOW")
command=$(sed -n '/^ *run: */{s///p;q;}' <<<"$lines")
mapped=$(grep -Ec '^ *JOB_TOKEN: *\$\{\{ *github\.token *\}\} *(#.*)?$' <<<"$lines")
JOB_TOKEN="$FAKE" GITHUB_SERVER_URL=https://github.example GITHUB_REPOSITORY=o/r \
  bash --noprofile --norc -eo pipefail -c "$command"
url=$(git remote get-url origin)
if [ "$mapped" -eq 1 ] && [ "$url" = "https://x-access-token:$FAKE@github.example/o/r" ]; then written=0; else written=1; fi
report "the step puts the job token into the URL of origin" "$written" "step: $STEP; command: ${command:-none found before the action}; github.token mappings: $mapped; origin: $url"

# The command the pinned action runs before the session. grep exits 1 for no match, 2 for an error.
git remote set-url origin https://x-access-token:APP@github.example/o/r.git
grep -rlF -- "$FAKE" "$WORK"
if [ $? -eq 1 ] && [ "$written" -eq 0 ]; then overwritten=0; else overwritten=1; fi
report "the action's own URL leaves no copy of the job token" "$overwritten" "a file listed above holds it, or the case before failed"

exit "$FAILED"
