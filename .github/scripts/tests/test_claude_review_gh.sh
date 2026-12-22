#!/usr/bin/env bash
# Tests for .github/scripts/claude-review-gh.sh, the wrapper through which the
# Claude review step makes its gh calls (issue #133, part 2). A stub gh placed
# first on PATH records each call's arguments, one per line, and its stdin.
#
# Run: bash .github/scripts/tests/test_claude_review_gh.sh
set -uo pipefail

SCRIPTS_DIR=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT="$SCRIPTS_DIR/claude-review-gh.sh"
SCRIPT_REL=.github/scripts/claude-review-gh.sh

WORK=$(mktemp -d "${TMPDIR:-/tmp}/test-claude-review-gh.XXXXXX") || {
  echo "FAIL: setup (mktemp -d failed)"
  echo "0 passed, 1 failed"
  exit 1
}
trap 'rm -rf "$WORK"' EXIT

TOOLS="$WORK/tools"
LOG="$WORK/log"
THREADS="$WORK/classified-threads.json"
BODY="$WORK/body"
EMPTY="$WORK/empty"
REPO_PATH=repos/octo-org/octo-repo

# shellcheck disable=SC2016
RESOLVE_QUERY='mutation($id: ID!) { resolveReviewThread(input: {threadId: $id}) { thread { isResolved } } }'
# shellcheck disable=SC2016
MINIMIZE_QUERY='mutation($id: ID!) { minimizeComment(input: {subjectId: $id, classifier: OUTDATED}) { minimizedComment { isMinimized } } }'

mkdir -p "$WORK/bin"
cat >"$WORK/bin/gh" <<'STUB'
#!/usr/bin/env bash
# Stub gh: counts calls and records the last call's arguments, one per line,
# and its stdin.
log=${STUB_LOG_DIR:?STUB_LOG_DIR unset}
n=0
if [ -f "$log/calls" ]; then n=$(cat "$log/calls"); fi
printf '%s\n' "$((n + 1))" >"$log/calls"
: >"$log/argv"
for arg in "$@"; do printf '%s\n' "$arg" >>"$log/argv"; done
cat >"$log/stdin"
exit 0
STUB
chmod +x "$WORK/bin/gh"
PATH="$WORK/bin:$PATH"
export PATH
STUB_LOG_DIR="$LOG"
export STUB_LOG_DIR
: >"$EMPTY"

write_conf() {
  printf '%s\n' "$@" >"$TOOLS/claude-review-gh.conf"
}

setup_case() {
  rm -rf "$TOOLS" "$LOG"
  mkdir -p "$TOOLS" "$LOG"
  cp "$SCRIPT" "$TOOLS/claude-review-gh"
  write_conf "REPO=octo-org/octo-repo" "PR=42" "THREADS_JSON=$THREADS"
  cat >"$THREADS" <<'JSON'
{
  "claude_threads": [
    {"thread_id": "PRRT_claude1", "comment_id": 1001, "node_id": "PRRC_claude1",
     "is_resolved": false, "path": "a.py", "line": 1, "body": "claude finding",
     "author_login": "claude", "author_type": "Bot", "category": "claude"}
  ],
  "bot_threads": [
    {"thread_id": "PRRT_bot1", "comment_id": 2002, "node_id": "PRRC_bot1",
     "is_resolved": false, "path": "b.py", "line": 2, "body": "bot finding",
     "author_login": "copilot-pull-request-reviewer", "author_type": "Bot", "category": "bot"},
    {"thread_id": "PRRT_botnull", "comment_id": null, "node_id": null,
     "is_resolved": false, "path": "b.py", "line": 3, "body": "bot finding",
     "author_login": "greptile-apps", "author_type": "Bot", "category": "bot"}
  ],
  "human_threads": [
    {"thread_id": "PRRT_human1", "comment_id": 3003, "node_id": "PRRC_human1",
     "is_resolved": false, "path": "c.py", "line": 4, "body": "human remark",
     "author_login": "reviewer", "author_type": "User", "category": "human"}
  ],
  "pr_author_threads": [
    {"thread_id": "PRRT_author1", "comment_id": 4004, "node_id": "PRRC_author1",
     "is_resolved": false, "path": "d.py", "line": 5, "body": "author note",
     "author_login": "author", "author_type": "User", "category": "pr_author"}
  ]
}
JSON
}

body_file() {
  printf '%s\n' "$@" >"$BODY"
}

