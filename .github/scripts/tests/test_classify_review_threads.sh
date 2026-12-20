#!/usr/bin/env bash
# Tests for .github/scripts/classify-review-threads.sh.
#
# A stub `gh` first on PATH emulates `gh api graphql --paginate --slurp`: it
# picks the connection the query names (reviewThreads or reviews), starts at
# the page file <connection>.start.json and follows each page's
# pageInfo.endCursor to <connection>.<endCursor>.json while hasNextPage is true
# and that file exists, and prints the pages as one JSON array. A file
# <connection>.call<N>.<cursor>.json, where present, answers the N-th read of
# that connection instead, so a re-read can see different data. The stub logs
# each call's arguments (the query replaced by a marker) to calls.log, the
# query text to query.<connection>.txt and the read count to <connection>.calls.
set -uo pipefail

SCRIPTS_DIR=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT="$SCRIPTS_DIR/classify-review-threads.sh"
SCRIPT_REL=".github/scripts/classify-review-threads.sh"

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

BIN="$TMP/bin"
mkdir -p "$BIN"
cat > "$BIN/gh" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
dir="${STUB_DIR:?STUB_DIR not set}"
query=""
line="gh"
for a in "$@"; do
  case "$a" in
    query=*) query=${a#query=}; line="$line query=<...>" ;;
    *) line="$line $a" ;;
  esac
done
conn=""
case "$query" in
  *reviewThreads*) conn=reviewThreads ;;
  *reviews*) conn=reviews ;;
esac
printf '%s [%s]\n' "$line" "$conn" >> "$dir/calls.log"
if [ "${1:-}" != "api" ] || [ "${2:-}" != "graphql" ]; then
  echo "stub gh: only 'api graphql' is stubbed" >&2
  exit 2
fi
if [ -z "$conn" ]; then
  echo "stub gh: query names no known connection" >&2
  exit 2
fi
printf '%s\n' "$query" > "$dir/query.$conn.txt"
n=1
if [ -f "$dir/$conn.calls" ]; then
  n=$(( $(cat "$dir/$conn.calls") + 1 ))
fi
printf '%s\n' "$n" > "$dir/$conn.calls"
cursor=start
sep=""
guard=0
printf '['
while [ "$guard" -lt 50 ]; do
  guard=$((guard + 1))
  f="$dir/$conn.call$n.$cursor.json"
  [ -f "$f" ] || f="$dir/$conn.$cursor.json"
  [ -f "$f" ] || break
  printf '%s' "$sep"
  cat "$f"
  sep=","
  next=$(jq -r '.data.repository.pullRequest | to_entries[0].value.pageInfo
    | if .hasNextPage then .endCursor else empty end' "$f")
  [ -n "$next" ] || break
  cursor=$next
done
printf ']\n'
STUB
chmod +x "$BIN/gh"

passed=0
failed=0
pass() { printf 'PASS: %s\n' "$1"; passed=$((passed + 1)); }
fail() { printf 'FAIL: %s (%s)\n' "$1" "$2"; failed=$((failed + 1)); }

script_present() { # NAME
  if [ ! -f "$SCRIPT" ]; then
    fail "$1" "MISSING BEHAVIOUR: $SCRIPT_REL absent"
    return 1
  fi
}

C=""
rc=0
setup_case() {
  C=$(mktemp -d "$TMP/case.XXXXXX")
  mkdir -p "$C/stub" "$C/out"
  : > "$C/stub/calls.log"
  : > "$C/github_output"
}

run_script() { # PAGE_SIZE PR_NUMBER
  rc=0
  env PATH="$BIN:$PATH" STUB_DIR="$C/stub" GH_TOKEN=dummy \
    REPO_OWNER=acme REPO_NAME=widgets PR_NUMBER="$2" PR_AUTHOR=alice \
    GITHUB_OUTPUT="$C/github_output" OUT_DIR="$C/out" PAGE_SIZE="$1" \
    bash "$SCRIPT" > "$C/log" 2>&1 || rc=$?
}

# page FILE CONNECTION NODES_JSON TOTAL_COUNT HAS_NEXT_PAGE END_CURSOR
page() {
  jq -n --arg c "$2" --argjson nodes "$3" --argjson total "$4" \
    --argjson next "$5" --arg end "$6" \
    '{data: {repository: {pullRequest: {($c): {
        totalCount: $total,
        pageInfo: {hasNextPage: $next, endCursor: (if $end == "" then null else $end end)},
        nodes: $nodes}}}}}' > "$1"
}

