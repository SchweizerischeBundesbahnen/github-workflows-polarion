#!/usr/bin/env bash
# Tests for .github/scripts/prepare-loss-check.sh (issue #133, part 4).
#
# Each case builds a throwaway git repository under mktemp -d, commits a base
# and a head, runs the script with BASE_SHA/HEAD_SHA/OUT_DIR/GITHUB_OUTPUT and
# checks needed=... and the files copied under OUT_DIR. The script calls no
# gh, so no gh stub is installed.
set -uo pipefail

SCRIPTS_DIR=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT="$SCRIPTS_DIR/prepare-loss-check.sh"
SCRIPT_NAME=".github/scripts/prepare-loss-check.sh"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/test-prepare-loss-check.XXXXXX") || {
  echo "FAIL: setup (mktemp -d failed)"
  echo "0 passed, 1 failed"
  exit 1
}
trap 'rm -rf "$WORK"' EXIT

# Keep git away from the user's configuration and from a calling hook's
# repository (git hooks export GIT_INDEX_FILE and friends).
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY \
  GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_COMMON_DIR GIT_PREFIX \
  GIT_CONFIG GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT
HOME="$WORK/home"
XDG_CONFIG_HOME="$WORK/home/.config"
GIT_CONFIG_NOSYSTEM=1
export HOME XDG_CONFIG_HOME GIT_CONFIG_NOSYSTEM
mkdir -p "$HOME"

TAB=$(printf '\t')
PASSED=0
FAILED=0
N=0
CASE=""
REPO=""
OUT=""
GHO=""
RC=0
ERR=""
BASE_T=""
HEAD_T=""
MAX=409600

pass() {
  echo "PASS: $1"
  PASSED=$((PASSED + 1))
}

fail() {
  echo "FAIL: $1 ($2)"
  FAILED=$((FAILED + 1))
}

note() {
  ERR="${ERR:+$ERR; }$1"
}

finish() {
  if [ -z "$ERR" ]; then
    pass "$1"
  else
    fail "$1" "$ERR"
  fi
}

setup_failed() {
  fail "$1" "setup failed: $2"
}

gitr() {
  git -C "$REPO" -c user.name=t -c user.email=t@example.invalid \
    -c commit.gpgsign=false -c advice.detachedHead=false "$@"
}

# begin NAME: fails NAME and returns 1 when the script is absent or the
# repository cannot be created; otherwise starts a fresh case.
begin() {
  ERR=""
  RC=0
  MAX=409600
  BASE_T=""
  HEAD_T=""
  if [ ! -f "$SCRIPT" ]; then
    fail "$1" "MISSING BEHAVIOUR: $SCRIPT_NAME absent"
    return 1
  fi
  N=$((N + 1))
  CASE="$WORK/case$N"
  REPO="$CASE/repo"
  OUT="$CASE/out"
  GHO="$CASE/github_output"
  if ! { mkdir -p "$REPO" && git -C "$REPO" init -q; }; then
    setup_failed "$1" "git init"
    return 1
  fi
  return 0
}

# put PATH LINE...: write the lines to PATH in the repository.
put() {
  local path=$1
  shift
  mkdir -p "$(dirname "$REPO/$path")" && printf '%s\n' "$@" > "$REPO/$path"
}

# base_commit: commit everything as the base, then branch off to "feature".
base_commit() {
  gitr add -A && gitr commit -q -m base && BASE_T=$(gitr rev-parse HEAD) &&
    gitr checkout -q -b feature
}

head_commit() {
  gitr add -A && gitr commit -q -m head && HEAD_T=$(gitr rev-parse HEAD)
}

run_prepare() {
  : > "$GHO"
  (
    cd "$REPO" &&
      BASE_SHA="$BASE_T" HEAD_SHA="$HEAD_T" OUT_DIR="$OUT" GITHUB_OUTPUT="$GHO" \
        MAX_BYTES="$MAX" bash "$SCRIPT"
  ) > "$CASE/log" 2>&1
  RC=$?
  if [ "$RC" -ne 0 ]; then
    note "script exited $RC: $(tail -n 3 "$CASE/log" | tr '\n' ' ')"
  fi
}