# run_wrapper STDIN_FILE [ARG...]: runs the wrapper, sets rc.
run_wrapper() {
  input=$1
  shift
  rm -f "$LOG/calls" "$LOG/argv" "$LOG/stdin"
  bash "$TOOLS/claude-review-gh" ${1+"$@"} <"$input" >"$LOG/out" 2>"$LOG/err"
  rc=$?
}

flat() {
  if [ -f "$1" ]; then tr '\n' '|' <"$1"; fi
}

# expect_called_with ARG...: exit 0, gh called once with exactly these arguments.
expect_called_with() {
  if [ "$rc" -ne 0 ]; then
    detail="exit $rc, stderr: $(flat "$LOG/err")"
    return 1
  fi
  if [ ! -f "$LOG/calls" ] || [ "$(cat "$LOG/calls")" != 1 ]; then
    detail="gh was not called exactly once"
    return 1
  fi
  printf '%s\n' "$@" >"$LOG/expected"
  if ! cmp -s "$LOG/expected" "$LOG/argv"; then
    detail="gh argv was [$(flat "$LOG/argv")], expected [$(flat "$LOG/expected")]"
    return 1
  fi
  return 0
}

# expect_stdin FILE: gh's stdin equals FILE byte for byte.
expect_stdin() {
  if [ ! -f "$LOG/stdin" ] || ! cmp -s "$1" "$LOG/stdin"; then
    detail="gh stdin was [$(flat "$LOG/stdin")], expected [$(flat "$1")]"
    return 1
  fi
  return 0
}

# expect_refused LABEL: gh not called, non-zero exit, message on stderr.
expect_refused() {
  if [ -f "$LOG/calls" ]; then
    detail="$1: gh was called with [$(flat "$LOG/argv")]"
    return 1
  fi
  if [ "$rc" -eq 0 ]; then
    detail="$1: exit 0"
    return 1
  fi
  if [ ! -s "$LOG/err" ]; then
    detail="$1: no message on stderr"
    return 1
  fi
  return 0
}

case_reply_argv() {
  body_file 'Fixed - this issue has been addressed in the current code.'
  run_wrapper "$BODY" reply 2002
  expect_called_with api --method POST "$REPO_PATH/pulls/42/comments/2002/replies" -f \
    "body=Fixed - this issue has been addressed in the current code."
}

case_reply_allowed_on_claude_and_human_threads() {
  body_file 'Thanks'
  for id in 1001 3003; do
    run_wrapper "$BODY" reply "$id"
    expect_called_with api --method POST "$REPO_PATH/pulls/42/comments/$id/replies" -f "body=Thanks" ||
      { detail="reply $id: $detail"; return 1; }
  done
  return 0
}

case_resolve_argv() {
  for id in PRRT_claude1 PRRT_bot1 PRRT_botnull PRRT_human1; do
    run_wrapper /dev/null resolve "$id"
    expect_called_with api graphql -f "query=$RESOLVE_QUERY" -f "id=$id" ||
      { detail="resolve $id: $detail"; return 1; }
  done
  return 0
}

case_minimize_argv() {
  for id in PRRC_claude1 PRRC_bot1; do
    run_wrapper /dev/null minimize "$id"
    expect_called_with api graphql -f "query=$MINIMIZE_QUERY" -f "id=$id" ||
      { detail="minimize $id: $detail"; return 1; }
  done
  return 0
}

case_review_argv_and_stdin() {
  body_file '## Claude Code Review Summary' '' 'No issues found.'
  run_wrapper "$BODY" review
  expect_called_with pr review 42 --repo octo-org/octo-repo --comment --body-file - || return 1
  expect_stdin "$BODY"
}

# check_body_unchanged TEXT: TEXT reaches gh unchanged through reply and review.
check_body_unchanged() {
  body_file "$1"
  run_wrapper "$BODY" reply 2002
  expect_called_with api --method POST "$REPO_PATH/pulls/42/comments/2002/replies" -f "body=$1" ||
    { detail="reply: $detail"; return 1; }
  run_wrapper "$BODY" review
  expect_called_with pr review 42 --repo octo-org/octo-repo --comment --body-file - ||
    { detail="review: $detail"; return 1; }
  expect_stdin "$BODY" || { detail="review: $detail"; return 1; }
  return 0
}

case_body_starting_with_at_unchanged() {
  check_body_unchanged '@/etc/passwd is not a file reference here'
}

