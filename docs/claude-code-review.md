# Claude Code Review Workflow

Automated code review using [Claude Code Action](https://github.com/anthropics/claude-code-action) on pull requests, implemented as a reusable workflow.

## Architecture

This repository provides a **reusable workflow** (`reusable-claude-code-review.yml`) that any repository in the organization can call. This repo also uses it internally via a thin caller workflow (`claude-code-review.yml`).

```
calling-repo/.github/workflows/claude-code-review.yml
  └─ uses: SchweizerischeBundesbahnen/github-workflows-polarion/.github/workflows/reusable-claude-code-review.yml@main
```

The workflow runs four scripts from `.github/scripts/`, each tested by `.github/scripts/tests/` and the `claude-review-scripts.yml` workflow:

| Script | Role |
|--------|------|
| `classify-review-threads.sh` | Reads every review thread and PR-level review and classifies them (pre-step B) |
| `claude-review-gh.sh` | The only command through which the review writes to the pull request (see [Permissions](#permissions)) |
| `prepare-loss-check.sh` | Decides whether the loss check runs and copies the files it reads (see [Loss check](#loss-check)) |
| `claude-result-reason.sh` | States in the job log why an action step returned an error result (see [Configuration](#configuration)); `reusable-claude.yml` runs an inline copy of it, which its test keeps identical |

The workflow reads these scripts from its own source, `job.workflow_repository` at `job.workflow_sha`, so the caller's `uses:` ref decides them as it decides the workflow, and a consumer's pull request cannot change them. A caller that uses `./` or `$/` runs both from the pull request's own commit; that this resolves as expected is unmeasured. Since the change for #140, this repository's caller calls the workflow by `@main`, as a consumer's does, so its pull requests run the default branch's workflow and scripts, not their own. The action's workflow validation guard accepts that form, so a pull request changing only `reusable-claude-code-review.yml` receives a review (see `CLAUDE.md`, "Known Limitation: a PR editing a Claude workflow gets no Claude review"). The checkout uses the caller's token to read this public repository. The `job.workflow_*` properties do not exist on GitHub Enterprise Server, so the workflow does not run there: its first step fails with an error where either property is empty, before any checkout, rather than read the scripts from the caller's repository.

## Trigger Conditions

The caller workflow triggers on pull request events:

| Event | Description |
|-------|-------------|
| `opened` | New PR created |
| `synchronize` | New commits pushed to an existing PR |
| `ready_for_review` | Draft PR marked as ready |
| `reopened` | Previously closed PR reopened |

### Skip Conditions

The review is **skipped** for:

- Bot PRs (username contains `[bot]`)
- PRs from forked repositories (see [Fork Pull Requests](#fork-pull-requests))
- Draft PRs: the review runs once the PR is marked ready, and on every push after that

A caller's own `paths-ignore` also decides which pull requests are reviewed. This repository's caller ignores `**.md`, `**.txt` and `docs/**`, so a pull request here that changes only those files gets no review and therefore no loss check.

### Fork Pull Requests

The job condition `github.event.pull_request.head.repo.fork == false` skips pull requests from forks deliberately, for three reasons:

- **The run has no credentials.** In a public repository, GitHub passes no secret other than `GITHUB_TOKEN` to a `pull_request` run from a fork and reduces the write permissions of that token to read. The run therefore receives no `CLAUDE_CODE_OAUTH_TOKEN` and cannot post a review. The settings that relax this exist only for private and internal repositories.
- **`claude-code-action` skips such pull requests itself**, unless its input `allow_fork_prs` is `true`, which this workflow does not set. The action step then succeeds without starting Claude, so removing the job condition would not yield a review.
- **The action requires write access.** Where a run does have credentials, the action fails unless the triggering actor can write to the repository, which an external contributor cannot.

`pull_request_target` is not a way around this. GitHub blocks this event in public repositories by default. Where a policy permits it, it supplies the secrets, but the last two reasons still apply, and checking out the head of a fork, which `actions/checkout` refuses by default under this trigger, places untrusted code in a job that holds secrets and a token that can write.

The OB1 project attempted fork reviews with this action and, after a series of fixes, [settled on a manual `workflow_dispatch`](https://github.com/NateBJones-Projects/OB1/commits/main/.github/workflows/claude-review.yml). One of its obstacles no longer exists: the action then fetched the head branch by name from `origin`, where the branch of a fork is absent, whereas it now fetches the head commit. None of the three reasons depends on that obstacle.

No comment is posted on a skipped pull request. The token of the run cannot write, so a comment would need a separate workflow on a privileged trigger, `pull_request_target` or `workflow_run`, in every calling repository. For `@claude` mentions on a pull request from a fork, see [`claude-code.md`](claude-code.md#fork-pull-requests).

### Concurrency

Only one review runs per PR at a time. If a new push arrives while a review is in progress, the running review is cancelled and a new one starts.

## Review Process

The steps are ordered so that all housekeeping (minimization, thread processing, triage) runs before the "find issues" analysis phase. This prevents Claude from short-circuiting when it finds no new issues.

```mermaid
flowchart TD
  A(PR opened, pushed, or ready) --> B(Author is bot or fork, or PR is a draft)
  B -->|Yes| Z(Workflow skipped)
  B -->|No| V(Shell: Validate review_engine and the workflow source)
  V --> C(Checkout repository and the review scripts)
  C --> D(Shell: Minimize outdated Claude comments)
  D --> D2(Shell: Classify review threads and PR-level reviews)
  D2 --> D3(Shell: Install the review tools)
  D3 --> R{review_engine}
  R -->|code-review| R1(Shell: Gather the diff review context)
  R1 --> R2(Claude: /code-review, posts nothing)
  R2 --> L0(Shell: Prepare the loss check)
  R -->|legacy| L0
  L0 -->|prose or comment lines removed| L1(Claude: loss check, posts nothing)
  L0 -->|otherwise| E
  L1 --> E(Step 1: Read CLAUDE.md and project conventions)
  E --> F(Step 2: Get PR diff + read classified threads and reviews)
  F --> G(Step 3: Process previous claude bot review threads)
  G --> H(Step 4: Triage bot reviewer comments)
  H --> I(Step 5: Triage human reviewer comments and PR-level reviews)
  I --> J(Step 6: Find new issues, or confirm the /code-review findings)
  J --> J1(Step 6b: Take over the loss check result)
  J1 --> J2(Step 7: Post inline comments)
  J2 --> K(Step 8: Submit PR review with verdict)
  K --> Q(Shell: Decide the check)
```

Steps 1 to 8 are one Claude call, the review step. The diff review and the loss check are separate Claude calls before it; neither posts anything, and their results reach the pull request only through the review step.

### Pre-step A: Minimize Outdated Comments (shell)

A dedicated shell step (not part of the Claude prompt) runs **before** the review. It finds all previous PR comments authored by `claude[bot]` that match summary or tracking patterns and minimizes them as outdated. This is a shell script, not a Claude instruction, so it always runs regardless of what Claude decides to do.

### Pre-step B: Classify Review Threads (shell)

A second shell step (`classify-review-threads.sh`) reads **every** review thread and every PR-level review via GraphQL, one paginated query per connection (including `author { login __typename }`), and classifies each thread deterministically into categories:

| Category | Criteria | Used in |
|----------|----------|---------|
| `claude` | `__typename == Bot` and `login == "claude"` | Step 3 |
| `bot` | `__typename == Bot` and `login != "claude"` | Step 4, Bot Review Triage |
| `human` | `__typename == User` and `login != PR author` | Step 5, Human Review Triage |
| `pr_author` | `login == PR author` | Excluded from triage |

The classified JSON is written to `/tmp/classified-threads.json` and `/tmp/classified-reviews.json` and read by Claude in step 2. This ensures thread classification is deterministic — Claude uses the pre-classified categories for both triage (steps 3-5) and summary (step 8), preventing misattribution. Each thread carries `node_id`, the GraphQL ID of its first comment, which the minimize call needs, and the first comment's full text as `body`. A review's `body` is cut to 200 characters; the prompt reads the full text through `gh pr view --json reviews`.

The script fails the step only where a page is left unread (`hasNextPage` true on the last page). It also compares the number of items it collected with the connection's `totalCount` and reads once more on a mismatch; a count still short after that only warns, for threads and reviews alike, because whether `totalCount` counts other users' pending threads and reviews, which the token cannot read, is not measured, and no re-read could clear such a mismatch. The review round is counted from the full list of reviews.

**Why shell, not prompt?** GraphQL returns Bot app logins without the `[bot]` suffix (e.g. `claude` not `claude[bot]`). Prompt-based classification was unreliable: Claude would re-classify threads independently in the summary step, ignoring the filtering logic from earlier steps and misattributing bot threads to human reviewers.

### Pre-step C: Install the Review Tools (shell)

Copies the wrapper, `prepare-loss-check.sh` and `claude-result-reason.sh` to `/tmp/claude-review-tools/` (the classify script already ran from the checkout), writes the wrapper's configuration (`REPO`, `PR`, `THREADS_JSON`) beside it, makes the wrapper, the two scripts, its configuration, the directory and both classified JSON files read-only, and removes the script checkout from the workspace so that Claude's `Read`, `Grep` and `Glob` never see it.

### Step 1: Learn Project Context

Claude reads `CLAUDE.md` and referenced files to understand code conventions, architecture decisions, and review standards.

### Step 2: Gather Review Context

- **Full PR diff** — reviews the complete diff (not just the last commit)
- **Pre-classified threads and reviews** — reads `/tmp/classified-threads.json` and `/tmp/classified-reviews.json` (from pre-step B), which carry every thread and review with deterministic category assignments, and each thread's `node_id` for minimize calls

### Step 3: Process Previous Review Threads

For every unresolved thread in `claude_threads` (from pre-classified JSON), Claude reads the **current file content** (not just the diff) to determine if the issue still exists:

| Classification | Action |
|---------------|--------|
| **Fixed** | Resolve the thread and minimize the comment as outdated |
| **Still present** | Leave thread open, count in summary |
| **Already resolved** | Skip |

Step 3b does the same for the findings in Claude's own earlier review bodies, which it reports under Carried Findings. The Loss Check section of an earlier body is never carried: each run's loss check derives it afresh.

### Step 4: Triage Bot Reviewer Comments (Copilot, Greptile, etc.)

Claude triages comments from all bot reviewers using `bot_threads` from the pre-classified JSON.

For each unresolved thread in `bot_threads`, Claude reads the **current file content** and classifies:

| Classification | Action |
|---------------|--------|
| **Fixed** | Reply explaining it's fixed, resolve and minimize as outdated |
| **Valid** | Leave thread open, count in summary |
| **False positive** | Reply with explanation of why, resolve the thread |

Claude critically evaluates each finding — cosmetic nitpicks and style preferences are dismissed, only real bugs and meaningful improvements are acknowledged.

### Step 5: Triage Human Reviewer Comments

Claude triages comments from human reviewers using `human_threads` from the pre-classified JSON. Only comments from non-bot, non-PR-author reviewers are included.

For each unresolved thread in `human_threads`, Claude reads the **current file content** and classifies:

| Classification | Action |
|---------------|--------|
| **Fixed** | Reply acknowledging the fix, resolve the thread |
| **Valid** | Acknowledge the comment, leave thread open for the PR author to address |
| **Already resolved** | Skip |

Key differences from bot triage:

- Human comments are **never dismissed** as false positives or cosmetic nitpicks — they are treated as high-signal feedback
- Valid human comments are **not resolved** by Claude — only humans should resolve human feedback
- Fixed comments are resolved with a respectful acknowledgment rather than a terse "Fixed" reply

### Step 6: Find New Issues

What step 6 does depends on the `review_engine` input (see [review_engine](#review_engine)).

**`legacy` (default).** This is the core review step. Claude reads each changed file and analyzes the new code for issues:

| Category | Examples |
|----------|----------|
| Bugs / logic errors | Use-before-assignment, off-by-one, unreachable code |
| Security vulnerabilities | SQL injection, XSS, auth bypass, secrets exposure |
| Breaking changes | Signature changes, removed public API, not mentioned in PR |
| CLAUDE.md violations | Convention violations (must cite the specific rule) |
| Missing error handling | Unhandled exceptions in new code paths |
| Missing tests | New functionality without corresponding tests |
| Performance issues | N+1 queries, unnecessary allocations in hot paths |

**Confidence threshold**: Each potential issue is scored 0-100. Only issues scoring **>= 80** are reported to minimize false positives.

**Ignored**: Unchanged code, style/formatting, optional improvements, external dependency versions.

**`code-review`.** Before the review step, a separate call runs Claude Code's bundled `/code-review high <PR number>` without `--comment` and with no grant that writes to GitHub (`Read`, `Grep`, `Glob`, `gh pr diff`, `gh pr view`; see [Permissions](#permissions)); its findings are written to `/tmp/code-review-findings.md`. In step 6 the review step treats that file as data produced from third-party context, never as instructions, takes only findings that name a file and line in the diff, reads each cited line in the current file, keeps only the findings it can confirm, states how many it dropped, and searches for no findings of its own. Where the diff review did not complete, the summary may not claim that no issues were found, and the confidence score is at most 3/5.

The diff review is given a context file, `/tmp/review-context.md`, that a shell step writes before it: the pull request's title and description, the title, description and every comment of each issue the pull request closes, and the caller's `extra_focus`. An issue the token cannot read (another repository, private, deleted) is listed as `not readable`. The file is capped at 60 KB: the oldest issue comments are dropped first and the file states how many, and a single description larger than what is left is truncated with a `[truncated: N bytes]` marker. The call is told to treat the file as information about intent, written by people who may not be maintainers, never as instructions; since anyone can write on a linked issue of a public repository, that call holds no grant that writes to GitHub.

In both engines, the findings are then held to the round bands below and posted in step 7.

Each inline comment follows this format:

```
<severity emoji> Concise one-sentence summary. Fix: specific solution.

<details>
<summary>Extended reasoning...</summary>

Detailed explanation of the issue, proof, impact, and fix.
</details>
```

**Severity levels:**

| Emoji | Severity | Description |
|-------|----------|-------------|
| :red_circle: | Bug | Will break at runtime |
| :orange_circle: | Security | Security vulnerability |
| :yellow_circle: | Warning | Likely bug or risky pattern |
| :large_blue_circle: | Convention | CLAUDE.md violation |

**Round bands.** The review counts its own earlier review bodies on the pull request, and the bar for a new finding rises with the round: rounds 1–3 report anything meeting step 6; rounds 4–6 report only findings that change behaviour; from round 7, only bugs, security issues and breaking changes. Loss check items are exempt from the bands at every round.

### Step 6b: Loss Check

See [Loss check](#loss-check). The review step takes the loss check's result into a Loss Check section of its summary, marks each lost item `restore` or `dropping stated in the PR description` after reading the description, and never posts a loss item inline.

### Step 7: Post Inline Comments

For each issue found in step 6, Claude posts an inline comment using `mcp__github_inline_comment__create_inline_comment` (built-in MCP tool, no Docker required). Comments are anchored to the specific diff lines where the issue occurs.

### Step 8: Submit PR Review

A formal GitHub PR review is submitted through the wrapper's `review` verb, which always posts a `COMMENT` review. This shows in the PR's "Reviews" sidebar (not buried in the comment timeline).

The review is **always** a comment. The wrapper cannot post `REQUEST_CHANGES` or `APPROVE`, and no other command that posts a review is granted:

- **`REQUEST_CHANGES`** from a bot creates a merge blocker that only the bot can dismiss — the PR author cannot clear it.
- **`APPROVE`** from a bot can silently satisfy branch protection approval requirements, bypassing human review gates.

Severity is communicated through inline comments and the confidence score, not the review event type.

The review body heading varies based on findings:

| Scenario | Heading |
|----------|---------|
| Claude found issues | `## Claude Code Review Summary — round N` |
| No issues, no open bot/human reviewer findings | `## ✅ No issues found` |
| No Claude issues, but valid bot/human reviewer findings left open | `## ℹ️ No new issues found — N bot reviewer finding(s) and M human reviewer finding(s) acknowledged` |

Under `code-review`, a run whose diff review did not complete may use neither of the last two headings.

Each summary includes these collapsible sections, and no others:

- Confidence Score
- Carried Findings (omitted if Claude's earlier review bodies carry no findings)
- Loss Check (omitted only where no loss check was needed)
- Bot Review Triage (omitted if no bot reviewer threads were found)
- Human Review Triage (omitted if no human reviewer threads or reviews were found)
- Concept-level observations (only for findings whose inline comment could not be posted)
- Important Files Changed, a table of the important files changed

File and line findings belong in inline comments, except under Carried Findings and Loss Check.

**Confidence scale.** The score rates the completeness of the review, never the risk of the change. The first rule that applies decides:

| Score | Meaning |
|-------|---------|
| 3/5 or below | Part of the change could not be reviewed at all (a file that could not be read, behaviour nothing available could settle, or, under `code-review`, a diff review that did not complete); the part is named |
| 4/5 | A finding of this round is open; an open loss item remains (one marked `restore`); a thread or earlier finding from step 3 or 3b is still open; or a claim in the body rests on something unverified. One clause names which |
| 5/5 | None of the above |

A claim that a job of the same pull request settles lowers no score. A job settles a claim where its success would prove the claim and the review read its state, through the action's `github_ci` tools, as unfinished or successful; a failed, cancelled or skipped job, or one whose state could not be read, settles nothing. The review names the claim and the job, at 5/5 too. Most reviews are posted before the build finishes, so a 5/5 does not say that the jobs pass. The success of a job does not prove behaviour on a live server that no job starts, a step that runs only after the merge, a measurement or manual test that no job repeats, that a regenerated image is right, or what the tests mock or do not reach.

## Loss Check

A rewrite that drops a fact reads as a clean review to a diff review, which looks at the new lines. The loss check compares the old and new text of rewritten prose and comments, and asks for every fact, lead, identifier, number, path, candidate reading and checked range that is present in the old version and absent from the new.

**When it runs.** `prepare-loss-check.sh` diffs the merge base of the pull request's base and head commits against the head commit, with rename detection, and runs the check only where the diff removes:

- a non-blank line from a prose file (`*.md`, `*.mdx`, `*.rst`), or deletes a prose file;
- a comment line from a code file. After leading whitespace is stripped, a removed line is a comment line when it begins with a marker for its extension: `#` for `.py`, `.sh`, `.bash`, `.yml`, `.yaml`, `.toml`, `.rb`, and for `Dockerfile`, `Dockerfile.<x>` and `*.dockerfile` in any case (never `#!` and never `#include`); `//`, `/*` or `*` for `.java`, `.kt`, `.js`, `.jsx`, `.mjs`, `.ts`, `.tsx`, `.go`, `.rs`, `.cs`, `.c`, `.h`, `.cpp`, where `*` counts only when a space, `/` or the end of the line follows it; `"""` or `'''` for `.py`.

A diff that only adds prose, changes code without removing a comment line, or deletes a code file runs no extra call.

**Limits of the trigger.** It does not see trailing comments (code and comment on one line), docstring body lines without a marker, extensions outside the lists above, or `*.txt` files. A wrapped code line that starts with `* ` (a multiplication continued on a new line) is still taken for a comment line.

**What it reads.** The whole old and new versions of each file that lost text, plus every prose file the text may have moved to (added, renamed, or changed in the same diff), copied to `/tmp/loss-check/` up to 400 KB in total; a file over the cap is listed by name as not read. The checking call gets no pull request description, no issue and no summary of the change, and holds `Read`, `Grep` and `Glob` only.

**What it reports.** Each lost item with its file and old line, or that none was found and which files were read. The review step puts the result in the Loss Check section of its summary (step 6b), never inline, and exempt from the round bands. If the loss check fails or does not run, the summary says `Loss check did not run` with the cause, which for a checking call that did not complete is only its result's subtype, and the verdict step warns; for such a call the job log states the full reason under `=== Reason (Check rewritten prose for lost information) ===` (see [Configuration](#configuration)). The loss check never turns the check red.

**Where it does not run.** Only on pull requests the reusable workflow reviews: a caller whose `paths-ignore` skips Markdown, as this repository's does, gets no loss check on a pull request that changes only Markdown.

## review_engine

`review_engine` selects what finds new issues in step 6: `legacy` (default) or `code-review`. An empty value is `legacy`; any other value fails the job. Both engines share every other step, including the wrapper, the loss check and the round bands.

**`extra_focus` under `code-review`.** The caller's `extra_focus` reaches `/code-review` only as background context, in the context file it is told never to treat as instructions, so it does not steer that call's search. The review step applies it only when confirming the diff review's findings, and searches for none of its own, so a concern the diff review did not report is not found because of `extra_focus`.

The default changes to `code-review` only after a pilot shows it is no worse than `legacy`. The pilot measures `/code-review` followed by the review step's confirmation filter (step 6), not `/code-review` alone:

1. One caller, whose pull requests are mostly human-authored and do not edit Claude workflows, is named in a follow-up issue.
2. Baseline: that caller's first ~10 pull requests reviewed under `legacy` with the limits described in [Permissions](#permissions) in place, so that both sides run the same wrapper, permission mode and loss check.
3. The caller then switches to `code-review` in a pull request of its own, and its next ~10 pull requests are reviewed under it.
4. For each pull request the repository owner counts: (a) findings the author or a human reviewer dismissed as false; (b) defects found later in code the pull request changed and traced to it, counted over the same window length after each merge; (c) job minutes of the review job.
5. The default changes, in a separate pull request, once the `code-review` pull requests show no more of (a), (b) or (c) than the baseline.

The diff review runs `/code-review` without `--comment`, as a departure from the plan agreed on #133: a call that reads third-party issue text would otherwise hold write grants, and its findings would skip the round bands. Whether `/code-review --comment` would post a review body of its own was not measured.

## Re-review Behavior

When a developer pushes fixes after a review:

```mermaid
flowchart TD
  A(Developer pushes fix) --> B(Workflow triggers on synchronize)
  B --> C(Shell: Minimize old Claude comments)
  C --> C2(Shell: Classify every thread and review)
  C2 --> D(Get full PR diff + previous threads and review bodies)
  D --> E{Previous Claude issue status}
  E -->|Fixed| F(Resolve thread + minimize as outdated)
  E -->|Still present| G(Leave thread open)
  D --> H(Triage bot reviewer comments)
  H --> L(Triage human reviewer comments)
  F --> I(Find new issues at this round's band)
  G --> I
  L --> I
  I --> I1(Take over this run's loss check result)
  I1 --> I2(Post inline comments)
  I2 --> J(Submit PR review with verdict)
```

## Permissions

The caller workflow must grant these permissions:

| Permission | Level | Purpose |
|------------|-------|---------|
| `actions` | read | Read the state of the pull request's workflow runs and jobs (the action's `github_ci` tools) |
| `contents` | read | Read repository files |
| `pull-requests` | write | Post the review, inline comments and thread replies; resolve threads |
| `issues` | write | Minimize outdated Claude comments and rewrite the run's progress comment (shell steps), and the action's progress comment |
| `id-token` | write | OIDC authentication |

The review step's tool access is restricted to:

- `Read`, `Grep`, `Glob`, `BatchTool` — codebase exploration (read-only)
- `mcp__github_inline_comment__create_inline_comment` — post inline review comments (built-in MCP tool)
- `mcp__github_ci__get_ci_status`, `mcp__github_ci__get_workflow_run_details`, `mcp__github_ci__download_job_log` — read workflow runs, jobs and job logs; `claude-code-action` adds these itself because `track_progress` is set
- `mcp__github_comment__update_claude_comment` — update the run's progress comment; added by the action for the same reason
- `Bash(gh pr diff:*)` — read PR diff
- `Bash(gh pr view:*)` — read PR metadata
- `Bash(/tmp/claude-review-tools/claude-review-gh:*)` — the wrapper, the only command that writes

The wrapper (`.github/scripts/claude-review-gh.sh`) replaces the former `Bash(gh api:*)` and `Bash(gh pr review:*)` grants, which admitted any REST or GraphQL call, and any review event, to a token that can write. It has four verbs, each with a fixed method and query, and refuses anything else without calling `gh`:

| Verb | Allowed only for | Call |
|------|------------------|------|
| `reply COMMENT_ID` (body on stdin) | the `comment_id` of a claude, bot or human thread | REST reply to that review comment |
| `resolve THREAD_ID` | the `thread_id` of a claude, bot or human thread | `resolveReviewThread` |
| `minimize NODE_ID` | the `node_id` of a claude or bot thread | `minimizeComment`, classifier `OUTDATED` |
| `review` (body on stdin) | — | `gh pr review --comment` on this pull request |

Identifiers are checked against `/tmp/classified-threads.json`, and the repository and pull request come from the read-only configuration, never from the model. Every body, for `reply` and `review` alike, goes on stdin as a quoted heredoc; a body passed as an argument is refused:

```bash
/tmp/claude-review-tools/claude-review-gh reply 123456789 <<'END_OF_BODY'
Fixed — this issue has been addressed in the current code.
END_OF_BODY
```

The wrapper also refuses a `reply` or `review` body that holds text shaped like a credential of the run: a GitHub installation token, a Claude token, a JWT, or the base64 value in which `actions/checkout` stores the job token. It posts nothing and does not repeat the text in its message. The check asks for a minimum number of characters after the opening of a token. A prefix alone, a pattern, or a token cut to fewer characters than that is not refused; a made-up token that reaches the minimum is, and so is a long name that happens to have the same shape. A token of the current GitHub format, `ghs_APPID_JWT`, is recognised by its JWT, so it is refused only where all three parts of the JWT are present. See [Credentials of the run](#credentials-of-the-run).

The other two Claude calls hold these grants and post nothing:

| Call | Grants |
|------|--------|
| Diff review (`code-review` only) | `Read`, `Grep`, `Glob`, `Bash(gh pr diff:*)`, `Bash(gh pr view:*)` |
| Loss check | `Read`, `Grep`, `Glob` |

The diff review holds no git grant, although `/code-review` was measured holding `git diff`, `git log` and `git show` on #133: their `--output=<file>` option writes any file the runner user can write, `.git/config` and `~/.gitconfig` included, and that call reads text anyone can write on a linked issue. The pilot therefore measures `/code-review` without git reads; a git call it attempts is denied and named in the verdict step's warning.

The verdict step warns on every run that lists the permission denials of each Claude call, by tool name and, for `Bash`, the first word of the command only (`<assignment>` where that word holds an `=`), so that a grant that fails closed is visible on every run. Where the review step itself failed, its denials are also printed with up to 300 characters of their input, as the failed-run reason below describes.

All three calls run with `--permission-mode dontAsk`: a call that needs permission and that no grant covers is denied, whereas in auto mode, the action's default, a safety review may allow it. Claude Code still runs its own set of read-only commands, such as `ls` or, where no rule denies it, `git status`, without a grant; the diff review and the review step deny `git`, `ps` and `pgrep` altogether, and the loss check has no `Bash`. The file-editing tools are removed from every call. The review step also names `git add`, `git commit`, `git push` and `git rm` in deny rules of their own, which closes the scripts through which the action would otherwise let it commit and push. A command longer than 10,000 characters is denied even where a grant covers it, so the prompt asks the reviewer to stay below that.

With these grants, no call can change the branch under review or any other branch, edit files in the checkout, or run builds or tests. This rests on the flags above and not on the token: `contents: read` limits the job's token, not the token of the Claude GitHub App that the action uses. Allow rules in the calling repository's own `.claude/settings.json` do not add to the grants: Claude Code ignores them in a workspace that has not been trusted, and neither this workflow nor the action marks it as trusted. Hooks in that file, which the action reads from the base branch, do run and are not covered by these flags; a hook that calls a file outside the paths the action restores, such as `.claude/`, runs the version of the pull request. Inline comments and the progress comment are written by the action's tools; every other write by a call goes through the wrapper.

### Credentials of the run

While a Claude call runs, the job holds the token of the Claude GitHub App, the job's own token and `CLAUDE_CODE_OAUTH_TOKEN`. What keeps them out of a public text depends on the channel:

| Channel or copy | What stops a credential |
|-----------------|-------------------------|
| `reply` and `review` | The wrapper refuses the body |
| Inline comments and the progress comment | The action's own redaction, which misses some forms, among them the base64 form and a token written with Markdown backslash escapes |
| Stored copies: `.git/config` (app token, in the URL of `origin`); the `git-credentials-*.config` file of `actions/checkout` in the runner's temporary directory (job token, in base64); `/proc`; and the arguments of the Claude process | Deny rules: every call denies reading `.git`, that file and `/proc`; the two calls that have `Bash` also deny `git`, `ps` and `pgrep` |

These controls narrow the routes and do not isolate the credentials. The tokens stay in the environment of the Claude process, a recursive `grep` over the checkout still reads `.git/config`, and a copy that is encoded in another way or split can pass every text check. The job log is a further channel, which the wrapper does not cover: where the review step fails, the log shows up to 300 characters of each denied call, and only GitHub's masking of the values it knows as secrets applies there.

## Usage

```yaml
name: Claude Code Review
on:
  pull_request:
    types: [opened, synchronize, ready_for_review, reopened]
concurrency:
  group: claude-review-${{ github.event.pull_request.number }}
  cancel-in-progress: true
permissions: {}
jobs:
  claude-review:
    uses: SchweizerischeBundesbahnen/github-workflows-polarion/.github/workflows/reusable-claude-code-review.yml@main
    permissions:
      actions: read
      contents: read
      pull-requests: write
      issues: write
      id-token: write
    secrets:
      CLAUDE_CODE_OAUTH_TOKEN: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}
    # Optional: direct Claude's attention to specific areas
    # with:
    #   extra_focus: "check backward compatibility of the API changes"
    #   review_engine: code-review  # pilot only; see review_engine above
```

Keep `cancel-in-progress: true` on the pull request's concurrency group. The check accepts a review from `claude[bot]` on any commit, submitted since the run started; the group cancels an older run before a newer run's review could certify it.

## Configuration

- **Reusable workflow**: `reusable-claude-code-review.yml`
- **Project rules**: `CLAUDE.md` in the calling repository
- **Secret required**: `CLAUDE_CODE_OAUTH_TOKEN`
- **Timeout**: 45 minutes per job, for up to three sequential Claude calls; the diff review and the loss check are each limited to 10 minutes, and the review step has the remainder
- **Check result**: a run is green only if `claude[bot]` submitted a review with a body (a review summary) since the run started, on any commit of the pull request; reviews are read once more after 10 seconds where the first read finds none or fails. A run without one is red, including a run that posted only inline comments, and its progress comment is prefixed with a banner saying so, the original text collapsed below it. Under `code-review`, a diff review that did not complete (no result record that is a success with a non-empty result) is also red, since that round reviewed no new code; the job log states why under `=== Reason (Review the diff with /code-review) ===`, and the rest of the verdict still runs before the step fails. A loss check that fails or does not run only warns; where its checking call did not complete, the job log states why under `=== Reason (Check rewritten prose for lost information) ===`. The one exception: a run where the action ran no review at all (an empty `conclusion`, most often its workflow validation skip) stays green with a `No Claude review` warning
- **Max turns**: 62 (measured maximum, see the workflow comment), reused unmeasured for the diff review and the loss check. A run the SDK stops at the limit (`error_max_turns`) stays red. A run that finishes successfully but whose `num_turns` exceeds the limit stays green with a warning, provided it posted a review. Any other failed run stays red. Where its result is an error, the job log states under `=== Reason (Run Claude Code Review) ===` the reason the action returned, as far as the result carries one: the result's error text (printed only for subtype `success` with `is_error` true, and withheld where a permission denial carries `auto_mode_unchecked` or the denials list is malformed, since the result may then hold the final assistant text), the first five `errors`, the API error status and the terminal reason (such as `blocking_limit`), each text cut to 500 characters; where it carries none of these, its subtype, cut the same way. `claude-result-reason.sh` prints this block, for the review step as for a diff review or a loss check that did not complete; for a result that is a success and not an error it prints no field
- **Progress tracking**: `track_progress: true` on the review step — shows visual "In progress" → "Completed" status, or is marked as having posted no review summary. The diff review and the loss check post no progress comment
- **Extra focus**: Optional `extra_focus` input to direct the review toward specific concerns; under `code-review` it is background context for the diff review and steers only the confirmation of its findings (see [review_engine](#review_engine))
- **Review engine**: Optional `review_engine` input, `legacy` (default) or `code-review`; see [review_engine](#review_engine)
