#!/usr/bin/env bash
# Prepare the inputs of the review's loss check (issue #133, part 4).
#
# The loss check asks whether a pull request dropped information while
# rewriting existing prose. This script decides whether the check is needed
# and copies the files it reads, so the checking call judges the old and new
# text only, never the pull request description or an issue.
#
# It diffs merge-base(BASE_SHA, HEAD_SHA) against HEAD_SHA with rename
# detection (-M). The check is needed (needed=true) when:
#   - a prose file (*.md, *.mdx, *.rst; extension case-insensitive) lost a
#     non-blank line, or was deleted;
#   - a code file lost a comment line. A removed line is a comment line when,
#     after leading whitespace is stripped, it begins with a marker for its
#     extension:
#       #           .py .sh .bash .yml .yaml .toml .rb, and Dockerfile,
#                   Dockerfile.<x> and *.dockerfile in any case
#                   (never #! and never #include)
#       // /* *     .java .kt .js .jsx .mjs .ts .tsx .go .rs .cs .c .h .cpp;
#                   * counts only where a space, / or the line end follows it
#       """ '''     .py
#     A deleted code file does not make the check needed.
# Limits of this heuristic: trailing comments (code and comment on one line),
# docstring body lines without a marker, and extensions outside the lists
# above are not seen; *.txt is not prose here. A wrapped code line starting
# "* " or a lone "*" is still taken for a comment line.
#
# When needed, it copies whole versions, first of the files that lost text,
# then of the prose files text may have moved to (added, renamed, or changed
# without losing a line), until MAX_BYTES (all copied versions summed) would
# be passed:
#   OUT_DIR/base/<path>    the file at the merge base
#   OUT_DIR/head/<path>    the file at HEAD_SHA
#   OUT_DIR/manifest.txt   one line per file, "<path><TAB><role>", role one of
#                          changed | deleted | renamed from <old> | added prose;
#                          a file over the cap is listed with a role that
#                          starts "left out" and is not copied.
# Contents are read with `git show <sha>:<path>`, never from the working tree.
# Where the check is not needed, nothing is written under OUT_DIR.
#
# Environment:
#   BASE_SHA, HEAD_SHA  the pull request's base and head commits
#   OUT_DIR             output directory; must not exist or must be empty
#   GITHUB_OUTPUT       receives needed=true or needed=false
#   MAX_BYTES           optional cap in bytes, default 409600
# It runs in the repository's working directory and needs full history.
set -euo pipefail

die() {
  printf '::error::prepare-loss-check: %s\n' "$*" >&2
  exit 1
}

for var in BASE_SHA HEAD_SHA OUT_DIR GITHUB_OUTPUT; do
  if [ -z "${!var:-}" ]; then
    die "$var is not set"
  fi
done

MAX_BYTES=${MAX_BYTES:-409600}
case $MAX_BYTES in
  '' | *[!0-9]*) die "MAX_BYTES must be a whole number of bytes, got '$MAX_BYTES'" ;;
esac

if [ -e "$OUT_DIR" ] && [ ! -d "$OUT_DIR" ]; then
  die "OUT_DIR $OUT_DIR exists and is not a directory"
fi
if [ -d "$OUT_DIR" ] && [ -n "$(find "$OUT_DIR" -mindepth 1 -maxdepth 1 -print)" ]; then
  die "OUT_DIR $OUT_DIR is not empty"
fi

BASE_REV=$(git rev-parse --verify --quiet "${BASE_SHA}^{commit}") ||
  die "BASE_SHA '$BASE_SHA' is not a commit in this repository"
HEAD_REV=$(git rev-parse --verify --quiet "${HEAD_SHA}^{commit}") ||
  die "HEAD_SHA '$HEAD_SHA' is not a commit in this repository"
MERGE_BASE=$(git merge-base "$BASE_REV" "$HEAD_REV") ||
  die "no merge base of $BASE_REV and $HEAD_REV (is the clone shallow?)"

WORK=$(mktemp -d "${TMPDIR:-/tmp}/prepare-loss-check.XXXXXX")
trap 'rm -rf "$WORK"' EXIT

NAMES="$WORK/names"
git diff --name-status -z -M --no-ext-diff "$MERGE_BASE" "$HEAD_REV" -- > "$NAMES"