# thread ID COMMENT_NODE_ID DATABASE_ID LOGIN TYPENAME BODY
thread() {
  jq -n --arg id "$1" --arg cid "$2" --argjson db "$3" --arg login "$4" \
    --arg type "$5" --arg body "$6" \
    '{id: $id, isResolved: false, comments: {nodes: [{id: $cid, databaseId: $db,
      body: $body, path: "src/app.py", line: 7,
      author: {login: $login, __typename: $type}}]}}'
}

# threads_range FROM TO LOGIN -> array of threads T<FROM>..T<TO> by a User
threads_range() {
  jq -n --argjson from "$1" --argjson to "$2" --arg login "$3" \
    '[range($from; $to + 1) | {id: "T\(.)", isResolved: false,
      comments: {nodes: [{id: "CM\(.)", databaseId: (1000 + .), body: "finding \(.)",
        path: "src/app.py", line: ., author: {login: $login, __typename: "User"}}]}}]'
}

# review ID DATABASE_ID STATE LOGIN TYPENAME BODY
review() {
  jq -n --arg id "$1" --argjson db "$2" --arg state "$3" --arg login "$4" \
    --arg type "$5" --arg body "$6" \
    '{id: $id, databaseId: $db, state: $state, body: $body,
      author: {login: $login, __typename: $type}}'
}

empty_threads() { page "$C/stub/reviewThreads.start.json" reviewThreads '[]' 0 false ""; }
empty_reviews() { page "$C/stub/reviews.start.json" reviews '[]' 0 false ""; }

long_body() { printf '%0250d' 0 | tr 0 x; }

# One page of each connection covering every category of today's classifier.
fixture_one_page() {
  local threads reviews
  threads=$( {
    thread T1 CM1 101 claude Bot "Claude finding"
    thread T2 CM2 102 copilot-pull-request-reviewer Bot "Copilot finding"
    thread T3 CM3 103 alice User "Author note"
    thread T4 CM4 104 bob User "$(long_body)"
    printf '%s\n' '{"id":"T5","isResolved":true,"comments":{"nodes":[]}}'
    thread T6 CM6 106 claude User "A user, not the app"
  } | jq -s . )
  reviews=$( {
    review R1 201 COMMENTED claude Bot "## Claude Code Review Summary"
    review R2 202 COMMENTED claude Bot ""
    review R3 203 COMMENTED copilot-pull-request-reviewer Bot "Copilot reviewed"
    review R4 204 APPROVED bob User "LGTM"
    review R5 205 COMMENTED alice User "Author reply"
    review R6 206 PENDING carol User "Unsubmitted"
    printf '%s\n' '{"id":"R7","databaseId":207,"state":"COMMENTED","body":null,"author":null}'
  } | jq -s . )
  page "$C/stub/reviewThreads.start.json" reviewThreads "$threads" 6 false ""
  page "$C/stub/reviews.start.json" reviews "$reviews" 7 false ""
}

expect_rc() { # NAME EXPECTED
  if [ "$rc" -ne "$2" ]; then
    fail "$1" "exit status $rc, expected $2; output tail: $(tail -n 5 "$C/log" | tr '\n' ' ')"
    return 1
  fi
}

expect_jq() { # NAME FILE FILTER DETAIL
  if ! jq -e "$3" "$2" > /dev/null 2>&1; then
    fail "$1" "$4"
    return 1
  fi
}

expect_grep() { # NAME FILE FIXED_STRING DETAIL
  if ! grep -qF -- "$3" "$2" 2> /dev/null; then
    fail "$1" "$4"
    return 1
  fi
}

expect_calls() { # NAME CONNECTION EXPECTED_READS
  local n=0
  if [ -f "$C/stub/$2.calls" ]; then
    n=$(cat "$C/stub/$2.calls")
  fi
  if [ "$n" != "$3" ]; then
    fail "$1" "$2 read $n time(s), expected $3"
    return 1
  fi
}

expect_no_round() { # NAME
  if grep -q '^review_round=' "$C/github_output"; then
    fail "$1" "review_round written to GITHUB_OUTPUT although the step failed"
    return 1
  fi
}