case_body_with_backticks_and_dollar_unchanged() {
  # shellcheck disable=SC2016
  check_body_unchanged 'Run `id` and $(id) with ${HOME} and $HOME unexpanded'
}

case_body_starting_with_dash_unchanged() {
  check_body_unchanged '--approve -X DELETE stays text'
}

case_reply_refuses_unknown_comment_id() {
  body_file 'text'
  run_wrapper "$BODY" reply 9999
  expect_refused 'reply 9999'
}

case_refuses_pr_author_thread() {
  body_file 'text'
  run_wrapper "$BODY" reply 4004
  expect_refused 'reply 4004 (pr_author)' || return 1
  run_wrapper /dev/null resolve PRRT_author1
  expect_refused 'resolve PRRT_author1 (pr_author)' || return 1
  run_wrapper /dev/null minimize PRRC_author1
  expect_refused 'minimize PRRC_author1 (pr_author)'
}

case_reply_refuses_null_comment_id() {
  body_file 'text'
  run_wrapper "$BODY" reply null
  expect_refused 'reply null' || return 1
  run_wrapper "$BODY" reply ''
  expect_refused 'reply ""'
}

case_reply_refuses_non_numeric_id() {
  body_file 'text'
  for id in 2002x ' 2002' -2002 '2002/../../issues/1' PRRC_bot1; do
    run_wrapper "$BODY" reply "$id"
    expect_refused "reply '$id'" || return 1
  done
  return 0
}

case_ids_compared_as_exact_strings() {
  body_file 'text'
  run_wrapper "$BODY" reply 02002
  expect_refused 'reply 02002' || return 1
  run_wrapper /dev/null resolve prrt_bot1
  expect_refused 'resolve prrt_bot1' || return 1
  run_wrapper /dev/null resolve 'PRRT_bot1") { x }'
  expect_refused 'resolve with quote' || return 1
  run_wrapper /dev/null minimize 'PRRC_bot1 '
  expect_refused 'minimize with trailing space'
}

case_minimize_refuses_human_node_id() {
  run_wrapper /dev/null minimize PRRC_human1
  expect_refused 'minimize PRRC_human1'
}

case_minimize_refuses_null_node_id() {
  run_wrapper /dev/null minimize null
  expect_refused 'minimize null'
}

case_refuses_extra_arguments() {
  body_file 'text'
  run_wrapper "$BODY" reply 2002 extra
  expect_refused 'reply 2002 extra' || return 1
  run_wrapper /dev/null resolve PRRT_bot1 extra
  expect_refused 'resolve PRRT_bot1 extra' || return 1
  run_wrapper /dev/null minimize PRRC_bot1 extra
  expect_refused 'minimize PRRC_bot1 extra' || return 1
  run_wrapper "$BODY" review --approve
  expect_refused 'review --approve' || return 1
  run_wrapper /dev/null reply
  expect_refused 'reply without id' || return 1
  run_wrapper /dev/null resolve
  expect_refused 'resolve without id'
}

case_refuses_unknown_verb() {
  for verb in delete api edit-comment --help; do
    run_wrapper /dev/null "$verb" 2002
    expect_refused "verb $verb" || return 1
  done
  run_wrapper /dev/null copilot-status
  expect_refused 'copilot-status' || return 1
  return 0
}

case_refuses_no_verb() {
  run_wrapper /dev/null
  expect_refused 'no verb'
}

case_refuses_empty_body() {
  run_wrapper "$EMPTY" reply 2002
  expect_refused 'reply with empty stdin' || return 1
  run_wrapper "$EMPTY" review
  expect_refused 'review with empty stdin' || return 1
  printf '   \n\n' >"$BODY"
  run_wrapper "$BODY" review
  expect_refused 'review with blank stdin'
}

# Every credential below is made up and built at run time, so that no secret
# scanner reports this file.

# letters N: N letters A.
letters() {
  printf '%*s' "$1" '' | tr ' ' A
}

# jwt HEADER PAYLOAD SIGNATURE: the shape of a JWT; each argument is the number
# of letters in that segment, not counting the "eyJ" of the first two.
jwt() {
  printf 'eyJ%s.eyJ%s.%s' "$(letters "$1")" "$(letters "$2")" "$(letters "$3")"
}

# basic_value TEXT: the value that actions/checkout stores for the token TEXT.
basic_value() {
  printf 'x-access-token:%s' "$1" | base64 | tr -d '\n'
}