expect_needed() {
  local got
  got=$(sed -n 's/^needed=//p' "$GHO")
  [ "$got" = "$1" ] || note "needed=$1 expected, got '$got'"
}

# expect_copy SIDE PATH REV: OUT/SIDE/PATH exists and equals PATH at REV.
expect_copy() {
  if [ ! -f "$OUT/$1/$2" ]; then
    note "$1/$2 not copied"
    return 0
  fi
  if ! gitr show "$3:$2" > "$CASE/expected"; then
    note "cannot read $2 at $3"
    return 0
  fi
  cmp -s "$CASE/expected" "$OUT/$1/$2" || note "$1/$2 differs from $2 at ${3:0:7}"
}

expect_absent() {
  [ ! -e "$OUT/$1" ] || note "$1 present, expected absent"
}

expect_manifest_line() {
  if [ ! -f "$OUT/manifest.txt" ]; then
    note "manifest.txt missing"
    return 0
  fi
  awk -v l="$1" '$0 == l { f = 1 } END { exit !f }' "$OUT/manifest.txt" ||
    note "manifest.txt lacks the line '$1'"
}

expect_manifest_prefix() {
  if [ ! -f "$OUT/manifest.txt" ]; then
    note "manifest.txt missing"
    return 0
  fi
  awk -v p="$1" 'index($0, p) == 1 { f = 1 } END { exit !f }' "$OUT/manifest.txt" ||
    note "manifest.txt has no line starting '$1'"
}

case_prose_additions_only() {
  local name="prose additions only: needed=false, diffed from the merge base"
  begin "$name" || return 0
  if ! {
    put doc.md "# Doc" "First fact." "Second fact." &&
      put other.md "# Other" "Kept." &&
      base_commit &&
      put doc.md "# Doc" "First fact." "Added fact." "Second fact." &&
      head_commit &&
      gitr checkout -q --detach "$BASE_T" &&
      put other.md "# Other" "Kept." "Added on the base branch after the branch point." &&
      gitr add -A && gitr commit -q -m base-later &&
      BASE_T=$(gitr rev-parse HEAD)
  }; then
    setup_failed "$name" "git"
    return 0
  fi
  run_prepare
  expect_needed false
  expect_absent head/doc.md
  finish "$name"
}

case_changed_markdown() {
  local name="changed Markdown line: needed=true, base and head copied from git"
  begin "$name" || return 0
  if ! {
    put docs/guide.md "# Guide" "Run the tool." "Archive: /srv/archive/2019." "End." &&
      base_commit &&
      put docs/guide.md "# Guide" "Run the tool." "Archive moved." "End." &&
      head_commit &&
      gitr checkout -q --detach "$BASE_T"
  }; then
    setup_failed "$name" "git"
    return 0
  fi
  run_prepare
  expect_needed true
  expect_copy base docs/guide.md "$BASE_T"
  expect_copy head docs/guide.md "$HEAD_T"
  expect_manifest_line "docs/guide.md${TAB}changed"
  finish "$name"
}

case_removed_py_comment() {
  local name="removed indented # comment in .py: needed=true"
  begin "$name" || return 0
  if ! {
    put app.py "import os" "" "def main():" \
      "    # Retry three times: the mirror drops the first request." \
      "    return os.getcwd()" &&
      base_commit &&
      put app.py "import os" "" "def main():" "    return os.getcwd()" &&
      head_commit
  }; then
    setup_failed "$name" "git"
    return 0
  fi
  run_prepare
  expect_needed true
  expect_copy base app.py "$BASE_T"
  expect_copy head app.py "$HEAD_T"
  expect_manifest_line "app.py${TAB}changed"
  finish "$name"
}

case_code_only() {
  local name="code-only change: needed=false"
  begin "$name" || return 0
  if ! {
    put app.py "x = 1" "y = 2" &&
      put lib.ts "export const a = 1;" &&
      base_commit &&
      put app.py "x = 3" "y = 2" &&
      put lib.ts "export const a = 2;" &&
      head_commit
  }; then
    setup_failed "$name" "git"
    return 0
  fi
  run_prepare
  expect_needed false
  finish "$name"
}