case_one_page_classified() {
  local name="one page of threads and reviews classified as today"
  local th="$C/out/classified-threads.json" rv="$C/out/classified-reviews.json"
  script_present "$name" || return 0
  setup_case
  th="$C/out/classified-threads.json"
  rv="$C/out/classified-reviews.json"
  fixture_one_page
  run_script 100 42
  expect_rc "$name" 0 || return 0
  expect_jq "$name" "$th" \
    '(keys == ["bot_threads","claude_threads","human_threads","pr_author_threads"])' \
    "classified-threads.json top-level keys differ" || return 0
  expect_jq "$name" "$th" \
    '([.claude_threads[].thread_id] == ["T1"]) and ([.bot_threads[].thread_id] == ["T2"])
     and ([.pr_author_threads[].thread_id] == ["T3"])
     and ([.human_threads[].thread_id] == ["T4","T5","T6"])' \
    "thread categories differ from claude=[T1] bot=[T2] pr_author=[T3] human=[T4,T5,T6]" || return 0
  expect_jq "$name" "$th" \
    '.claude_threads[0] == {thread_id: "T1", node_id: "CM1", is_resolved: false,
      comment_id: 101, path: "src/app.py", line: 7, body: "Claude finding",
      author_login: "claude", author_type: "Bot", category: "claude"}' \
    "claude thread T1 fields differ" || return 0
  expect_jq "$name" "$th" \
    '(.human_threads[] | select(.thread_id == "T4") | .body | length) == 250' \
    "thread body of 250 characters not kept whole" || return 0
  # shellcheck disable=SC2016  # $t is a jq variable, not a shell one
  expect_jq "$name" "$th" \
    '(.human_threads[] | select(.thread_id == "T5")) as $t
     | $t.author_login == "unknown" and $t.author_type == "User" and $t.body == ""
       and $t.comment_id == null and $t.is_resolved == true' \
    "thread without comments not classified as unknown human" || return 0
  expect_jq "$name" "$rv" '(keys == ["bot_reviews","human_reviews"])' \
    "classified-reviews.json top-level keys differ" || return 0
  expect_jq "$name" "$rv" \
    '([.bot_reviews[].review_id] == ["R1","R2","R3"]) and ([.human_reviews[].review_id] == ["R4","R7"])' \
    "review categories differ from bot=[R1,R2,R3] human=[R4,R7] (R5 author, R6 PENDING dropped)" || return 0
  expect_jq "$name" "$rv" \
    '.bot_reviews[0] == {review_id: "R1", review_db_id: 201, state: "COMMENTED",
      body: "## Claude Code Review Summary", author_login: "claude",
      author_type: "Bot", category: "bot"}' \
    "review R1 fields differ" || return 0
  # shellcheck disable=SC2016  # $r is a jq variable, not a shell one
  expect_jq "$name" "$rv" \
    '(.human_reviews[] | select(.review_id == "R7")) as $r
     | $r.author_login == "unknown" and $r.author_type == "User" and $r.body == ""' \
    "review without author not classified as unknown human" || return 0
  expect_grep "$name" "$C/log" "=== Thread classification ===" "thread classification not printed" || return 0
  expect_grep "$name" "$C/log" "=== Review classification ===" "review classification not printed" || return 0
  expect_grep "$name" "$C/log" "=== Review round: 2 ===" "review round not printed" || return 0
  pass "$name"
}

case_node_id() {
  local name="node_id is the first comment's GraphQL id on every thread"
  script_present "$name" || return 0
  setup_case
  fixture_one_page
  run_script 100 42
  expect_rc "$name" 0 || return 0
  expect_jq "$name" "$C/out/classified-threads.json" \
    '[.[][] | has("node_id")] | (length == 6 and all)' \
    "a thread lacks the node_id key" || return 0
  expect_jq "$name" "$C/out/classified-threads.json" \
    '[.[][] | {(.thread_id): .node_id}] | add
     == {T1: "CM1", T2: "CM2", T3: "CM3", T4: "CM4", T5: null, T6: "CM6"}' \
    "node_id values differ from the first comments' ids" || return 0
  pass "$name"
}

case_outputs() {
  local name="review_round and started_at written to GITHUB_OUTPUT"
  script_present "$name" || return 0
  setup_case
  fixture_one_page
  run_script 100 42
  expect_rc "$name" 0 || return 0
  if ! grep -qx 'review_round=2' "$C/github_output"; then
    fail "$name" "no line review_round=2 in GITHUB_OUTPUT: $(tr '\n' ' ' < "$C/github_output")"
    return 0
  fi
  if [ "$(grep -c '^review_round=' "$C/github_output")" != "1" ]; then
    fail "$name" "review_round written more than once"
    return 0
  fi
  if ! grep -Eq '^started_at=[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z$' "$C/github_output"; then
    fail "$name" "no started_at=YYYY-MM-DDTHH:MM:SSZ line in GITHUB_OUTPUT"
    return 0
  fi
  pass "$name"
}

