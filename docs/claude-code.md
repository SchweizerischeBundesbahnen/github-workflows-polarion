# Claude Code Workflow

On-demand Claude Code assistant triggered by `@claude` mentions, implemented as a reusable workflow.

## Architecture

`reusable-claude.yml` wraps [`anthropics/claude-code-action`](https://github.com/anthropics/claude-code-action). Any repo in the org can call it via a thin caller workflow. This repo dogfoods it via `claude.yml`.

```
calling-repo/.github/workflows/claude.yml
  └─ uses: SchweizerischeBundesbahnen/github-workflows-polarion/.github/workflows/reusable-claude.yml@main
```

## Trigger Conditions

The caller subscribes to four events and the reusable job filters them:

| Event | When it fires |
|-------|---------------|
| `issue_comment` (created) | Someone comments on an issue or PR |
| `pull_request_review_comment` (created) | Someone comments on a PR diff line |
| `pull_request_review` (submitted) | Someone submits a PR review |
| `issues` (opened, assigned) | An issue is opened or assigned |

A run is only dispatched when **all** of the following hold:

- The triggering actor is not a bot (`sender.type != 'Bot'`)
- The event payload contains the string `@claude` in the relevant field (comment body, review body, issue body, or issue title)

### Fork Pull Requests

Claude does not work on a pull request from a fork, because `claude-code-action` skips it unless the input `allow_fork_prs` is `true`, which this workflow does not set:

| Mention in | Mentioned by | Result |
|------------|--------------|--------|
| Conversation comment | Actor with write access | The action logs a warning and succeeds without starting Claude |
| Conversation comment | Actor without write access | The action fails |
| Review or review comment | Anyone | In a public repository, the run receives no secrets and Claude does not start |

The reasons are in [`claude-code-review.md`](claude-code-review.md#fork-pull-requests).

## Permissions

The caller must grant the following at the job level:

| Permission | Level | Purpose |
|------------|-------|---------|
| `contents` | read | Read repository files |
| `pull-requests` | read | Read PR metadata |
| `issues` | read | Read issue metadata |
| `id-token` | write | OIDC authentication for `claude-code-action` |
| `actions` | read | Let Claude read CI results on PRs |

The reusable workflow itself declares the same permissions at the job level. Top-level permissions are `{}`.

### Credentials of the run

- **Removed before the session**: the job token in the URL of `origin`. A step puts it there for the action's branch setup, and the action overwrites that URL. `actions/checkout` does not persist it, because the action neither removes nor redacts that base64 copy.
- **Still readable by the session**: the app token, in the URL of `origin`; the app token, the job token and `CLAUDE_CODE_OAUTH_TOKEN`, in the environment that the action gives to Claude; the app token and, on pull requests, the job token, in the `--mcp-config` argument of the Claude process and in the environment of the MCP servers it configures; and the job token, `CLAUDE_CODE_OAUTH_TOKEN` and the OIDC request token, in the environment of the action's own process, through `/proc`, because that process runs as the same user. The action removes the OIDC request token from the environment that it gives to Claude.

Of what a session writes, only the progress comment is redacted, by common token formats. A commit is checked by GitHub's push protection, where the repository has it enabled. The step summary and what a shell command sends are not checked. A re-encoded or split token can pass every check.

## Usage

```yaml
name: Claude Code
on:
  issue_comment:
    types: [created]
  pull_request_review_comment:
    types: [created]
  issues:
    types: [opened, assigned]
  pull_request_review:
    types: [submitted]
permissions: {}
jobs:
  claude:
    uses: SchweizerischeBundesbahnen/github-workflows-polarion/.github/workflows/reusable-claude.yml@main
    permissions:
      contents: read
      pull-requests: read
      issues: read
      id-token: write
      actions: read
    secrets:
      CLAUDE_CODE_OAUTH_TOKEN: ${{ secrets.CLAUDE_CODE_OAUTH_TOKEN }}
```

## Configuration

- **Reusable workflow**: `reusable-claude.yml`
- **Secret required**: `CLAUDE_CODE_OAUTH_TOKEN`
- **Timeout**: 30 minutes per run
- **Max turns**: 30 (cost/runaway guard)
- **Model**: `opus` (short alias — auto-upgrades to latest Opus generation)
- **Progress tracking**: `track_progress: true` — posts a sticky "Claude is working..." comment with live checklist
- **CI access**: `additional_permissions: actions: read` — enables `mcp__github_ci__*` MCP tools so Claude can read CI logs when asked "@claude why did this fail?"
- **Checkout depth**: `fetch-depth: 1` (shallow; the action fetches more if it needs to)
- **Failure reason**: where `claude-code-action` fails, the step "State why Claude Code failed" states in the job log, under `=== Reason (Run Claude Code) ===`, why the action returned: the error text of a result that is a success with `is_error` true (withheld where a permission denial carries `auto_mode_unchecked` or the denials list is malformed), the first five `errors`, the API error status and the terminal reason, each text cut to 500 characters and printed as ASCII-escaped JSON, with the same bounds as the review workflow (see [`claude-code-review.md`](claude-code-review.md#configuration)). The step runs an inline copy of `.github/scripts/claude-result-reason.sh`, because this job has no checkout of this repository that the session could not have written to. `.github/scripts/tests/test_claude_result_reason.sh` runs its cases against the copy and fails where the copy and the script differ, so change both together

## Relationship to `reusable-claude-code-review.yml`

The two workflows serve different purposes and should not be confused:

| Workflow | Trigger | Purpose |
|----------|---------|---------|
| `reusable-claude-code-review.yml` | `pull_request` events | Automated code review on every PR push |
| `reusable-claude.yml` | `@claude` mentions in issues, comments, and reviews | On-demand assistant for ad-hoc tasks |

Both use `anthropics/claude-code-action` and the same `CLAUDE_CODE_OAUTH_TOKEN` secret, but they run independently.
