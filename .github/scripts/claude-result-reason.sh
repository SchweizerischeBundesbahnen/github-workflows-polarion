#!/usr/bin/env bash
# States why a claude-code-action step returned an error result, so that a
# usage limit, an authentication failure and other errors can be told apart
# without a rerun (#138).
#
# Inputs, from the environment:
#   STEP_NAME    the name of the action step, used in the heading and messages
#   RESULT_FILE  the step's execution file, a JSON array of SDK messages, or
#                empty; an empty path, or a file that is missing, empty or
#                unreadable or holds no "result" message, is reported as such
#
# Prints "=== Reason (<STEP_NAME>) ===" and one of: that no result message was
# read; that the result is a success and not an error (its result may hold
# the session's final text, so no field is printed); that the reason could not
# be extracted; that the result carries no error text, with its subtype; or the
# bounded reason object. Run it with `bash <path>`: it needs no execute bit.
# It always exits 0, so that it can never skip the caller's ::error.
#
# Per the claude-agent-sdk version the pinned action requires: an error
# subtype carries errors, which the action also logs; subtype success carries
# result and may carry api_error_status; both may carry terminal_reason, an
# enum such as blocking_limit. result is printed only for subtype success with is_error
# exactly true, the one case in which the SDK documents it as error text; any
# other result carrying one, is_error absent included, may hold the session's
# final text. Even then, where permission_denials lists a denial carrying
# auto_mode_unchecked, result is the final assistant text, so it is withheld.
# A permission_denials that is present but not a list, or an entry of it that
# is not an object, cannot show the absence of that marker, so it withholds
# too. Every printed value is bounded: result, each of the first 5 errors, any
# string or non-scalar api_error_status or terminal_reason, and the subtype
# where nothing else is printed, are cut to 500 characters and marked where
# cut, the same class of exposure as the 300 characters of tool input the
# review workflow prints for a failed run; numbers and booleans are printed as
# they are, and empty values are left out. The reason is printed as JSON, whose
# escaping keeps every string on one line, so no part of the text can start a
# line the runner reads as a workflow command; -a also escapes non-ASCII
# characters. A failure to extract is reported as such rather than as a result
# without error text. On a malformed execution file, jq's own error line
# reaches the log on stderr; it starts with `jq:` or `parse error`, never with
# `::`.
#
# The lines between the two marker lines below are copied verbatim into the
# step "State why Claude Code failed" of .github/workflows/reusable-claude.yml,
# which runs them inline (see docs/claude-code.md).
# tests/test_claude_result_reason.sh runs its cases against both copies and
# fails where the two differ, so change both together.
# >>> claude-result-reason
set +e
step="${STEP_NAME:-the action step}"
# The last "result" message of the execution file; '{}' where the path is
# empty or the file is missing, empty or unreadable, or holds no such message.
result='{}'
if [[ -n "${RESULT_FILE:-}" && -f "$RESULT_FILE" ]]; then
  result=$(jq -c 'map(select(.type == "result")) | last // {}' "$RESULT_FILE") \
    || result='{}'
  [[ -n "$result" ]] || result='{}'
fi
echo "=== Reason ($step) ==="
if [[ "$result" == '{}' ]]; then
  echo "No result message was read; the cause is in the log of the step \"$step\""
elif jq -e '.subtype == "success" and .is_error == false' <<<"$result" >/dev/null; then
  # Its result may hold the session's final text, so no field is printed.
  echo "The result is a success without result text; nothing to print"
else
  reason_extracted=true
  # shellcheck disable=SC2016
  reason=$(jq -c 'def cut: tostring
        | if length > 500 then .[0:500] + "\u2026" else . end;
      def bound: if type == "string" or type == "array" or type == "object"
        then cut else . end;
      (.permission_denials
          | if type == "array"
            then any(.[]; type != "object" or .auto_mode_unchecked != null)
            else . != null end) as $assistant_text
      | (.subtype == "success" and .is_error == true
          and (.result | type) == "string" and .result != "") as $text
      | {result: (if $text and ($assistant_text | not)
           then .result | cut else null end),
         result_withheld: (if $text and $assistant_text
           then "permission_denials lists a denial with auto_mode_unchecked, or is malformed, so result may be the final assistant text"
           else null end),
         errors: (if (.errors | type) == "array"
           then .errors[0:5] | map(cut) else null end),
         api_error_status: (.api_error_status | bound),
         terminal_reason: (.terminal_reason | bound)}
      | with_entries(select(.value != null and .value != "" and .value != []))' \
    <<<"$result") || reason_extracted=false
  if [[ "$reason_extracted" != true ]]; then
    echo "The reason could not be extracted from the result message"
  elif [[ "$reason" == '{}' ]]; then
    subtype=$(jq -a -c 'def cut: tostring
          | if length > 500 then .[0:500] + "\u2026" else . end;
        .subtype | if type == "string" or type == "array" or type == "object"
          then cut else . end' <<<"$result") || subtype=''
    echo "The result carries no error text (subtype: ${subtype:-unreadable})"
  else
    jq -a . <<<"$reason" || echo "The reason could not be printed"
  fi
fi
# <<< claude-result-reason
exit 0
