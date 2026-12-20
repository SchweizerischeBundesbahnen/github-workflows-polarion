#!/usr/bin/env bash
# shellcheck disable=SC2016
# Tests for .github/scripts/claude-result-reason.sh (#138) and for its inline
# copy in the step "State why Claude Code failed" of
# .github/workflows/reusable-claude.yml.
#
# Every case but the last two runs twice: [script] runs the script with
# `bash <path>`, as the review workflow does; [inline] runs the lines between
# the two marker lines of reusable-claude.yml, their indentation removed, under
# `bash --noprofile --norc -eo pipefail`, the flags of that step's shell. The
# next-to-last case runs that step's whole run: block, the PATH reset and the
# RESULT_FILE fallback outside the markers included, under
# `/bin/bash --noprofile --norc -e -o pipefail`, the flags the step's shell
# line carries, with RESULT_FILE empty; where jq is in neither /usr/bin nor /bin
# it prints a SKIP line and counts as neither passed nor failed, so the
# summary line, which prints no total, stays accurate. The last case checks
# that the two marked bodies are the same text.
#
# The fixtures are synthetic. The one measured failure (run 50547730252)
# logged no result text, so every error text below is invented.
set -uo pipefail

SCRIPTS_DIR=$(cd "$(dirname "$0")/.." && pwd)
REPO_ROOT=$(cd "$SCRIPTS_DIR/../.." && pwd)
SCRIPT="$SCRIPTS_DIR/claude-result-reason.sh"
SCRIPT_NAME=".github/scripts/claude-result-reason.sh"
WORKFLOW="$REPO_ROOT/.github/workflows/reusable-claude.yml"
WORKFLOW_NAME=".github/workflows/reusable-claude.yml"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/test-claude-result-reason.XXXXXX") || {
  echo "FAIL: setup (mktemp -d failed)"
  echo "0 passed, 1 failed"
  exit 1
}
trap 'rm -rf "$WORK"' EXIT

REAL_JQ=$(command -v jq) || REAL_JQ=""
if [ -z "$REAL_JQ" ]; then
  echo "FAIL: setup (jq not found on PATH)"
  echo "0 passed, 1 failed"
  exit 1
fi
# Read by the stub jq of case_extraction_fails.
export REAL_JQ

PASSED=0
FAILED=0
N=0
CASE=""
OUTF=""
RC=0
ERR=""
LABEL=""
VARIANT=""
STEP="Test step"
HEADER="=== Reason ($STEP) ==="
NO_RESULT="No result message was read; the cause is in the log of the step \"$STEP\""

pass() {
  echo "PASS: $1"
  PASSED=$((PASSED + 1))
}

fail() {
  echo "FAIL: $1 ($2)"
  FAILED=$((FAILED + 1))
}

note() {
  ERR="${ERR:+$ERR; }$LABEL$1"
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

# repeat CHAR COUNT: COUNT copies of CHAR.
repeat() {
  printf '%*s' "$2" '' | tr ' ' "$1"
}

# short TEXT: TEXT cut to 60 characters, for a failure message.
short() {
  if [ "${#1}" -gt 60 ]; then
    printf '%s...' "${1:0:60}"
  else
    printf '%s' "$1"
  fi
}

X500=$(repeat x 500)
X501=$(repeat x 501)
X600=$(repeat x 600)
Y500=$(repeat y 500)
Y501=$(repeat y 501)
Y600=$(repeat y 600)
Z500=$(repeat z 500)
Z600=$(repeat z 600)

# extract_body FILE: prints the lines between the marker lines, each with the
# begin marker's indentation removed and a trailing CR dropped. Exits 1 unless
# FILE holds exactly one begin and one end marker line, in that order, with at
# least one non-empty line between them.
extract_body() {
  awk '
    { sub(/\r$/, "") }
    /^[ \t]*# >>> claude-result-reason[ \t]*$/ {
      begins++
      if (state != 0) bad = 1
      match($0, /^[ \t]*/)
      indent = RLENGTH
      state = 1
      next
    }
    /^[ \t]*# <<< claude-result-reason[ \t]*$/ {
      ends++
      if (state != 1) bad = 1
      state = 2
      next
    }
    state == 1 {
      line = $0
      if (substr(line, 1, indent) ~ /^[ \t]*$/) line = substr(line, indent + 1)
      if (line ~ /[^ \t]/) filled++
      print line
    }
    END { if (begins != 1 || ends != 1 || bad || filled == 0) exit 1 }
  ' "$1"
}