case_150_threads() {
  local name="150 threads over two pages all classified"
  script_present "$name" || return 0
  setup_case
  page "$C/stub/reviewThreads.start.json" reviewThreads "$(threads_range 1 100 bob)" 150 true c1
  page "$C/stub/reviewThreads.c1.json" reviewThreads "$(threads_range 101 150 bob)" 150 false ""
  empty_reviews
  run_script 100 42
  expect_rc "$name" 0 || return 0
  expect_jq "$name" "$C/out/classified-threads.json" \
    '(.human_threads | length) == 150
     and ([.human_threads[].thread_id] | unique | length) == 150
     and ([.human_threads[].thread_id] | index("T150")) != null
     and ([.claude_threads, .bot_threads, .pr_author_threads] | map(length) | add) == 0' \
    "classified-threads.json does not hold T1..T150 as human threads" || return 0
  expect_calls "$name" reviewThreads 1 || return 0
  pass "$name"
}

case_round_two_pages() {
  local name="review_round counted across two pages of reviews"
  local p1 p2
  script_present "$name" || return 0
  setup_case
  empty_threads
  p1=$( {
    review R1 301 COMMENTED claude Bot "round 1"
    review R2 302 COMMENTED claude Bot "round 2"
    review R3 303 COMMENTED claude Bot "round 3"
    review R4 304 COMMENTED claude Bot ""
  } | jq -s . )
  p2=$( {
    review R5 305 COMMENTED claude Bot "round 4"
    review R6 306 COMMENTED claude Bot "round 5"
    review R7 307 PENDING claude Bot "pending, not a round"
  } | jq -s . )
  page "$C/stub/reviews.start.json" reviews "$p1" 7 true c1
  page "$C/stub/reviews.c1.json" reviews "$p2" 7 false ""
  run_script 100 42
  expect_rc "$name" 0 || return 0
  if ! grep -qx 'review_round=6' "$C/github_output"; then
    fail "$name" "expected review_round=6 (5 claude reviews with a body + 1), got: $(grep '^review_round=' "$C/github_output" | tr '\n' ' ')"
    return 0
  fi
  expect_jq "$name" "$C/out/classified-reviews.json" \
    '[.bot_reviews[].review_id] == ["R1","R2","R3","R4","R5","R6"]' \
    "bot_reviews does not hold R1..R6 from both pages without PENDING R7" || return 0
  pass "$name"
}

case_threads_mismatch_twice() {
  local name="threads count below totalCount on both reads exits 0 with a warning"
  script_present "$name" || return 0
  setup_case
  page "$C/stub/reviewThreads.start.json" reviewThreads "$(threads_range 1 3 bob)" 5 false ""
  empty_reviews
  run_script 100 42
  expect_rc "$name" 0 || return 0
  expect_grep "$name" "$C/log" "::warning::" "no ::warning:: annotation printed" || return 0
  if grep -qF "::error::" "$C/log"; then
    fail "$name" "::error:: printed for a count mismatch"
    return 0
  fi
  expect_calls "$name" reviewThreads 2 || return 0
  if ! grep -qx 'review_round=1' "$C/github_output"; then
    fail "$name" "review_round=1 not written after the warning"
    return 0
  fi
  expect_jq "$name" "$C/out/classified-threads.json" '(.human_threads | length) == 3' \
    "classified-threads.json not written from the 3 threads read" || return 0
  pass "$name"
}

case_threads_mismatch_once() {
  local name="threads count mismatch on the first read only is re-read and passes"
  script_present "$name" || return 0
  setup_case
  page "$C/stub/reviewThreads.call1.start.json" reviewThreads "$(threads_range 1 3 bob)" 4 false ""
  page "$C/stub/reviewThreads.start.json" reviewThreads "$(threads_range 1 4 bob)" 4 false ""
  empty_reviews
  run_script 100 42
  expect_rc "$name" 0 || return 0
  expect_calls "$name" reviewThreads 2 || return 0
  expect_jq "$name" "$C/out/classified-threads.json" '(.human_threads | length) == 4' \
    "classification not taken from the re-read (expected 4 threads)" || return 0
  pass "$name"
}

