# Claude Code Review Workflow

Automated code review using [Claude Code Action](https://github.com/anthropics/claude-code-action) on pull requests, implemented as a reusable workflow.

## Architecture

This repository provides a **reusable workflow** (`reusable-claude-code-review.yml`) that any repository in the organization can call. This repo also uses it internally via a thin caller workflow (`claude-code-review.yml`).

```
calling-repo/.github/workflows/claude-code-review.yml
  └─ uses: SchweizerischeBundesbahnen/github-workflows-polarion/.github/workflows/reusable-claude-code-review.yml@main
```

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
- PRs from forked repositories

### Concurrency

Only one review runs per PR at a time. If a new push arrives while a review is in progress, the running review is cancelled and a new one starts.

## Review Process

The steps are ordered so that all housekeeping (minimization, thread processing, triage) runs before the "find issues" analysis phase. This prevents Claude from short-circuiting when it finds no new issues.

```mermaid
flowchart TD
  A(PR opened, pushed, or ready) --> B(Author is bot or fork)
  B -->|Yes| Z(Workflow skipped)
  B -->|No| C(Checkout repository)
  C --> D(Shell: Minimize outdated Claude comments)
  D --> D2(Shell: Classify review threads and PR-level reviews)
  D2 --> E(Step 1: Read CLAUDE.md and project conventions)
  E --> F(Step 2: Get PR diff + read classified threads and reviews)
  F --> G(Step 3: Process previous claude bot review threads)
  G --> H(Step 4: Triage bot reviewer comments)
  H --> I(Step 5: Triage human reviewer comments and PR-level reviews)
  I --> J(Step 6: Analyze PR diff for new issues)
  J --> J2(Step 7: Post inline comments)
  J2 --> K(Step 8: Submit PR review with verdict)
```

### Pre-step A: Minimize Outdated Comments (shell)

A dedicated shell step (not part of the Claude prompt) runs **before** the review. It finds all previous PR comments authored by `claude[bot]` that match summary or tracking patterns and minimizes them as outdated. This is a shell script, not a Claude instruction, so it always runs regardless of what Claude decides to do.

### Pre-step B: Classify Review Threads (shell)

A second shell step fetches review threads (up to 100) via GraphQL (including `author { login __typename }`) and classifies each thread deterministically into categories:

| Category | Criteria | Used in |
|----------|----------|---------|
| `claude` | `__typename == Bot` and `login == "claude"` | Step 3 |
| `bot` | `__typename == Bot` and `login != "claude"` | Step 4, Bot Review Triage |
| `human` | `__typename == User` and `login != PR author` | Step 5, Human Review Triage |
| `pr_author` | `login == PR author` | Excluded from triage |

The classified JSON is written to `/tmp/classified-threads.json` and read by Claude in step 2. This ensures thread classification is deterministic — Claude uses the pre-classified categories for both triage (steps 3-5) and summary (step 7), preventing misattribution.

**Why shell, not prompt?** GraphQL returns Bot app logins without the `[bot]` suffix (e.g. `claude` not `claude[bot]`). Prompt-based classification was unreliable: Claude would re-classify threads independently in the summary step, ignoring the filtering logic from earlier steps and misattributing bot threads to human reviewers.

### Step 1: Learn Project Context

Claude reads `CLAUDE.md` and referenced files to understand code conventions, architecture decisions, and review standards.

### Step 2: Gather Review Context

- **Full PR diff** — reviews the complete diff (not just the last commit)
- **Pre-classified threads** — reads `/tmp/classified-threads.json` (from pre-step B) containing all review threads with deterministic category assignments
- **REST comments** — fetches via REST API to get `node_id` for minimize mutations

### Step 3: Process Previous Review Threads

For every unresolved thread in `claude_threads` (from pre-classified JSON), Claude reads the **current file content** (not just the diff) to determine if the issue still exists:

| Classification | Action |
|---------------|--------|
| **Fixed** | Resolve the thread and minimize the comment as outdated |
| **Still present** | Leave thread open, count in summary |
| **Already resolved** | Skip |

### Step 4: Triage Bot Reviewer Comments (Copilot, Greptile, etc.)

Claude triages comments from all bot reviewers using `bot_threads` from the pre-classified JSON. For Copilot specifically, it first checks if the check run exists and polls every 30 seconds (up to 5 minutes) if still running.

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

### Step 6: Analyze the PR Diff

This is the core review step. Claude reads each changed file and analyzes the new code for issues:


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

### Step 7: Post Inline Comments

For each issue found in step 6, Claude posts an inline comment using `mcp__github_inline_comment__create_inline_comment` (built-in MCP tool, no Docker required). Comments are anchored to the specific diff lines where the issue occurs.

### Step 8: Submit PR Review

A formal GitHub PR review is submitted via `gh pr review`. This shows in the PR's "Reviews" sidebar (not buried in the comment timeline).

Claude **always** uses `--event COMMENT`. It never uses `REQUEST_CHANGES` or `APPROVE`:

- **`REQUEST_CHANGES`** from a bot creates a merge blocker that only the bot can dismiss — the PR author cannot clear it.
- **`APPROVE`** from a bot can silently satisfy branch protection approval requirements, bypassing human review gates.

Severity is communicated through inline comments and the confidence score, not the review event type.

The review body heading varies based on findings:

| Scenario | Heading |
|----------|---------|
| Claude found issues | `## Claude Code Review Summary` |
| No issues, no open bot/human reviewer findings | `## ✅ No issues found` |
| No Claude issues, but valid bot/human reviewer findings left open | `## ℹ️ No new issues found — N bot reviewer finding(s) and M human reviewer finding(s) acknowledged` |

Each summary includes collapsible sections:

- Confidence score (1-5) with brief assessment
- Bot Review Triage (omitted if no bot reviewer threads were found)
- Human Review Triage (omitted if no human reviewer threads were found)
- Table of important files changed

**Confidence scale:**

| Score | Meaning |
|-------|---------|
| 5/5 | Simple, clear changes — fully understood |
| 4/5 | Well-structured changes — high confidence |
| 3/5 | Complex changes — some areas need human judgment |
| 2/5 | Very complex or unfamiliar domain |
| 1/5 | Unable to meaningfully assess |

## Re-review Behavior

When a developer pushes fixes after a review:

```mermaid
flowchart TD
  A(Developer pushes fix) --> B(Workflow triggers on synchronize)
  B --> C(Shell: Minimize old Claude comments)
  C --> D(Get full PR diff + previous comments)
  D --> E{Previous Claude issue status}
  E -->|Fixed| F(Resolve thread + minimize as outdated)
  E -->|Still present| G(Leave thread open)
  D --> H(Triage bot reviewer comments)
  H --> L(Triage human reviewer comments)
  F --> I(Analyze diff for new issues)
  G --> I
  L --> I
  I --> I2(Post inline comments)
  I2 --> J(Submit PR review with verdict)
```

## Permissions

The caller workflow must grant these permissions:

| Permission | Level | Purpose |
|------------|-------|---------|
| `contents` | read | Read repository files |
| `pull-requests` | write | Post review comments |
| `issues` | write | Manage PR comments/threads and minimize outdated comments via API |
| `id-token` | write | OIDC authentication |

Claude's tool access is restricted to:

- `Read`, `Grep`, `Glob`, `BatchTool` — codebase exploration (read-only)
- `mcp__github_inline_comment__create_inline_comment` — post inline review comments (built-in MCP tool)
- `Bash(gh pr review:*)` — submit formal PR review with verdict
- `Bash(gh pr diff:*)` — read PR diff
- `Bash(gh pr view:*)` — read PR metadata
- `Bash(gh api:*)` — manage review threads and comments

No write access to the repository. No ability to run builds, tests, or modify files.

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
      contents: read
      pull-requests: write
      issues: write
      id-token: write
    secrets:
      CLAUDE_CODE_OAUTH_TOKEN: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}
    # Optional: direct Claude's attention to specific areas
    # with:
    #   extra_focus: "check backward compatibility of the API changes"
