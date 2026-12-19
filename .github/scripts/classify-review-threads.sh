#!/usr/bin/env bash
# Classify the review threads and PR-level reviews of one pull request for the
# Claude review prompt in .github/workflows/reusable-claude-code-review.yml
# (step "Classify review threads").
#
# Environment:
#   REPO_OWNER, REPO_NAME  repository of the pull request
#   PR_NUMBER              pull request number
#   PR_AUTHOR              login of the pull request's author
#   GITHUB_OUTPUT          receives review_round and started_at
#   GH_TOKEN               token for gh (set by the workflow step)
#   OUT_DIR                optional, default /tmp: where classified-threads.json
#                          and classified-reviews.json are written
#   PAGE_SIZE              optional, default 100 (GitHub's maximum): items per page
#
# Both connections are read in full, each by its own query, because
# `gh api graphql --paginate` follows one connection per query. A thread list
# that is still incomplete after one re-read fails the step: a dropped thread
# would be neither carried nor triaged.
set -euo pipefail

: "${REPO_OWNER:?REPO_OWNER is required}"
: "${REPO_NAME:?REPO_NAME is required}"
: "${PR_NUMBER:?PR_NUMBER is required}"
: "${PR_AUTHOR:?PR_AUTHOR is required}"
: "${GITHUB_OUTPUT:?GITHUB_OUTPUT is required}"
OUT_DIR="${OUT_DIR:-/tmp}"
PAGE_SIZE="${PAGE_SIZE:-100}"

case "$PR_NUMBER" in
  '' | *[!0-9]*)
    echo "::error::PR_NUMBER must be a positive integer, got '$PR_NUMBER'"
    exit 1 ;;
esac
case "$PAGE_SIZE" in
  '' | *[!0-9]*)
    echo "::error::PAGE_SIZE must be an integer from 1 to 100, got '$PAGE_SIZE'"
    exit 1 ;;
esac
if [ "$PAGE_SIZE" -lt 1 ] || [ "$PAGE_SIZE" -gt 100 ]; then
  echo "::error::PAGE_SIZE must be an integer from 1 to 100, got '$PAGE_SIZE'"
  exit 1
fi

mkdir -p "$OUT_DIR"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# shellcheck disable=SC2016  # GraphQL variables, not shell expansions
threads_query='
query($owner: String!, $name: String!, $number: Int!, $pageSize: Int!, $endCursor: String) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      reviewThreads(first: $pageSize, after: $endCursor) {
        totalCount
        pageInfo { hasNextPage endCursor }
        nodes {
          id
          isResolved
          comments(first: 1) {
            nodes {
              id
              databaseId
              body
              path
              line
              author { login __typename }
            }
          }
        }
      }
    }
  }
}'

# shellcheck disable=SC2016  # GraphQL variables, not shell expansions
reviews_query='
query($owner: String!, $name: String!, $number: Int!, $pageSize: Int!, $endCursor: String) {
  repository(owner: $owner, name: $name) {
    pullRequest(number: $number) {
      reviews(first: $pageSize, after: $endCursor) {
        totalCount
        pageInfo { hasNextPage endCursor }
        nodes {
          id
          databaseId
          state
          body
          author { login __typename }
        }
      }
    }
  }
}'

# fetch CONNECTION QUERY OUTPUT_FILE
# Writes every page of CONNECTION as one JSON array (gh --slurp) to OUTPUT_FILE.
fetch() {
  local conn=$1 query=$2 out=$3
  if ! gh api graphql --paginate --slurp \
      -f owner="$REPO_OWNER" -f name="$REPO_NAME" \
      -F number="$PR_NUMBER" -F pageSize="$PAGE_SIZE" \
      -f query="$query" > "$out"; then
    echo "::error::Reading $conn of $REPO_OWNER/$REPO_NAME#$PR_NUMBER failed"
    exit 1
  fi
  if ! jq -e --arg c "$conn" \
      'type == "array" and length > 0
       and all(.[]; (.data.repository.pullRequest[$c] | type) == "object")' \
      "$out" > /dev/null; then
    echo "::error::Reading $conn of $REPO_OWNER/$REPO_NAME#$PR_NUMBER returned no $conn connection"
    exit 1
  fi
  # Defence only: --paginate keeps requesting pages while hasNextPage is true,
  # so a last page reporting true cannot come back from the real API. The
  # totalCount comparison in read_connection is the real completeness check.
  if jq -e --arg c "$conn" \
      '.[-1].data.repository.pullRequest[$c].pageInfo.hasNextPage == true' \
      "$out" > /dev/null; then
    echo "::error::Reading $conn of $REPO_OWNER/$REPO_NAME#$PR_NUMBER stopped at a page that still reports hasNextPage=true; the rest would be dropped"
    exit 1
  fi
}

# connection_counts CONNECTION FILE -> "<nodes collected> <totalCount of last page>"
connection_counts() {
  jq -r --arg c "$1" \
    '[.[].data.repository.pullRequest[$c]]
     | "\([.[] | (.nodes // [])[]] | length) \(.[-1].totalCount)"' "$2"
}