INLINE="$WORK/inline-body.sh"
INLINE_OK=0
if [ -f "$WORKFLOW" ] && extract_body "$WORKFLOW" > "$INLINE" 2> /dev/null; then
  INLINE_OK=1
fi
INLINE_MISSING="$WORKFLOW_NAME has no single non-empty pair of the marker lines '# >>> claude-result-reason' and '# <<< claude-result-reason'"

# begin NAME: fails NAME and returns 1 where the variant under test is absent;
# otherwise starts a fresh case.
begin() {
  ERR=""
  RC=0
  LABEL=""
  if [ "$VARIANT" = script ] && [ ! -f "$SCRIPT" ]; then
    fail "$1" "MISSING BEHAVIOUR: $SCRIPT_NAME absent"
    return 1
  fi
  if [ "$VARIANT" = inline ] && [ "$INLINE_OK" -ne 1 ]; then
    fail "$1" "MISSING BEHAVIOUR: $INLINE_MISSING"
    return 1
  fi
  N=$((N + 1))
  CASE="$WORK/case$N"
  OUTF="$CASE/stdout"
  if ! mkdir -p "$CASE"; then
    setup_failed "$1" "mkdir"
    return 1
  fi
  return 0
}

# fixture NAME JQ_ARG...: writes the output of `jq -n JQ_ARG...` to
# $CASE/NAME.json.
fixture() {
  local name=$1
  shift
  "$REAL_JQ" -n "$@" > "$CASE/$name.json"
}

expect_line() {
  grep -Fxq -- "$1" "$OUTF" || note "no line '$(short "$1")'"
}

expect_contains() {
  grep -Fq -- "$1" "$OUTF" || note "no '$(short "$1")' in the output"
}

expect_absent() {
  if grep -Fq -- "$1" "$OUTF"; then
    note "'$(short "$1")' printed"
  fi
}

expect_no_command_line() {
  if grep -Eq '^[[:space:]]*::' "$OUTF"; then
    note "a line starts with ::"
  fi
}

expect_ascii() {
  local n
  n=$(LC_ALL=C tr -d '\011\012\015\040-\176' < "$OUTF" | wc -c | tr -d ' ')
  [ "$n" = 0 ] || note "$n bytes outside printable ASCII"
}

# run_reason FILE [DIR]: runs the variant under test with STEP_NAME and
# RESULT_FILE=FILE, DIR first on PATH where given; its stdout goes to $OUTF.
# Every run must exit 0 and print the heading.
run_reason() {
  local path=$PATH
  if [ -n "${2:-}" ]; then
    path="$2:$PATH"
  fi
  if [ "$VARIANT" = script ]; then
    PATH="$path" STEP_NAME="$STEP" RESULT_FILE="$1" bash "$SCRIPT" > "$OUTF" 2> "$CASE/stderr"
  else
    PATH="$path" STEP_NAME="$STEP" RESULT_FILE="$1" \
      bash --noprofile --norc -eo pipefail "$INLINE" > "$OUTF" 2> "$CASE/stderr"
  fi
  RC=$?
  if [ "$RC" -ne 0 ]; then
    note "exited $RC: $(tail -n 3 "$CASE/stderr" | tr '\n' ' ')"
  fi
  expect_line "$HEADER"
}

case_long_result() {
  local name="success, is_error true, 600-character result: result printed, cut to 500 [$VARIANT]"
  begin "$name" || return 0
  if ! fixture f --arg r "$X600" '[{type: "system", subtype: "init"},
      {type: "result", subtype: "success", is_error: true, result: $r,
       permission_denials: []}]'; then
    setup_failed "$name" "fixture"
    return 0
  fi
  run_reason "$CASE/f.json"
  expect_contains "\"result\": \"$X500\\u2026\""
  expect_absent "$X501"
  expect_absent "result_withheld"
  finish "$name"
}