```

Keep `cancel-in-progress: true` on the pull request's concurrency group. The check accepts a review from `claude[bot]` on any commit, submitted since the run started; the group cancels an older run before a newer run's review could certify it.

## Configuration

- **Reusable workflow**: `reusable-claude-code-review.yml`
- **Project rules**: `CLAUDE.md` in the calling repository
- **Secret required**: `CLAUDE_CODE_OAUTH_TOKEN`
- **Timeout**: 30 minutes per review
- **Check result**: a run is green only if `claude[bot]` submitted a review with a body (a review summary) since the run started, on any commit of the pull request; reviews are read once more after 10 seconds where the first read finds none or fails. A run without one is red, including a run that posted only inline comments, and its progress comment is prefixed with a banner saying so, the original text collapsed below it. The one exception: a run where the action ran no review at all (an empty `conclusion`, most often its workflow validation skip) stays green with a `No Claude review` warning
- **Max turns**: 62 (measured maximum, see the workflow comment). A run the SDK stops at the limit (`error_max_turns`) stays red. A run that finishes successfully but whose `num_turns` exceeds the limit stays green with a warning, provided it posted a review. Any other failed run stays red. Where its result is an error, the job log states under `=== Reason ===` the reason the action returned, as far as the result carries one: the result's error text (printed only for subtype `success` with `is_error` true, and withheld where a permission denial carries `auto_mode_unchecked` or the denials list is malformed, since the result may then hold the final assistant text), the first five `errors`, the API error status and the terminal reason (such as `blocking_limit`), each text cut to 500 characters
- **Progress tracking**: `track_progress: true` — shows visual "In progress" → "Completed" status, or is marked as having posted no review summary
- **Extra focus**: Optional `extra_focus` input to direct the review toward specific concerns