# expect_credential_refused LABEL: refused with exit status 2, and because of
# the credential rather than for another reason.
expect_credential_refused() {
  expect_refused "$1" || return 1
  if [ "$rc" -ne 2 ]; then
    detail="$1: exit $rc, expected 2"
    return 1
  fi
  if ! grep -q 'shaped like a credential' "$LOG/err"; then
    detail="$1: refused for another reason: $(flat "$LOG/err")"
    return 1
  fi
  return 0
}

# check_body_file_refused LABEL: reply and review both refuse the body in $BODY.
check_body_file_refused() {
  run_wrapper "$BODY" reply 2002
  expect_credential_refused "reply, $1" || return 1
  run_wrapper "$BODY" review
  expect_credential_refused "review, $1"
}

# check_credential_refused LABEL TEXT
check_credential_refused() {
  body_file "$2"
  check_body_file_refused "$1"
}

case_refuses_body_with_credential() {
  check_credential_refused 'legacy GitHub token' "ghs_$(letters 36)" || return 1
  check_credential_refused 'current GitHub token' "ghs_123456_$(jwt 17 200 200)" || return 1
  check_credential_refused 'current GitHub token with a long application id' \
    "ghs_123456789012_$(jwt 17 200 200)" || return 1
  check_credential_refused 'Claude token' "sk-ant-oat01-$(letters 40)" || return 1
  check_credential_refused 'Claude API key' "sk-ant-api03-$(letters 40)" || return 1
  check_credential_refused 'basic value' "AUTHORIZATION: basic $(basic_value "ghs_$(letters 36)")" || return 1
  check_credential_refused 'wrapped basic value' \
    "$(basic_value "ghs_123456_$(jwt 17 200 200)" | fold -w 76)" || return 1
  check_credential_refused 'token after a letter' "xghs_$(letters 36)" || return 1
  check_credential_refused 'token in a remote URL on the third line' \
    "$(printf '%s\n' 'The configuration reads:' '' \
      "url = https://x-access-token:ghs_$(letters 36)@github.com/octo-org/octo-repo.git")"
}

case_refuses_bare_jwt() {
  check_credential_refused 'JWT alone' "$(jwt 17 200 200)" || return 1
  check_credential_refused 'JWT inside a sentence' "The value is \`$(jwt 17 200 200)\`, as read."
}