MANIFEST="$OUT_DIR/manifest.txt"
KIND=none
MATCH=false
SOURCE=false
NEEDED=false
USED=0
COPIED=0
LEFT_OUT=0

# kind_for PATH: KIND=prose | hash | hash-quote | slash | none.
kind_for() {
  local name lower
  name=${1##*/}
  lower=$(printf '%s' "$name" | tr '[:upper:]' '[:lower:]')
  case $lower in
    *.md | *.mdx | *.rst) KIND=prose ;;
    *.py) KIND=hash-quote ;;
    *.sh | *.bash | *.yml | *.yaml | *.toml | *.rb | dockerfile | dockerfile.* | *.dockerfile) KIND="hash" ;;
    *.java | *.kt | *.js | *.jsx | *.mjs | *.ts | *.tsx | *.go | *.rs | *.cs | *.c | *.h | *.cpp) KIND=slash ;;
    *) KIND=none ;;
  esac
}

# is_blob REV PATH: true when PATH at REV is a file (not a submodule).
is_blob() {
  [ "$(git cat-file -t "$1:$2" 2>/dev/null || true)" = blob ]
}

# removed_match KIND OLD_SPEC NEW_SPEC: MATCH=true when the diff of the two
# blobs removes a line that counts for KIND (see the header).
removed_match() {
  local rc=0
  git diff --no-ext-diff --no-textconv --no-color -U0 "$2" "$3" > "$WORK/patch"
  awk -v kind="$1" -v dq='"""' -v sq="'''" '
    /^@@/ { in_hunk = 1; next }
    in_hunk && substr($0, 1, 1) == "-" {
      line = substr($0, 2)
      sub(/^[ \t]+/, "", line)
      if (kind == "prose") {
        sub(/[ \t\r]+$/, "", line)
        if (line != "") { found = 1; exit }
        next
      }
      if (index(kind, "hash") && substr(line, 1, 1) == "#" && substr(line, 1, 2) != "#!" && substr(line, 1, 8) != "#include") { found = 1; exit }
      if (kind == "slash" && (substr(line, 1, 2) == "//" || substr(line, 1, 2) == "/*" || (substr(line, 1, 1) == "*" && (length(line) == 1 || substr(line, 2, 1) == " " || substr(line, 2, 1) == "/")))) { found = 1; exit }
      if (index(kind, "quote") && (substr(line, 1, 3) == dq || substr(line, 1, 3) == sq)) { found = 1; exit }
    }
    END { if (found) exit 0; exit 1 }
  ' "$WORK/patch" || rc=$?
  case $rc in
    0) MATCH=true ;;
    1) MATCH=false ;;
    *) die "awk failed with status $rc on the diff of $3" ;;
  esac
}

# classify_entry STATUS OLD NEW: SOURCE=true when the entry lost text the loss
# check must look at.
classify_entry() {
  local status=$1 old=$2 new=$3
  SOURCE=false
  case $status in
    D)
      kind_for "$old"
      if [ "$KIND" = prose ] && is_blob "$MERGE_BASE" "$old"; then
        SOURCE=true
      fi
      ;;
    M | T | R)
      kind_for "$old"
      if [ "$KIND" != none ] && is_blob "$MERGE_BASE" "$old" && is_blob "$HEAD_REV" "$new"; then
        removed_match "$KIND" "$MERGE_BASE:$old" "$HEAD_REV:$new"
        SOURCE=$MATCH
      fi
      ;;
  esac
}

# write_version REV PATH SIDE: copy PATH at REV to OUT_DIR/SIDE/PATH.
write_version() {
  local dest="$OUT_DIR/$3/$2"
  mkdir -p "${dest%/*}"
  git show "$1:$2" > "$dest"
}

