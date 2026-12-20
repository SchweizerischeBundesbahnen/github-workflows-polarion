#!/usr/bin/env bash
# claude-review-gh: the only command through which the Claude review step
# writes to a pull request. It replaces the grant Bash(gh api:*), which
# admitted every REST and GraphQL call to a token holding pull-requests: write
# and issues: write (issue #133, part 2).
#
# Each verb has a fixed method, endpoint and query. Identifiers are checked
# against the classified-threads JSON as exact strings with jq --arg and are
# handed to gh as separate arguments or GraphQL variables, never spliced into a
# jq program or a query. Anything else is refused with a message on stderr and
# exit status 2, without calling gh.
#
#   reply COMMENT_ID   (body on stdin)  reply to a claude, bot or human thread
#   resolve THREAD_ID                   resolve a claude, bot or human thread
#   minimize NODE_ID                    minimize the first comment of a claude
#                                       or bot thread as OUTDATED
#   copilot-status                      Copilot check run of the head commit
#   review             (body on stdin)  post the summary review, as a comment
#
# Configuration: claude-review-gh.conf in this script's own directory, plain
# KEY=value lines parsed here (never sourced). Keys REPO, PR, HEAD_SHA and
# THREADS_JSON are all required; unknown keys are ignored. No environment
# variable overrides any of them.
set -euo pipefail

usage='usage: claude-review-gh reply COMMENT_ID <BODY | resolve THREAD_ID | minimize NODE_ID | copilot-status | review <BODY'

die() {
  printf 'claude-review-gh: %s\n' "$*" >&2
  exit 2
}

script_dir=$(cd "$(dirname "$0")" && pwd)
conf="$script_dir/claude-review-gh.conf"
if [ ! -f "$conf" ] || [ ! -r "$conf" ]; then
  die "configuration not readable: $conf"
fi

REPO=''
PR=''
HEAD_SHA=''
THREADS_JSON=''
while IFS= read -r line || [ -n "$line" ]; do
  case $line in
    *=*) ;;
    *) continue ;;
  esac
  key=${line%%=*}
  value=${line#*=}
  case $key in
    REPO) REPO=$value ;;
    PR) PR=$value ;;
    HEAD_SHA) HEAD_SHA=$value ;;
    THREADS_JSON) THREADS_JSON=$value ;;
    *) ;;
  esac
done <"$conf"

[ -n "$REPO" ] || die "configuration lacks REPO: $conf"
[ -n "$PR" ] || die "configuration lacks PR: $conf"
[ -n "$HEAD_SHA" ] || die "configuration lacks HEAD_SHA: $conf"
[ -n "$THREADS_JSON" ] || die "configuration lacks THREADS_JSON: $conf"

re_repo='^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$'
re_number='^[1-9][0-9]*$'
re_sha='^[0-9a-f]{7,64}$'
re_digits='^[0-9]+$'
re_node='^[A-Za-z0-9_=-]+$'
re_nonblank='[^[:space:]]'

[[ $REPO =~ $re_repo ]] || die "configured REPO is not owner/name: $REPO"
case $REPO in
  */. | */..) die "configured REPO is not owner/name: $REPO" ;;
  *) ;;
esac
[[ $PR =~ $re_number ]] || die "configured PR is not a number: $PR"
[[ $HEAD_SHA =~ $re_sha ]] || die "configured HEAD_SHA is not a commit SHA: $HEAD_SHA"
[ -r "$THREADS_JSON" ] || die "classified threads not readable: $THREADS_JSON"

# thread_has FIELD ID LISTS: true when a thread in one of the LISTS (a JSON
# array of list names, fixed by the caller) has a non-null FIELD equal to ID.
thread_has() {
  # $field, $id, $lists and $l are jq variables, not shell ones.
  # shellcheck disable=SC2016
  jq -e --arg field "$1" --arg id "$2" --argjson lists "$3" \
    '[$lists[] as $l | (.[$l] // [])[]] | any(.[]; .[$field] != null and (.[$field] | tostring) == $id)' \
    "$THREADS_JSON" >/dev/null
}

# read_body VERB: reads the body from stdin into $body; refuses a blank one.
read_body() {
  if [ -t 0 ]; then
    die "$1 takes its body on stdin"
  fi
  body=$(cat)
  [[ $body =~ $re_nonblank ]] || die "$1: empty body on stdin"
}

# $id is a GraphQL variable, not a shell one.
# shellcheck disable=SC2016
resolve_query='mutation($id: ID!) { resolveReviewThread(input: {threadId: $id}) { thread { isResolved } } }'
# shellcheck disable=SC2016
minimize_query='mutation($id: ID!) { minimizeComment(input: {subjectId: $id, classifier: OUTDATED}) { minimizedComment { isMinimized } } }'
copilot_jq='.check_runs[] | select(.name == "Copilot code review") | {status, conclusion}'

[ "$#" -ge 1 ] || die "no verb; $usage"
verb=$1
shift

case $verb in
  reply)
    [ "$#" -eq 1 ] || die "reply takes exactly one COMMENT_ID, and the body on stdin"
    id=$1
    [[ $id =~ $re_digits ]] || die "reply: COMMENT_ID is not numeric: $id"
    thread_has comment_id "$id" '["claude_threads","bot_threads","human_threads"]' ||
      die "reply: $id is not the comment_id of a claude, bot or human thread"
    read_body reply
    exec gh api --method POST "repos/$REPO/pulls/$PR/comments/$id/replies" -f "body=$body"
    ;;
  resolve)
    [ "$#" -eq 1 ] || die "resolve takes exactly one THREAD_ID"
    id=$1
    [[ $id =~ $re_node ]] || die "resolve: THREAD_ID is not a node ID: $id"
    thread_has thread_id "$id" '["claude_threads","bot_threads","human_threads"]' ||
      die "resolve: $id is not the thread_id of a claude, bot or human thread"
    exec gh api graphql -f "query=$resolve_query" -f "id=$id"
    ;;
  minimize)
    [ "$#" -eq 1 ] || die "minimize takes exactly one NODE_ID"
    id=$1
    [[ $id =~ $re_node ]] || die "minimize: NODE_ID is not a node ID: $id"
    thread_has node_id "$id" '["claude_threads","bot_threads"]' ||
      die "minimize: $id is not the node_id of a claude or bot thread"
    exec gh api graphql -f "query=$minimize_query" -f "id=$id"
    ;;
  copilot-status)
    [ "$#" -eq 0 ] || die "copilot-status takes no arguments"
    # Every page: the Copilot run may sit past the first page of check runs.
    # per_page goes in the URL, since -f would turn the GET into a POST.
    exec gh api --paginate "repos/$REPO/commits/$HEAD_SHA/check-runs?per_page=100" --jq "$copilot_jq"
    ;;
  review)
    [ "$#" -eq 0 ] || die "review takes no arguments; the body comes on stdin"
    read_body review
    exec gh pr review "$PR" --repo "$REPO" --comment --body-file - <<<"$body"
    ;;
  *)
    die "unknown verb: $verb; $usage"
    ;;
esac