case_auto_mode_denial() {
  local name="denial with auto_mode_unchecked: result withheld [$VARIANT]"
  begin "$name" || return 0
  if ! fixture f '[{type: "result", subtype: "success", is_error: true,
      result: "Invented error text: the usage limit was reached",
      permission_denials: [{tool_name: "Bash", tool_input: {command: "ls"},
                            auto_mode_unchecked: true}]}]'; then
    setup_failed "$name" "fixture"
    return 0
  fi
  run_reason "$CASE/f.json"
  expect_absent "Invented error text"
  expect_contains '"result_withheld": "'
  finish "$name"
}

case_malformed_denials() {
  local name="permission_denials not a list or with a non-object entry: result withheld [$VARIANT]"
  begin "$name" || return 0
  if ! {
    fixture notlist '[{type: "result", subtype: "success", is_error: true,
        result: "Invented error text", permission_denials: "denied"}]' &&
      fixture nonobject '[{type: "result", subtype: "success", is_error: true,
        result: "Invented error text",
        permission_denials: [{tool_name: "Read"}, "x"]}]'
  }; then
    setup_failed "$name" "fixture"
    return 0
  fi
  LABEL="not a list: "
  run_reason "$CASE/notlist.json"
  expect_absent "Invented error text"
  expect_contains '"result_withheld": "'
  LABEL="non-object entry: "
  run_reason "$CASE/nonobject.json"
  expect_absent "Invented error text"
  expect_contains '"result_withheld": "'
  LABEL=""
  finish "$name"
}

case_status_and_reason() {
  local name="error subtype: first 5 errors and api_error_status/terminal_reason, strings cut to 500, numbers as they are [$VARIANT]"
  begin "$name" || return 0
  if ! {
    fixture numeric --arg e "$X600" '[{type: "result",
        subtype: "error_during_execution", is_error: true,
        errors: [$e, "Invented error two", "Invented error three",
                 "Invented error four", "Invented error five",
                 "Invented error six", "Invented error seven"],
        api_error_status: 429, terminal_reason: "blocking_limit"}]' &&
      fixture longstatus --arg s "$Y600" '[{type: "result", subtype: "success",
        is_error: true, api_error_status: $s}]'
  }; then
    setup_failed "$name" "fixture"
    return 0
  fi
  LABEL="error subtype: "
  run_reason "$CASE/numeric.json"
  expect_contains '"api_error_status": 429'
  expect_contains '"terminal_reason": "blocking_limit"'
  expect_contains "\"$X500\\u2026\""
  expect_absent "$X501"
  expect_contains "Invented error five"
  expect_absent "Invented error six"
  LABEL="string api_error_status: "
  run_reason "$CASE/longstatus.json"
  expect_contains "\"api_error_status\": \"$Y500\\u2026\""
  expect_absent "$Y501"
  LABEL=""
  finish "$name"
}

case_success_not_error() {
  local name="success with is_error false: one line, no field [$VARIANT]"
  begin "$name" || return 0
  if ! fixture f '[{type: "result", subtype: "success", is_error: false,
      errors: ["Invented error text"], api_error_status: 200,
      terminal_reason: "completed"}]'; then
    setup_failed "$name" "fixture"
    return 0
  fi
  run_reason "$CASE/f.json"
  expect_line "The result is a success without result text; nothing to print"
  expect_absent "Invented error text"
  expect_absent "api_error_status"
  expect_absent "terminal_reason"
  finish "$name"
}

case_long_subtype() {
  local name="600-character subtype without error text: subtype cut to 500 [$VARIANT]"
  begin "$name" || return 0
  if ! fixture f --arg s "$Z600" '[{type: "result", subtype: $s, is_error: true}]'; then
    setup_failed "$name" "fixture"
    return 0
  fi
  run_reason "$CASE/f.json"
  expect_line "The result carries no error text (subtype: \"$Z500\\u2026\")"
  finish "$name"
}