case_text_moved_to_new_md() {
  local name="text moved to a new .md: new file copied as added prose"
  begin "$name" || return 0
  if ! {
    put notes.md "# Notes" "Lead: check the 2019 archive at /srv/archive/2019." \
      "Record id: ABC-1234." "Done." &&
      base_commit &&
      put notes.md "# Notes" "Record id: ABC-1234." "Done." &&
      put moved.md "# Leads" "Lead: check the 2019 archive at /srv/archive/2019." &&
      head_commit
  }; then
    setup_failed "$name" "git"
    return 0
  fi
  run_prepare
  expect_needed true
  expect_copy base notes.md "$BASE_T"
  expect_copy head notes.md "$HEAD_T"
  expect_copy head moved.md "$HEAD_T"
  expect_absent base/moved.md
  expect_manifest_line "notes.md${TAB}changed"
  expect_manifest_line "moved.md${TAB}added prose"
  finish "$name"
}

case_deleted_md() {
  local name="deleted .md: needed=true, base version only"
  begin "$name" || return 0
  if ! {
    put old.md "# Old" "Fact A: the export runs at 02:00." &&
      put keep.txt "keep" &&
      base_commit &&
      rm -f "$REPO/old.md" &&
      head_commit
  }; then
    setup_failed "$name" "git"
    return 0
  fi
  run_prepare
  expect_needed true
  expect_copy base old.md "$BASE_T"
  expect_absent head/old.md
  expect_manifest_line "old.md${TAB}deleted"
  finish "$name"
}

case_rename_with_edits() {
  local name="rename with edits: base under the old path, head under the new path"
  begin "$name" || return 0
  if ! {
    put guide.md "# Guide" "Line 2 of the guide with some text." \
      "Line 3 of the guide with some text." "Line 4 of the guide with some text." \
      "Line 5 names the archive at /srv/archive/2019." \
      "Line 6 of the guide with some text." "Line 7 of the guide with some text." \
      "Line 8 of the guide with some text." "Line 9 of the guide with some text." \
      "Line 10 of the guide with some text." &&
      base_commit &&
      gitr mv guide.md handbook.md &&
      put handbook.md "# Guide" "Line 2 of the guide with some text." \
        "Line 3 of the guide with some text." "Line 4 of the guide with some text." \
        "Line 5 was condensed." \
        "Line 6 of the guide with some text." "Line 7 of the guide with some text." \
        "Line 8 of the guide with some text." "Line 9 of the guide with some text." \
        "Line 10 of the guide with some text." &&
      head_commit
  }; then
    setup_failed "$name" "git"
    return 0
  fi
  run_prepare
  expect_needed true
  expect_copy base guide.md "$BASE_T"
  expect_copy head handbook.md "$HEAD_T"
  expect_absent base/handbook.md
  expect_absent head/guide.md
  expect_manifest_line "handbook.md${TAB}renamed from guide.md"
  finish "$name"
}

# big_md LINE30: write a 60-line big.md (about 2.8 KB) whose line 30 is LINE30.
big_md() {
  local i=1
  while [ "$i" -le 60 ]; do
    if [ "$i" -eq 30 ]; then
      printf '%s\n' "$1"
    else
      printf 'Big line %02d with filler text to pass the cap.\n' "$i"
    fi
    i=$((i + 1))
  done > "$REPO/big.md"
}

case_over_size_cap() {
  local name="file over the size cap: listed as left out, not copied"
  begin "$name" || return 0
  if ! {
    big_md "Line 30 holds the record id ABC-1234." &&
      put small.md "# Small" "Keep this." "Drop this fact." &&
      base_commit &&
      big_md "Line 30 was shortened." &&
      put small.md "# Small" "Keep this." &&
      head_commit
  }; then
    setup_failed "$name" "git"
    return 0
  fi
  MAX=1000
  run_prepare
  expect_needed true
  expect_manifest_prefix "big.md${TAB}left out"
  expect_absent base/big.md
  expect_absent head/big.md
  expect_copy head small.md "$HEAD_T"
  expect_manifest_line "small.md${TAB}changed"
  finish "$name"
}

case_removed_shebang() {
  local name="removed shebang in .sh: needed=false"
  begin "$name" || return 0
  if ! {
    put run.sh "#!/usr/bin/env bash" "echo hi" &&
      base_commit &&
      put run.sh "echo hi" &&
      head_commit
  }; then
    setup_failed "$name" "git"
    return 0
  fi
  run_prepare
  expect_needed false
  finish "$name"
}