# read_connection CONNECTION QUERY OUTPUT_FILE error|warning
# Reads CONNECTION in full and compares the nodes collected (all nodes, before
# any filtering) with totalCount; on a mismatch it reads once more, and if the
# counts still differ it fails (error) or only warns (warning).
read_connection() {
  local conn=$1 query=$2 out=$3 on_mismatch=$4 collected total
  fetch "$conn" "$query" "$out"
  read -r collected total <<< "$(connection_counts "$conn" "$out")"
  if [ "$collected" = "$total" ]; then
    echo "$conn: read $collected of totalCount $total"
    return 0
  fi
  echo "$conn: read $collected of totalCount $total; reading once more"
  fetch "$conn" "$query" "$out"
  read -r collected total <<< "$(connection_counts "$conn" "$out")"
  if [ "$collected" = "$total" ]; then
    echo "$conn: read $collected of totalCount $total"
    return 0
  fi
  if [ "$on_mismatch" = error ]; then
    echo "::error::$conn of $REPO_OWNER/$REPO_NAME#$PR_NUMBER: read $collected of totalCount $total twice; refusing to classify a partial list"
    exit 1
  fi
  echo "::warning::$conn of $REPO_OWNER/$REPO_NAME#$PR_NUMBER: read $collected of totalCount $total twice; continuing with what was read"
}

read_connection reviewThreads "$threads_query" "$work/threads.json" error
# Whether reviews.totalCount counts other users' PENDING reviews, which this
# token cannot read, is unmeasured; a mismatch there is therefore a warning.
read_connection reviews "$reviews_query" "$work/reviews.json" warning

# Classify threads deterministically. node_id is the first comment's GraphQL
# id, the subject of minimizeComment.
jq --arg pr_author "$PR_AUTHOR" '
  [.[].data.repository.pullRequest.reviewThreads | (.nodes // [])[]] | map(
    . as $thread |
    ($thread.comments.nodes[0].author // {login: "unknown", __typename: "User"}) as $author |
    {
      thread_id: $thread.id,
      is_resolved: $thread.isResolved,
      comment_id: $thread.comments.nodes[0].databaseId,
      node_id: $thread.comments.nodes[0].id,
      path: $thread.comments.nodes[0].path,
      line: $thread.comments.nodes[0].line,
      body: ($thread.comments.nodes[0].body // "")[0:200],
      author_login: $author.login,
      author_type: $author.__typename,
      category: (
        if $author.__typename == "Bot" and $author.login == "claude" then "claude"
        elif $author.__typename == "Bot" then "bot"
        elif $author.login == $pr_author then "pr_author"
        else "human"
        end
      )
    }
  ) | {
    claude_threads: [.[] | select(.category == "claude")],
    bot_threads: [.[] | select(.category == "bot")],
    human_threads: [.[] | select(.category == "human")],
    pr_author_threads: [.[] | select(.category == "pr_author")]
  }' "$work/threads.json" > "$OUT_DIR/classified-threads.json"

# Classify PR-level reviews deterministically (skip PENDING)
jq --arg pr_author "$PR_AUTHOR" '
  [.[].data.repository.pullRequest.reviews | (.nodes // [])[]]
  | map(select(.state != "PENDING"))
  | map(
    . as $review |
    ($review.author // {login: "unknown", __typename: "User"}) as $author |
    {
      review_id: $review.id,
      review_db_id: $review.databaseId,
      state: $review.state,
      body: ($review.body // "")[0:200],
      author_login: $author.login,
      author_type: $author.__typename,
      category: (
        if $author.__typename == "Bot" then "bot"
        elif $author.login == $pr_author then "pr_author"
        else "human"
        end
      )
    }
  ) | {
    human_reviews: [.[] | select(.category == "human")],
    bot_reviews: [.[] | select(.category == "bot")]
  }' "$work/reviews.json" > "$OUT_DIR/classified-reviews.json"

echo "=== Thread classification ==="
jq '{
  claude: (.claude_threads | length),
  bot: (.bot_threads | length),
  human: (.human_threads | length),
  pr_author: (.pr_author_threads | length)
}' "$OUT_DIR/classified-threads.json"

echo "=== Review classification ==="
jq '{
  human: (.human_reviews | length),
  bot: (.bot_reviews | length)
}' "$OUT_DIR/classified-reviews.json"

# Round number for the escalating reporting bar in the prompt. Counted here
# rather than left to the model, which cannot count its own history reliably.
# Only claude reviews carrying a body are rounds: a review posted as the
# container for inline comments has an empty body and is not a round.
review_round=$(jq '[.bot_reviews[]
  | select(.author_login == "claude" and (.body | length) > 0)] | length + 1' \
  "$OUT_DIR/classified-reviews.json")
echo "review_round=$review_round" >> "$GITHUB_OUTPUT"
echo "=== Review round: $review_round ==="

# Lower bound for "a review posted by this run" in the workflow's verdict step.
echo "started_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)" >> "$GITHUB_OUTPUT"