case_no_result_message() {
  local name="no result message (empty path, missing, empty, non-JSON, no result entry): says so, names the step [$VARIANT]"
  begin "$name" || return 0
  if ! {
    : > "$CASE/empty.json" &&
      printf 'not JSON\n' > "$CASE/text.json" &&
      fixture noresult '[{type: "system", subtype: "init"}, {type: "assistant"}]'
  }; then
    setup_failed "$name" "fixture"
    return 0
  fi
  LABEL="empty path: "
  run_reason ""
  expect_line "$NO_RESULT"
  LABEL="missing file: "
  run_reason "$CASE/missing.json"
  expect_line "$NO_RESULT"
  LABEL="empty file: "
  run_reason "$CASE/empty.json"
  expect_line "$NO_RESULT"
  LABEL="non-JSON: "
  run_reason "$CASE/text.json"
  expect_line "$NO_RESULT"
  LABEL="no result entry: "
  run_reason "$CASE/noresult.json"
  expect_line "$NO_RESULT"
  LABEL=""
  finish "$name"
}

case_workflow_command() {
  local name="workflow command and non-ASCII in result: no line starts with ::, output is ASCII [$VARIANT]"
  local text
  begin "$name" || return 0
  text=$(printf 'Invented line one\n::error::x\nGr\303\274\303\237e \342\234\223')
  if ! fixture f --arg r "$text" '[{type: "result", subtype: "success",
      is_error: true, result: $r}]'; then
    setup_failed "$name" "fixture"
    return 0
  fi
  run_reason "$CASE/f.json"
  expect_no_command_line
  expect_ascii
  expect_contains '\n::error::x'
  expect_contains 'Gr\u00fc\u00dfe \u2713'
  finish "$name"
}

case_extraction_fails() {
  local name="jq fails on the extraction: says it could not be extracted, exits 0 [$VARIANT]"
  begin "$name" || return 0
  if ! mkdir -p "$CASE/bin"; then
    setup_failed "$name" "mkdir"
    return 0
  fi
  cat > "$CASE/bin/jq" <<'STUB'
#!/bin/sh
# Fails the call whose filter builds result_withheld; runs every other call.
for a in "$@"; do
  case "$a" in *result_withheld*) exit 5 ;; esac
done
exec "$REAL_JQ" "$@"
STUB
  if ! {
    chmod +x "$CASE/bin/jq" &&
      fixture f '[{type: "result", subtype: "success", is_error: true,
        result: "Invented error text"}]'
  }; then
    setup_failed "$name" "stub or fixture"
    return 0
  fi
  run_reason "$CASE/f.json" "$CASE/bin"
  expect_line "The reason could not be extracted from the result message"
  expect_absent "Invented error text"
  finish "$name"
}

case_parity() {
  local name="parity: marked body of $SCRIPT_NAME equals the one in $WORKFLOW_NAME"
  ERR=""
  LABEL=""
  if [ ! -f "$SCRIPT" ]; then
    fail "$name" "MISSING BEHAVIOUR: $SCRIPT_NAME absent"
    return 0
  fi
  if ! extract_body "$SCRIPT" > "$WORK/script-body.sh" 2> /dev/null; then
    fail "$name" "MISSING BEHAVIOUR: $SCRIPT_NAME has no single non-empty pair of the marker lines"
    return 0
  fi
  if [ "$INLINE_OK" -ne 1 ]; then
    fail "$name" "MISSING BEHAVIOUR: $INLINE_MISSING"
    return 0
  fi
  if [ "$(cat "$WORK/script-body.sh")" != "$(cat "$INLINE")" ]; then
    note "the bodies differ: $(diff "$WORK/script-body.sh" "$INLINE" | head -n 4 | tr '\n' ' ' | cut -c1-300)"
  fi
  finish "$name"
}

STEP_TITLE="State why Claude Code failed"