case_removed_txt_line() {
  local name="removed *.txt line: needed=false"
  begin "$name" || return 0
  if ! {
    put notes.txt "a fact" "another fact" "last fact" &&
      base_commit &&
      put notes.txt "a fact" "last fact" &&
      head_commit
  }; then
    setup_failed "$name" "git"
    return 0
  fi
  run_prepare
  expect_needed false
  finish "$name"
}

case_removed_ts_comment() {
  local name="removed // comment in .ts: needed=true"
  begin "$name" || return 0
  if ! {
    put lib.ts "// Keep in sync with the server limit of 64." "export const LIMIT = 64;" &&
      base_commit &&
      put lib.ts "export const LIMIT = 64;" &&
      head_commit
  }; then
    setup_failed "$name" "git"
    return 0
  fi
  run_prepare
  expect_needed true
  expect_copy head lib.ts "$HEAD_T"
  expect_manifest_line "lib.ts${TAB}changed"
  finish "$name"
}

case_deleted_py_with_comments() {
  local name="deleted .py with comments: needed=false"
  begin "$name" || return 0
  if ! {
    put tool.py "# Helper for the nightly export." "x = 1" &&
      put keep.md "# Keep" &&
      base_commit &&
      rm -f "$REPO/tool.py" &&
      head_commit
  }; then
    setup_failed "$name" "git"
    return 0
  fi
  run_prepare
  expect_needed false
  finish "$name"
}

case_removed_docstring_marker() {
  local name="removed docstring marker line in .py: needed=true"
  begin "$name" || return 0
  if ! {
    put calc.py "def one():" '    """Return one; callers rely on it being an int."""' "    return 1" &&
      base_commit &&
      put calc.py "def one():" "    return 1" &&
      head_commit
  }; then
    setup_failed "$name" "git"
    return 0
  fi
  run_prepare
  expect_needed true
  expect_manifest_line "calc.py${TAB}changed"
  finish "$name"
}

case_removed_star_continuation() {
  local name="removed *rate continuation line in .js: needed=false"
  begin "$name" || return 0
  if ! {
    put calc.js "const total = base" "  *rate;" "export default total;" &&
      base_commit &&
      put calc.js "const total = base*rate;" "export default total;" &&
      head_commit
  }; then
    setup_failed "$name" "git"
    return 0
  fi
  run_prepare
  expect_needed false
  finish "$name"
}

case_removed_dockerfile_prod_comment() {
  local name="removed # comment in Dockerfile.prod and ci/app.Dockerfile: needed=true"
  begin "$name" || return 0
  if ! {
    put Dockerfile.prod "FROM alpine:3.20" "# Pin the mirror: the default one drops TLS 1.2." \
      "RUN apk add curl" &&
      put ci/app.Dockerfile "FROM alpine:3.20" "# Keep in step with Dockerfile.prod." \
        "RUN apk add jq" &&
      base_commit &&
      put Dockerfile.prod "FROM alpine:3.20" "RUN apk add curl" &&
      put ci/app.Dockerfile "FROM alpine:3.20" "RUN apk add jq" &&
      head_commit
  }; then
    setup_failed "$name" "git"
    return 0
  fi
  run_prepare
  expect_needed true
  expect_copy base Dockerfile.prod "$BASE_T"
  expect_copy head Dockerfile.prod "$HEAD_T"
  expect_manifest_line "Dockerfile.prod${TAB}changed"
  expect_manifest_line "ci/app.Dockerfile${TAB}changed"
  finish "$name"
}

case_prose_additions_only
case_changed_markdown
case_removed_py_comment
case_code_only
case_text_moved_to_new_md
case_deleted_md
case_rename_with_edits
case_over_size_cap
case_removed_shebang
case_removed_txt_line
case_removed_ts_comment
case_deleted_py_with_comments
case_removed_docstring_marker
case_removed_star_continuation
case_removed_dockerfile_prod_comment

echo "$PASSED passed, $FAILED failed"
if [ "$FAILED" -ne 0 ]; then
  exit 1
fi