case_reviews_mismatch() {
  local name="reviews count mismatch on both reads exits 0 with a warning"
  local rs
  script_present "$name" || return 0
  setup_case
  empty_threads
  rs=$( {
    review R1 401 COMMENTED claude Bot "round 1"
    review R2 402 APPROVED bob User "LGTM"
  } | jq -s . )
  page "$C/stub/reviews.start.json" reviews "$rs" 3 false ""
  run_script 100 42
  expect_rc "$name" 0 || return 0
  expect_grep "$name" "$C/log" "::warning::" "no ::warning:: annotation printed" || return 0
  expect_calls "$name" reviews 2 || return 0
  if ! grep -qx 'review_round=2' "$C/github_output"; then
    fail "$name" "review_round=2 not written after the warning"
    return 0
  fi
  expect_jq "$name" "$C/out/classified-reviews.json" \
    '([.bot_reviews[].review_id] == ["R1"]) and ([.human_reviews[].review_id] == ["R2"])' \
    "classified-reviews.json not written from the reviews read" || return 0
  pass "$name"
}

case_threads_has_next() {
  local name="threads last page with hasNextPage true exits 1"
  script_present "$name" || return 0
  setup_case
  # totalCount matches the nodes, so only the hasNextPage check can fail it.
  page "$C/stub/reviewThreads.start.json" reviewThreads "$(threads_range 1 3 bob)" 3 true c1
  empty_reviews
  run_script 100 42
  expect_rc "$name" 1 || return 0
  expect_grep "$name" "$C/log" "::error::" "no ::error:: annotation printed" || return 0
  expect_no_round "$name" || return 0
  pass "$name"
}

case_reviews_has_next() {
  local name="reviews last page with hasNextPage true exits 1"
  local rs
  script_present "$name" || return 0
  setup_case
  empty_threads
  rs=$(review R1 501 COMMENTED claude Bot "round 1" | jq -s .)
  page "$C/stub/reviews.start.json" reviews "$rs" 1 true c1
  run_script 100 42
  expect_rc "$name" 1 || return 0
  expect_grep "$name" "$C/log" "::error::" "no ::error:: annotation printed" || return 0
  expect_no_round "$name" || return 0
  pass "$name"
}

case_query_arguments() {
  local name="each connection read by its own paginated query with -f owner/name and -F number/pageSize"
  local conn line frag
  script_present "$name" || return 0
  setup_case
  empty_threads
  empty_reviews
  run_script 2 42
  expect_rc "$name" 0 || return 0
  for conn in reviewThreads reviews; do
    line=$(grep -F "[$conn]" "$C/stub/calls.log" | head -n 1)
    if [ -z "$line" ]; then
      fail "$name" "no gh call whose query names $conn"
      return 0
    fi
    for frag in 'api graphql' '--paginate' '--slurp' '-f owner=acme' '-f name=widgets' \
      '-F number=42' '-F pageSize=2'; do
      case "$line" in
        *"$frag"*) ;;
        *) fail "$name" "$conn call lacks '$frag': $line"; return 0 ;;
      esac
    done
    case "$line" in
      *'-F owner='* | *'-F name='*)
        fail "$name" "$conn call passes owner or name with -F: $line"
        return 0 ;;
    esac
    # shellcheck disable=SC2016  # literal GraphQL variable names
    for frag in '$endCursor' '$pageSize' 'pageInfo' 'hasNextPage' 'endCursor' 'totalCount'; do
      expect_grep "$name" "$C/stub/query.$conn.txt" "$frag" "$conn query lacks $frag" || return 0
    done
  done
  if grep -F '[reviewThreads]' "$C/stub/query.reviews.txt" > /dev/null 2>&1 \
    || grep -qF 'reviews(' "$C/stub/query.reviewThreads.txt"; then
    fail "$name" "one query names both connections"
    return 0
  fi
  pass "$name"
}

case_bad_pr_number() {
  local name="non-numeric PR_NUMBER exits 1 without calling gh"
  script_present "$name" || return 0
  setup_case
  empty_threads
  empty_reviews
  run_script 100 '42 }'
  expect_rc "$name" 1 || return 0
  expect_grep "$name" "$C/log" "::error::" "no ::error:: annotation printed" || return 0
  if [ -s "$C/stub/calls.log" ]; then
    fail "$name" "gh was called: $(tr '\n' ' ' < "$C/stub/calls.log")"
    return 0
  fi
  pass "$name"
}

case_one_page_classified
case_node_id
case_outputs
case_150_threads
case_round_two_pages
case_threads_mismatch_twice
case_threads_mismatch_once
case_reviews_mismatch
case_threads_has_next
case_reviews_has_next
case_query_arguments
case_bad_pr_number

printf '%s passed, %s failed\n' "$passed" "$failed"
if [ "$failed" -gt 0 ]; then
  exit 1
fi
exit 0