# extract_run_block FILE STEP: prints the `run: |` block of the step named
# STEP, with the indentation of the block's first non-empty line removed and a
# trailing CR dropped. Exits 1 where FILE has no such step, the step has no
# `run: |` line, or the block has no non-empty line.
extract_run_block() {
  awk -v step="$2" '
    { sub(/\r$/, "") }
    state == 0 {
      if ($0 ~ /^[ \t]*- name:/) {
        name = $0
        sub(/^[ \t]*- name:[ \t]*/, "", name)
        sub(/[ \t]+$/, "", name)
        if (name == step) {
          match($0, /^[ \t]*/)
          stepindent = RLENGTH
          state = 1
        }
      }
      next
    }
    {
      match($0, /^[ \t]*/)
      indent = RLENGTH
      filledline = ($0 ~ /[^ \t]/)
    }
    state == 1 {
      if (filledline && indent <= stepindent) exit
      if ($0 ~ /^[ \t]*run:[ \t]*\|[ \t]*$/) {
        runindent = indent
        state = 2
      }
      next
    }
    state == 2 {
      if (!filledline) { print ""; next }
      if (indent <= runindent) exit
      if (bodyindent == 0) bodyindent = indent
      line = $0
      if (substr(line, 1, bodyindent) ~ /^[ \t]*$/) line = substr(line, bodyindent + 1)
      filled++
      print line
    }
    END { if (filled == 0) exit 1 }
  ' "$1"
}

case_step_run_block() {
  local name="run block of \"$STEP_TITLE\": empty RESULT_FILE reads \$RUNNER_TEMP/claude-execution-output.json, jq from /usr/bin or /bin"
  local text="Invented error text: the step fallback was read"
  local block temp
  ERR=""
  RC=0
  LABEL=""
  N=$((N + 1))
  CASE="$WORK/case$N"
  OUTF="$CASE/stdout"
  block="$CASE/run-block.sh"
  temp="$CASE/runner-temp"
  if ! mkdir -p "$temp" "$CASE/bin"; then
    setup_failed "$name" "mkdir"
    return 0
  fi
  if [ ! -f "$WORKFLOW" ] || ! extract_run_block "$WORKFLOW" "$STEP_TITLE" > "$block" 2> /dev/null; then
    fail "$name" "MISSING BEHAVIOUR: $WORKFLOW_NAME has no step \"$STEP_TITLE\" with a non-empty run: | block"
    return 0
  fi
  if [ ! -x /usr/bin/jq ] && [ ! -x /bin/jq ]; then
    echo "SKIP: $name (jq not in /usr/bin or /bin)"
    return 0
  fi
  # A failing jq first on the PATH the step inherits: the step's PATH reset
  # must bypass it. It marks that it ran with a builtin, needing no PATH.
  if ! {
    printf '#!/bin/sh\n: > "$0.ran"\nexit 7\n' > "$CASE/bin/jq" &&
      chmod +x "$CASE/bin/jq" &&
      "$REAL_JQ" -n --arg r "$text" '[{type: "system", subtype: "init"},
        {type: "result", subtype: "success", is_error: true, result: $r}]' \
        > "$temp/claude-execution-output.json"
  }; then
    setup_failed "$name" "stub or fixture"
    return 0
  fi
  PATH="$CASE/bin:$PATH" STEP_NAME="$STEP" RESULT_FILE="" RUNNER_TEMP="$temp" \
    /bin/bash --noprofile --norc -e -o pipefail "$block" > "$OUTF" 2> "$CASE/stderr"
  RC=$?
  if [ "$RC" -ne 0 ]; then
    note "exited $RC: $(tail -n 3 "$CASE/stderr" | tr '\n' ' ')"
  fi
  expect_line "$HEADER"
  expect_contains "$text"
  if [ -e "$CASE/bin/jq.ran" ]; then
    note "the jq first on the inherited PATH ran"
  fi
  finish "$name"
}

for VARIANT in script inline; do
  case_long_result
  case_auto_mode_denial
  case_malformed_denials
  case_status_and_reason
  case_success_not_error
  case_long_subtype
  case_no_result_message
  case_workflow_command
  case_extraction_fails
done
case_step_run_block
case_parity

echo "$PASSED passed, $FAILED failed"
if [ "$FAILED" -ne 0 ]; then
  exit 1
fi
