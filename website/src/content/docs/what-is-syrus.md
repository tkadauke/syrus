---
title: What is Syrus?
description: The product model behind Syrus and the issue-to-PR loop it automates.
---

# What is Syrus?

Syrus is a self-hosted, multi-user harness for coding agents. It turns
structured software intent into pull requests while keeping the
deterministic plumbing outside the model.

The common GitHub issue loop is:

```text
GitHub issue
  -> Syrus poller, scheduled every 5 minutes
  -> Job
  -> Workflow
  -> agent Run
  -> commit
  -> pull request
```

Syrus does not try to be the coding model. It runs configured provider
plugins such as Claude, Codex, Antigravity, or Muse, gives them a repository
workspace and a bounded prompt, records what happened, and handles the
surrounding lifecycle: clones, branches, setup commands, transcripts, diffs,
retries, rebases, PR creation, follow-up feedback, and cleanup.

## The 30-Second Version

You register a GitHub repository in Syrus and choose a trigger label,
usually `syrus`. Repository polling runs every 5 minutes by default, as
declared by `poll_repositories` in `config/recurring.yml`; when
an issue gets that label, Syrus creates a Job,
checks out the repo in a worker-managed workspace, runs preparation
commands, invokes the configured agent, captures the resulting diff, asks
for PR copy, pushes a branch, and opens a pull request.

After the PR exists, Syrus keeps watching it. New human review feedback
creates a follow-up Workflow on the same branch; automated comments from
the Syrus GitHub App bot are ignored. Failing checks can create a CI
repair Workflow. If the branch becomes unmergeable, Syrus can run its
rebase workflow. Operators can also retry, cancel, run direct Jobs, or
schedule recurring prompts.

## Ways Work Starts

Syrus has one execution model with several entry points:

| Entry point | What creates the Job | Typical use |
| --- | --- | --- |
| [GitHub issue](/docs/features#repository-automation) | A repository issue gets the trigger label, either directly in GitHub or by delegation from the Syrus repository issues panel. If the issue already has a linked external PR, Syrus creates the Job as implemented and ready for review. | Normal issue-to-PR work that should stay visible in GitHub planning. |
| [Video walkthrough](/docs/video-walkthroughs) | A narrated screen recording is attached from the chat composer, analyzed, and turned into proposal cards through the same chat proposal flow. | Bug reports, UI polish, QA passes, and "watch what I mean" work where showing the problem beats writing a full ticket. |
| [Chat proposal](/docs/features#chats) | An operator discusses work in chat; the agent drafts Job, Epic, GitHub issue, or scheduled-task proposal cards, and confirmation creates the executable work. | Planning with context, grouping related work, routing to backlog, attaching media, or starting work without first writing a GitHub issue. |
| PR feedback | A human comment or review on a Syrus-owned PR. | Follow-up commits on the same branch after review. |
| CI failure | A failing check on a Syrus-owned PR. | Bounded repair attempts without asking a human to re-prompt the agent. |
| Scheduled task | A recurring cron task or one-shot fire time. | Repeated repository hygiene, dependency chores, docs sweeps, or other periodic maintenance. |
| Rebase | Merge-state polling sees a controlled PR branch become unmergeable. | Keep an open PR current with the base branch. |

Chat proposals can materialize direct Jobs, Epics with child Jobs, GitHub
issues, or scheduled tasks. All of those sources still use the same Job,
Workflow, Step, and Run records as issue-driven work. The source is different;
the operational contract is the same.

In the chat's **Jobs** panel, select proposals under **Proposed** and choose
**Implement** or **Backlog**. Syrus processes prerequisites first and shows
any errors alongside the affected proposal titles. Successful filings remain
in place. Each chat receiving results acknowledges the batch once, after its
current turn if busy.

The poll-driven entries above are all scheduled in `config/recurring.yml`:
repositories, input sources, pull requests, external PRs, checks/merge state,
deployment stages, and scheduled-task/plugin ticks are explicit jobs rather
than inbound GitHub callbacks.

## What Syrus Owns

Syrus owns the parts that should be predictable:

- Polling GitHub for issues, PR feedback, checks, mergeability, and
  scheduled work.
- Creating Jobs, Workflows, Steps, and Runs with auditable state.
- Preparing the repository with `.syrus.yml` or lockfile detection.
- Running the selected agent provider with the right prompt and context.
- Capturing transcript, diff, cost metadata, branch SHA, and PR copy.
- Pushing branches, opening PRs, updating existing PRs, and cleaning up
  workspaces.

The agent owns the part that benefits from reasoning: reading the code,
making the change, resolving conflicts when deterministic Git cannot,
running tests when possible, and explaining what it did.

That split is the product thesis. Clone management, branch naming,
environment setup, workflow state, transcript capture, PR opening, and
force-with-lease rebases are ordinary software automation problems. Syrus
keeps those deterministic. Code interpretation and change design are the
agentic parts, so Syrus gives the model enough context to work without
making it remember how the harness should operate.

## Product Shape

Syrus is built for teams that want agentic code work without handing
their repositories, credentials, and audit trail to a hosted service.

It is:

- **Self-hosted**: run the web app, worker, database, and workspace volume
  on infrastructure you control.
- **Bring-your-own-key**: each user supplies their GitHub and agent
  credentials; credentials are encrypted in the Syrus database.
- **Multi-user**: one deployment coordinates work across users and
  repositories while preserving per-user credentials and defaults.
- **GitHub-native**: issues, labels, comments, checks, branches, and pull
  requests remain the system of record for code review.

It is not:

- A hosted SaaS.
- A replacement for code review.
- A hardened sandbox for arbitrary untrusted repositories.
- A custom model or a new agent loop competing with every provider.

## The Core Terms

Syrus uses these terms everywhere:

| Term | Meaning |
| --- | --- |
| Epic | A repository-local group of related Jobs for larger goals that need sequencing. |
| Job | The long-lived thread for one issue, scheduled task fire, or direct prompt. It owns the repository, source prompt, branch, PR number, priority, provider, dependencies, and final closure reason. |
| Workflow | One attempt to move a Job forward. Trigger kinds include `initial`, `pr_comment`, `chat_feedback`, `ci_failure`, `retry`, `manual`, and `rebase`. |
| Step | A stage inside a Workflow, such as `prepare`, `implement`, `summarize`, `pr_open`, `respond`, `auto_rebase`, or `force_push`. |
| Run | One execution of a Step, with prompt, transcript, provider metadata, captured diff, head SHA, PR copy, and outcome. |

The distinction matters operationally. A Job survives across review
comments, retries, CI fixes, and rebases. Each new attempt is a Workflow.
Each Workflow is broken into Steps so deterministic service work and
agentic work are visible. Each Step execution gets a Run so transcripts
and diffs are not overwritten when Syrus retries or follows up.

Read [Concepts](/docs/concepts) for the state machines and
[Workflows](/docs/workflows) for the built-in pipelines.