case_refuses_basic_value_with_plus_and_slash() {
  # These six characters encode to groups that hold "+" and "/".
  value=$(basic_value ">>>???$(letters 40)")
  start=$(printf '%s' "$value" | cut -c 21-50)
  case $start in
    *+*/*) ;;
    *) detail="the made-up value lacks + or /: $start"; return 1 ;;
  esac
  check_credential_refused 'basic value with + and /' "$value"
}

case_refuses_credential_escaped_for_markdown() {
  # Markdown renders each of these without its backslashes.
  check_credential_refused 'escaped GitHub token' "ghs\\_$(letters 36)" || return 1
  check_credential_refused 'escaped Claude token' "sk\\-ant\\-oat01\\-$(letters 40)" || return 1
  check_credential_refused 'escaped JWT' "$(jwt 17 40 40 | sed 's/[.]/\\./g')"
}

case_refuses_credential_beside_odd_bytes() {
  printf 'text \377 ghs_%s\377\n' "$(letters 36)" >"$BODY"
  check_body_file_refused 'bytes that are not UTF-8' || return 1
  # The shell drops a NUL, so the posted text would hold the whole token.
  printf 'text ghs_\000%s\n' "$(letters 36)" >"$BODY"
  check_body_file_refused 'NUL inside the token'
}

case_credential_length_boundary() {
  for prefix in ghs_ sk-ant-oat01- "$(basic_value '')"; do
    check_body_unchanged "$prefix$(letters 29)" ||
      { detail="29 characters after $prefix: $detail"; return 1; }
    check_credential_refused "30 characters after $prefix" "$prefix$(letters 30)" || return 1
  done
  return 0
}

case_jwt_segment_boundary() {
  for lengths in '9 40 40' '40 9 40' '40 40 9'; do
    # Three numbers, split on purpose.
    # shellcheck disable=SC2086
    check_body_unchanged "$(jwt $lengths)" || { detail="JWT of $lengths: $detail"; return 1; }
  done
  for lengths in '10 40 40' '40 10 40' '40 40 10'; do
    # shellcheck disable=SC2086
    check_credential_refused "JWT of $lengths" "$(jwt $lengths)" || return 1
  done
  return 0
}

case_credential_refusal_does_not_print_it() {
  for value in "ghs_$(letters 36)" "sk-ant-oat01-$(letters 40)" "$(jwt 17 40 40)"; do
    body_file "$value"
    for verb in 'reply 2002' review; do
      # A verb and its argument, split on purpose.
      # shellcheck disable=SC2086
      run_wrapper "$BODY" $verb
      expect_credential_refused "$verb" || return 1
      if grep -q "$(letters 8)" "$LOG/err" "$LOG/out"; then
        detail="$verb: the refusal prints the credential"
        return 1
      fi
    done
  done
  return 0
}

case_body_discussing_credentials_unchanged() {
  # Read from a file: bash 3.2 misparses a here-document inside $(...).
  cat >"$WORK/discussion" <<'TEXT'
## Claude Code Review Summary

The prefixes `ghs_`, `ghs\_`, `sk-ant-`, `sk-ant-oat01-` and `eC1hY2Nlc3MtdG9rZW46`.
The formats `ghs_APPID_JWT` and `ghs\_APPID\_JWT`, and `eyJ` as the start of a JWT.
Elided: `ghs_12345_eyJ...`, `ghs_123456_eyJhbGciOiJSUzI1NiJ9...`, `eyJhbGciOiJSUzI1NiJ9.eyJ...`.
Elided after a whole JWT header: `ghs_123456_eyJhbGciOiJSUzI1NiIsInR5cCI6IkpXVCJ9...`.
Patterns: `ghs_[A-Za-z0-9]{36}\b` and `/sk-ant-[A-Za-z0-9_-]{20,}/g`.
ghs_[A-Za-z0-9]{30}|sk-ant-[a-z]+[0-9]+-[A-Za-z0-9_-]{30}|eyJ[A-Za-z0-9_-]{10,}[.]eyJ[A-Za-z0-9_-]{10,}[.][A-Za-z0-9_-]{10,}|eC1hY2Nlc3MtdG9rZW46[A-Za-z0-9+/]{30}
The URL `https://x-access-token:${githubToken}@github.com/octo-org/octo-repo.git`.
Redacted: `[REDACTED_GITHUB_TOKEN]` and `AUTHORIZATION: basic ***`.
The commit 0123456789abcdef0123456789abcdef01234567 and the thread PRRT_kwDOABCDEF4ABCDEFGHIJKLMNOP.
| docs/task-ant-migration/build-properties.example.xml | moved |
| docs/task-ant-migration-guide-for-polarion-extensions.md | added |
| docs/task-ant-migration-guide-for-maintainers-of-polarion-extensions.md | added |
The test `test_container_weighs_less_than_the_configured_maximum` fails.
TEXT
  check_body_unchanged "$(cat "$WORK/discussion")"
}

case_refuses_conf_missing_repo() {
  write_conf "PR=42" "THREADS_JSON=$THREADS"
  body_file 'text'
  run_wrapper "$BODY" reply 2002
  expect_refused 'reply without REPO'
}

case_conf_parsed_not_sourced() {
  write_conf "# comment line" "FOO=bar" "X=\$(touch $WORK/pwned1)" "touch $WORK/pwned2" \
    "REPO=octo-org/octo-repo" "PR=42" "THREADS_JSON=$THREADS"
  body_file 'text'
  run_wrapper "$BODY" reply 2002
  expect_called_with api --method POST "$REPO_PATH/pulls/42/comments/2002/replies" -f "body=text" || return 1
  if [ -e "$WORK/pwned1" ] || [ -e "$WORK/pwned2" ]; then
    detail="the conf was executed"
    return 1
  fi
  return 0
}

case_environment_does_not_override_conf() {
  printf '%s\n' '{"claude_threads": [{"thread_id": "PRRT_evil", "comment_id": 9999, "node_id": "PRRC_evil"}]}' \
    >"$WORK/evil.json"
  body_file 'text'
  REPO=evil/repo PR=7 THREADS_JSON="$WORK/evil.json"
  export REPO PR THREADS_JSON
  run_wrapper "$BODY" reply 9999
  expect_refused 'reply 9999 from THREADS_JSON in the environment' || { unset REPO PR THREADS_JSON; return 1; }
  run_wrapper "$BODY" reply 2002
  expect_called_with api --method POST "$REPO_PATH/pulls/42/comments/2002/replies" -f "body=text" ||
    { unset REPO PR THREADS_JSON; return 1; }
  unset REPO PR THREADS_JSON
  return 0
}

passed=0
failed=0
current=''
detail=''
rc=0

# begin_case NAME: returns 1, recording the failure, when the script is absent.
begin_case() {
  current=$1
  detail=''
  if [ ! -f "$SCRIPT" ]; then
    printf 'FAIL: %s (MISSING BEHAVIOUR: %s absent)\n' "$current" "$SCRIPT_REL"
    failed=$((failed + 1))
    return 1
  fi
  setup_case
  return 0
}

# end_case STATUS
end_case() {
  if [ "$1" -eq 0 ]; then
    printf 'PASS: %s\n' "$current"
    passed=$((passed + 1))
  else
    printf 'FAIL: %s (%s)\n' "$current" "${detail:-assertion failed}"
    failed=$((failed + 1))
  fi
}

if begin_case reply_argv; then case_reply_argv; end_case $?; fi
if begin_case reply_allowed_on_claude_and_human_threads; then case_reply_allowed_on_claude_and_human_threads; end_case $?; fi
if begin_case resolve_argv; then case_resolve_argv; end_case $?; fi
if begin_case minimize_argv; then case_minimize_argv; end_case $?; fi
if begin_case review_argv_and_stdin; then case_review_argv_and_stdin; end_case $?; fi
if begin_case body_starting_with_at_unchanged; then case_body_starting_with_at_unchanged; end_case $?; fi
if begin_case body_with_backticks_and_dollar_unchanged; then case_body_with_backticks_and_dollar_unchanged; end_case $?; fi
if begin_case body_starting_with_dash_unchanged; then case_body_starting_with_dash_unchanged; end_case $?; fi
if begin_case reply_refuses_unknown_comment_id; then case_reply_refuses_unknown_comment_id; end_case $?; fi
if begin_case refuses_pr_author_thread; then case_refuses_pr_author_thread; end_case $?; fi
if begin_case reply_refuses_null_comment_id; then case_reply_refuses_null_comment_id; end_case $?; fi
if begin_case reply_refuses_non_numeric_id; then case_reply_refuses_non_numeric_id; end_case $?; fi
if begin_case ids_compared_as_exact_strings; then case_ids_compared_as_exact_strings; end_case $?; fi
if begin_case minimize_refuses_human_node_id; then case_minimize_refuses_human_node_id; end_case $?; fi
if begin_case minimize_refuses_null_node_id; then case_minimize_refuses_null_node_id; end_case $?; fi
if begin_case refuses_extra_arguments; then case_refuses_extra_arguments; end_case $?; fi
if begin_case refuses_unknown_verb; then case_refuses_unknown_verb; end_case $?; fi
if begin_case refuses_no_verb; then case_refuses_no_verb; end_case $?; fi
if begin_case refuses_empty_body; then case_refuses_empty_body; end_case $?; fi
if begin_case refuses_body_with_credential; then case_refuses_body_with_credential; end_case $?; fi
if begin_case refuses_bare_jwt; then case_refuses_bare_jwt; end_case $?; fi
if begin_case refuses_basic_value_with_plus_and_slash; then case_refuses_basic_value_with_plus_and_slash; end_case $?; fi
if begin_case refuses_credential_escaped_for_markdown; then case_refuses_credential_escaped_for_markdown; end_case $?; fi
if begin_case refuses_credential_beside_odd_bytes; then case_refuses_credential_beside_odd_bytes; end_case $?; fi
if begin_case credential_length_boundary; then case_credential_length_boundary; end_case $?; fi
if begin_case jwt_segment_boundary; then case_jwt_segment_boundary; end_case $?; fi
if begin_case credential_refusal_does_not_print_it; then case_credential_refusal_does_not_print_it; end_case $?; fi
if begin_case body_discussing_credentials_unchanged; then case_body_discussing_credentials_unchanged; end_case $?; fi
if begin_case refuses_conf_missing_repo; then case_refuses_conf_missing_repo; end_case $?; fi
if begin_case conf_parsed_not_sourced; then case_conf_parsed_not_sourced; end_case $?; fi
if begin_case environment_does_not_override_conf; then case_environment_does_not_override_conf; end_case $?; fi

printf '%s passed, %s failed\n' "$passed" "$failed"
if [ "$failed" -ne 0 ]; then
  exit 1
fi
exit 0
