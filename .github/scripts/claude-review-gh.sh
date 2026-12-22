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
# exit status 2, without calling gh. A body that holds text shaped like a
# credential of the run is refused in the same way.
#
#   reply COMMENT_ID   (body on stdin)  reply to a claude, bot or human thread
#   resolve THREAD_ID                   resolve a claude, bot or human thread
#   minimize NODE_ID                    minimize the first comment of a claude
#                                       or bot thread as OUTDATED
#   review             (body on stdin)  post the summary review, as a comment
#
# Configuration: claude-review-gh.conf in this script's own directory, plain
# KEY=value lines parsed here (never sourced). Keys REPO, PR and THREADS_JSON
# are all required; unknown keys are ignored. No environment variable
# overrides any of them.
set -euo pipefail

usage='usage: claude-review-gh reply COMMENT_ID <BODY | resolve THREAD_ID | minimize NODE_ID | review <BODY'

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
    THREADS_JSON) THREADS_JSON=$value ;;
    *) ;;
  esac
done <"$conf"

[ -n "$REPO" ] || die "configuration lacks REPO: $conf"
[ -n "$PR" ] || die "configuration lacks PR: $conf"
[ -n "$THREADS_JSON" ] || die "configuration lacks THREADS_JSON: $conf"

re_repo='^[A-Za-z0-9][A-Za-z0-9-]*/[A-Za-z0-9_.-]+$'
re_number='^[1-9][0-9]*$'
re_digits='^[0-9]+$'
re_node='^[A-Za-z0-9_=-]+$'
re_nonblank='[^[:space:]]'
# Text shaped like a credential of the run, in this order: a GitHub installation
# token (the app token and the job token) of the legacy format, which is
# alphanumeric after its prefix; a Claude token, such as sk-ant-oat01-...; a
# JWT with all three parts, whatever precedes it, which covers the current
# GitHub format ghs_APPID_JWT; the job token as actions/checkout stores it,
# "x-access-token:<token>" in base64. What must follow a prefix tells a token
# from a prefix or a pattern that a review names, and from most names that hold
# a prefix inside a word, such as "weighs_less_than". No left boundary: a token
# glued to a letter is still a token. The lengths are minimums, since token
# formats change.
re_credential='ghs_[A-Za-z0-9]{30}|sk-ant-[a-z]+[0-9]+-[A-Za-z0-9_-]{30}|eyJ[A-Za-z0-9_-]{10,}[.]eyJ[A-Za-z0-9_-]{10,}[.][A-Za-z0-9_-]{10,}|eC1hY2Nlc3MtdG9rZW46[A-Za-z0-9+/]{30}'

[[ $REPO =~ $re_repo ]] || die "configured REPO is not owner/name: $REPO"
case $REPO in
  */. | */..) die "configured REPO is not owner/name: $REPO" ;;
  *) ;;
esac
[[ $PR =~ $re_number ]] || die "configured PR is not a number: $PR"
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

# read_body VERB: reads the body from stdin into $body; refuses a blank one and
# one that holds text shaped like a credential, which the message never repeats.
read_body() {
  if [ -t 0 ]; then
    die "$1 takes its body on stdin"
  fi
  body=$(cat)
  [[ $body =~ $re_nonblank ]] || die "$1: empty body on stdin"
  # Bytes, not characters: in a UTF-8 locale an invalid byte can end the match
  # with an error, which would let the body through.
  local LC_ALL=C
  # Markdown renders "ghs\_" as "ghs_", so the check ignores backslashes.
  local text
  text=${body//\\/}
  if [[ $text =~ $re_credential ]]; then
    die "$1: the body holds text shaped like a credential; nothing was posted. Take that text out and call again; never re-encode or split it"
  fi
}

# $id is a GraphQL variable, not a shell one.
# shellcheck disable=SC2016
resolve_query='mutation($id: ID!) { resolveReviewThread(input: {threadId: $id}) { thread { isResolved } } }'
# shellcheck disable=SC2016
minimize_query='mutation($id: ID!) { minimizeComment(input: {subjectId: $id, classifier: OUTDATED}) { minimizedComment { isMinimized } } }'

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
  review)
    [ "$#" -eq 0 ] || die "review takes no arguments; the body comes on stdin"
    read_body review
    exec gh pr review "$PR" --repo "$REPO" --comment --body-file - <<<"$body"
    ;;
  *)
    die "unknown verb: $verb; $usage"
    ;;
esac