# copy_entry BASE_PATH HEAD_PATH ROLE: copy the named versions ("" for none),
# or list the file as left out when the copy would pass MAX_BYTES.
copy_entry() {
  local base_path=$1 head_path=$2 role=$3 name size=0 part
  name=${head_path:-$base_path}
  if [ -n "$base_path" ]; then
    part=$(git cat-file -s "$MERGE_BASE:$base_path")
    size=$((size + part))
  fi
  if [ -n "$head_path" ]; then
    part=$(git cat-file -s "$HEAD_REV:$head_path")
    size=$((size + part))
  fi
  if [ $((USED + size)) -gt "$MAX_BYTES" ]; then
    printf '%s\tleft out: %s, %s bytes would pass the %s-byte cap\n' \
      "$name" "$role" "$size" "$MAX_BYTES" >> "$MANIFEST"
    LEFT_OUT=$((LEFT_OUT + 1))
    return 0
  fi
  if [ -n "$base_path" ]; then
    write_version "$MERGE_BASE" "$base_path" base
  fi
  if [ -n "$head_path" ]; then
    write_version "$HEAD_REV" "$head_path" head
  fi
  USED=$((USED + size))
  COPIED=$((COPIED + 1))
  printf '%s\t%s\n' "$name" "$role" >> "$MANIFEST"
}

trigger_entry() {
  classify_entry "$@"
  if [ "$SOURCE" = true ]; then
    NEEDED=true
  fi
}

# Files that lost text: copied first, so the cap leaves out destinations first.
copy_source_entry() {
  local status=$1 old=$2 new=$3
  classify_entry "$@"
  if [ "$SOURCE" != true ]; then
    return 0
  fi
  case $status in
    D) copy_entry "$old" "" deleted ;;
    R) copy_entry "$old" "$new" "renamed from $old" ;;
    *) copy_entry "$old" "$new" changed ;;
  esac
}

# Prose files that text may have moved to.
copy_destination_entry() {
  local status=$1 old=$2 new=$3 old_kind
  classify_entry "$@"
  if [ "$SOURCE" = true ]; then
    return 0
  fi
  case $status in
    A | C)
      kind_for "$new"
      if [ "$KIND" = prose ] && is_blob "$HEAD_REV" "$new"; then
        copy_entry "" "$new" "added prose"
      fi
      ;;
    M | T)
      kind_for "$new"
      if [ "$KIND" = prose ] && is_blob "$MERGE_BASE" "$old" && is_blob "$HEAD_REV" "$new"; then
        copy_entry "$old" "$new" changed
      fi
      ;;
    R)
      kind_for "$old"
      old_kind=$KIND
      kind_for "$new"
      if { [ "$old_kind" = prose ] || [ "$KIND" = prose ]; } &&
        is_blob "$MERGE_BASE" "$old" && is_blob "$HEAD_REV" "$new"; then
        copy_entry "$old" "$new" "renamed from $old"
      fi
      ;;
  esac
}

# for_each_entry HANDLER: call HANDLER STATUS-LETTER OLD NEW per diff entry.
for_each_entry() {
  local handler=$1 status old new
  while IFS= read -r -d '' status <&3; do
    case $status in
      R* | C*)
        IFS= read -r -d '' old <&3 || die "truncated entry in git diff output"
        IFS= read -r -d '' new <&3 || die "truncated entry in git diff output"
        ;;
      *)
        IFS= read -r -d '' new <&3 || die "truncated entry in git diff output"
        old=$new
        ;;
    esac
    "$handler" "${status:0:1}" "$old" "$new"
  done 3< "$NAMES"
}

for_each_entry trigger_entry

if [ "$NEEDED" != true ]; then
  printf 'needed=false\n' >> "$GITHUB_OUTPUT"
  echo "Loss check not needed: no prose line or comment line removed between $MERGE_BASE and $HEAD_REV."
  exit 0
fi

mkdir -p "$OUT_DIR"
{
  printf '# Loss-check input: base/<path> is the file at the merge base %s, head/<path> the file at %s.\n' \
    "$MERGE_BASE" "$HEAD_REV"
  printf '# One line per file: <path><TAB><role>. A role starting "left out" names a file not copied because the %s-byte cap was reached.\n' \
    "$MAX_BYTES"
} > "$MANIFEST"

for_each_entry copy_source_entry
for_each_entry copy_destination_entry

printf '# %s file(s) copied, %s bytes; %s file(s) left out over the cap.\n' \
  "$COPIED" "$USED" "$LEFT_OUT" >> "$MANIFEST"
if [ "$LEFT_OUT" -gt 0 ]; then
  echo "::warning::Loss check: $LEFT_OUT file(s) left out over the ${MAX_BYTES}-byte cap; manifest.txt names them."
fi

printf 'needed=true\n' >> "$GITHUB_OUTPUT"
echo "Loss check needed: $COPIED file(s) copied to $OUT_DIR ($USED bytes), $LEFT_OUT left out."
