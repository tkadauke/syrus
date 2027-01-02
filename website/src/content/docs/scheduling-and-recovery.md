---
title: Scheduling and Recovery
description: How Syrus admits work, pauses it, resumes it, retries failures, and repairs stale execution state.
---

# Scheduling and Recovery

Syrus separates the operator-facing Job from the scheduler-owned work needed
to move it forward. This keeps retries, pauses, deploy interruptions, and
preemption visible without turning every internal state into a Job state.

## Recovery commands in Actions

Open **Recovery** in the Job toolbar or in Chat settings. If some commands
fail to load, choose **Retry** to refresh the list. In the target picker,
choose **Back** or press Escape to return to the commands.

For a target outside the current page, enter its ID, choose **Find target**
and select the matching record. For **Re-enqueue work**, choose a queued
Run or a queued Workflow still waiting for its first Run. If that Workflow
starts before confirmation, the request expires. **Repair queue affinity**
requires a stalled worker queue and a live replacement.

Administrators can choose **Recovery** commands for a single Job or select a
target by ID. Open the Job to use its current revision. For a train repair,
enter the failed train ID and check every member's approved commit. Only the
member identified by the conflict can be ejected.

Enter an audit reason and choose **Review**. Most repairs open a private chat
where you can confirm or reject the request. If the target or its supporting
evidence changes, start a fresh review. A review expires after five minutes.

- **Emergency land** requires an eligible branch, repository administration
  permission, the emergency landing feature and a matching Coding Mode chat.
  Confirm the commit there. This skips Syrus reviews and graders. GitHub branch
  protections still apply.
- **Replace PR branch** requires the source Workflow and the phrase
  `REPLACE PR BRANCH`. Check both commits before continuing.
- **Reset workspace** runs on the coding workspace worker. Enter the full
  checkout commit and type `RESET WORKSPACE`. **Discard and reset** discards
  uncommitted changes and local-only commits. The chat reports the result.
- **Repair provider evidence** accepts an availability record or a Run failure
  classification. Use `evidence-` or `classification-` before the numeric ID
  to distinguish records with the same number.

## Repeating work in chat with loops

Use `/loop <prompt>` to repeat one exact prompt in the current chat. With no
interval, the next iteration starts after the preceding loop turn finishes.
Use an interval such as `/loop 5m Check CI and address failures`, `/loop 2h
Review the latest results`, or `/loop 1d Summarize progress` for a fixed
cadence. Periodic loops have a one-minute minimum.

A loop never interrupts an active response. If an interval passes while the
chat is busy, Syrus retains one pending iteration instead of accumulating a
backlog. Every iteration receives the complete original prompt and identifies
its loop and iteration. Loops expire after 30 days by default and do not run
for deleted chats.

Starting another loop replaces the current one. `/loop pause` prevents new
iterations while preserving the loop, `/loop resume` restarts its cadence, and
`/loop stop` cancels it. Agents can perform the same operations with the
`start_loop`, `list_loops`, `pause_loop`, `resume_loop`, and `stop_loop` tools,
including stopping their own loop when further work is no longer useful.

Loops replay a specific prompt. A `/goal` instead pursues a completion
condition autonomously. Wakeups are one-shot chat reminders, while unattended
repository schedules create recurring repository work rather than chat turns.

## Work Intents and Work Units

A Work Intent records desired work: implement this Job, land this approved PR,
repair this CI failure, rebase this stack, or run this bundle.

A Work Unit records one attempt to satisfy that intent. It owns or links to
the workflow that is actually executing. A resume or retry-from-failed-step is
a continuation of the same unit when it is safe. A full retry or new landing
attempt is a new unit.

Most users do not need to see Work Intents and Units during normal review. The
admin UI exposes them so operators can debug admission control, dependency
gates, and preemption.

## Admission Control

Admission control decides whether work should start now. It considers current
worker pressure, active high-cost workflows, provider availability, repository
concurrency, and minimum progress floors.

When work cannot safely start, the unit is blocked or paused with a reason and
a next check time. Once resources improve, Syrus should resume the work rather
than leave half-started Jobs behind.

## Pause Reasons

Syrus can pause work for several reasons:

- manual pause by an operator,
- admission-control pressure,
- provider usage or quota limits,
- repository policy such as main-branch health enforcement,
- dependency gates,
- preemption by higher-priority work.

Manual pauses stay paused until an operator unpauses them. Automatic pauses
are reconsidered by the scheduler and reconciler.

## Preemption

Preemption is an intentional interruption. Syrus may stop lower-priority work
when a more important unit needs the same slot or when an epic-wide operation
must prevent conflicting job-level work.

Preempted work should explain what interrupted it and should be resumable or
retryable through the same recovery paths as other non-terminal interruptions.

## Reconciler

The reconciler is the background safety net. It looks for states that should
not persist:

- queued runs with no queue claim,
- queued runs stranded on a worker-specific queue after that worker disappears,
- workflows with no first run,
- stale running runs after worker death or deploy,
- terminal workflows still attached to active Jobs,
- closed Jobs with active workflows,
- paused work that is now eligible to resume.

The reconciler records what it found and what repair it applied. This is the
best audit trail when something gets unstuck without an operator clicking a
button.

After the queued-run grace period, a run stranded on a dead worker-specific
queue is rerouted automatically. Recovery keeps the same Run and priority,
clears the stale worker/storage affinity, and rechecks the queue immediately
before changing it so a returning worker or concurrent recovery wins without
duplicating work.

## Retry Semantics

The Job page evaluates repair actions before offering them. Actions that would
fail because a workflow was superseded, its workspace or provider session is
gone, active work or a Work Unit lock conflicts, no capable worker is live, or
the reviewed Job revision is stale are disabled or hidden with an explanation.
The server rechecks the same safety conditions when an action is submitted, so
a state change after the page loaded is refused rather than starting unsafe or
duplicate work.

When a failed attempt produced no changes or had no commits to publish,
**Close as not needed** records a successful outcome and satisfies success
dependencies. It is unavailable when the Job already has a pull request,
even if a follow-up produced no changes. In the Job header, choose
**More actions (⋯)** → **Abandon Job** and confirm to cancel active
work and close the Job as cancelled. Neither repair is available after landing or deployment.
Only the current execution owner or an administrator can close a Job.
Syrus checks this again when you confirm a closure in chat.
After either closure, reopen the Job before retrying a failed step or resuming a session.

Use **Hold relaunches** to pause scheduled retries, queued relaunches or a
Job that tripped runaway protection. Running work can finish. **Unpause**
releases the hold without changing dependencies or clearing other blockers.
Administrators can release stale Job and landing locks on the Job page.
Syrus checks the holder again and refuses release if any Run is live.

Syrus prefers the smallest safe retry:

- **Retry from source** reopens the failed step in the latest Workflow if its workspace was cleaned up, lost or corrupted, or its worker is unavailable. Syrus verifies a published snapshot, checkpoint, branch at the last successful mutation, or recorded PR head and checks the revision again after fetching. The agent starts a fresh session with a warning that the checkout excludes local edits and unpublished commits. Distributed graders use their own snapshot and cannot use this option. If the previous repair loop stopped for lack of progress, enter guidance in the confirmation dialog.
- **Retry failed step** continues the current attempt when the workspace and branch are still trustworthy. If the previous worker is gone, the retry can move to another capable worker. A chat agent can use `retry_job` in `failed_step` mode to add guidance to the attempt’s operator context. This lets you steer the next repair round before chat feedback is available without discarding the branch.
- Resume: continue after a pause or transient failure.
- Retry workflow: start a new workflow for the same desired work.
- Retry implementation: start a new implementation attempt when the previous
  output itself should not be trusted. This is also the way out when the agent
  reported it cannot proceed: the blocked attempt is retired first, so the Job
  does not have to be cancelled.

A retry whose failure came from something outside the Job -- the package
network, the GitHub API or the database -- waits for a health check of that
dependency before it runs. Waiting is not an attempt: it does not use a retry
and does not move the Job along its retry ladder, and it is bounded to one
hour, after which the retry runs anyway.

When a repository's base branch no longer exists on the remote, or its
`.syrus.yml` does not parse, the repository page shows the issue and pauses the
main-branch grading schedule. Syrus re-checks automatically and resumes grading
once the branch exists or the file parses again.

Cannot-proceed is reserved for permanent environmental or workflow-capability
gaps. Timeout, network/proxy, worker-capacity, dependency-preparation, and
inconclusive-grader reports are treated as retryable failures instead. A Job
with a genuinely blocked attempt is shown as blocked with the reported reason;
retrying it retires that attempt and releases its Job lock.

The operator-confirmed `retry_job` tool makes these choices explicit. Its
`auto` mode uses the recovery declared by the failed Step handler, after
workflow-level conditions and the work definition's retry policy are checked,
and never chooses a base refresh. A declaration can recommend rerunning the
same check, using a fresh agent session, resuming an interrupted session,
repairing with guidance, restarting a grader loop, running a recovery branch,
rebuilding a work unit, or starting a fresh implementation. A blocked agent's
question is resumed in its captured session with the operator's answer included
in the prompt. If no recovery is declared or the work definition rejects it,
automatic selection asks for an operator decision instead of silently starting
over from the base. `failed_step` keeps the failed workflow's immutable source,
`retry_from_source` rebuilds the checkout and retries the failed step,
`implementation` starts fresh from the current effective base, and
`refresh_base` restores a published checkpoint onto that base and requires an
audit reason. A multi-Job request is preflighted as a whole, confirmed once,
and launched in dependency order. A selected dependent waits for its upstream
refresh workflow to succeed and is not launched if that upstream refresh
fails. Each Job keeps its own success or failure outcome.

### Retry an agent or resolve a review

After an agent reaches its turn limit, the Job recovery card can offer
twice the previous limit, up to 1,000 turns. The change applies to one Run.
You can also select a healthy alternate provider allowed by the routing
rule for that step. Both options start a fresh session.

After fixing provider credentials, choose **Check credentials and retry**
for the affected provider. Syrus checks that account on a worker. Only a
successful check can start one retry of the same failed Run. If the check
fails, refresh the Job to see the result and verify your credentials.
Repeated requests share the same queued or running check. If it stalls for
three minutes in either state, request another check to replace it.
In chat, call `retry_job` with one `job_id` and `mode: "agent_retry"`
to list choices. Repeat with the returned `choice` to request confirmation.

On a failed Job, look beside the retry controls under **Failed review overrides**.
If a required or optional reviewer could not run, never submitted a result, or
could not capture evidence, check the cause and try to fix it first. If you
accept the risk, verify the review and commit, enter a reason and select
**Confirm override**. Syrus records who made the exception and why, keeps the
failed Run, and continues without that review’s approval for this commit only.
A new commit needs fresh review. If you cannot override, the Job shows why,
for example a changed commit or insufficient permissions.

A request for changes is a separate decision. If a panel fails, **Failed review
overrides** can offer individual votes even when you cannot skip the review.
Overriding one vote retries the panel and counts that vote as approval for this
revision. Other votes still apply.

In the Workflow graph, an authorized operator can override a panel’s verdict
before repair starts. Member votes remain visible.

In chat, ask to “override the failed review” and name the Job. The agent uses
`inspect_workflow_outcome_overrides` to explain the options and consequences.
After agreement, it calls `request_workflow_outcome_override` once with the
Job ID, selected fingerprint and reason. Confirm the pending action to apply it.

In Coding Mode, `refresh_push_credentials` renews the GitHub App token or
reads the current personal access token for the attached checkout. It
checks repository access without pushing changes or exposing the token.

### Rerun failed graders

Choose **Rerun failed graders** on the Job or use `retry_job` with
`mode: "rerun_graders"` to retry failed, timed-out and infrastructure-failed
distributed shards at the same commit. Passing shards keep their results.
This works after workspace cleanup and after the grade loop exhausts its
attempts. After cleanup, the Summary tab recommends this rerun first when
available. Choose **Restart implementation** if you need a fresh attempt.
Syrus checks the snapshot ref and restores a missing ref from the
exact commit when available. A conflicting ref or an unavailable commit
stops the rerun.

Syrus may initially recommend the narrower failed-step recovery after a
post-implementation failure. If that is insufficient, an operator can
explicitly request and confirm `implementation` as an escalation to a fresh
attempt, even after the in-place retry fails. This does not broaden automatic
retry selection, and the usual conflict, passing-PR, duplicate-retry, and
landing-recovery safety checks still apply. The confirmation and new workflow
retain the requested mode and source failure context in their audit data.

When a provider reaches a usage, rate, turn, or context limit, Syrus can
retry the failed agent step on a healthy alternate allowed by its routing
rules. For a transient provider failure, Syrus first tries to resume the
session and then tries a fresh session. A switch starts a fresh session
in the same Workflow and never raises the turn budget.

For a recognized Syrus code defect, automatic recovery waits until Syrus
runs a different revision from the one that failed. It retries the step
once. If the defect recurs, another deployment does not grant another
automatic retry. Unclassified application errors require operator review.

Automatic retries stop early for a failure that keeps coming back unchanged.
A rerun of a step that fails with exactly the same error as the run before
it is not rerun again in place; Syrus moves on to a fresh attempt instead.
Once a Job has failed the same step with the same error four times, across
in-place reruns and fresh attempts together, Syrus stops retrying and holds
the Job for an operator with the retry budget marked exhausted. Lost workers,
rate and usage limits, and lost workspaces are not counted this way: their
retries already change the conditions. Neither are outages of GitHub, the
agent provider, or a package registry: Syrus keeps retrying those on a
widening backoff for up to 90 minutes, so an outage ends with the work
carrying on rather than waiting for an operator.

An automatic retry answers one failed attempt, and it is dropped once that
attempt no longer matters: when the failed workflow later succeeded, or a
newer attempt at the same Job has started since. The newer attempt's own
failures are what get retried, so a retry scheduled for an older attempt never
re-implements a Job that a later attempt already finished.

Agent-produced commits can be preserved through checkpoint refs, so a later
retry can recover useful work even if the original workspace disappeared.

### Last-resort authenticated manual repair

Deterministic recovery actions remain the preferred option. For exceptional
repairs they cannot express, an operator can request a manual agentic Run with
break-glass GitHub access. This requires a separate confirmation that names the
repository, GitHub App identity, requested permissions, expected remote
outcomes, and external-write risk; destructive operations require an additional
explicit declaration.

Confirmation starts a `break_glass_repair` Workflow. Its repair agent stops
after 15 minutes or 100 provider-reported tool calls per Run, whichever comes
first. Exhausting either budget requires operator review.

With `base: failed_workflow_workspace`, Syrus prefers a capable worker with
access to the failed workspace. The repair gets a writable copy including
staged, unstaged and untracked files. The original stays untouched.
Before each step, Syrus replaces local Git settings with a clean configuration
and disables hooks. The repair stops if Git metadata redirects exclude-file
writes outside the checkout. The agent must explicitly commit the intended
repairs in this copy.
Syrus skips the push if the snapshot HEAD is unchanged. With push enabled,
a committed revert can still be published even if it removes the entire PR diff.
If the workspace is gone, Syrus restores a published snapshot, checkpoint
or recorded PR head and warns the agent that local edits are missing.
The repair stops if copying fails or no verified source is available.

The repair reserves the Job and the locks held by its waiting work. A running
unit must finish before the repair can start. While the repair is queued,
blocked, or running, automatic reconciliation skips the Job and retries wait.
If a repair with GitHub access fails, start a new repair and confirm its
permissions again. Retry and Resume cannot reuse the original grant.

To grant the active repair Step state tools for this Job, request
`state_mutations: true` with `github_access: true` and confirm the listed
permissions. GitHub access alone leaves state mutations disabled.
When push is enabled, the confirmation fixes the repository, branch and PR.
Changing the target stops publication and requires a new confirmation.
`job_transition` uses the same 13 events as `force_state_transition`.
`workflow_transition` accepts only `cancel`, `dismiss` and
`resume_for_execution_takeover`. Other events, including `fail`, can trigger
changes that the repair cannot undo. Both Workflow cancellation tools refuse
to act when a custom cancellation hook, a live process, pending feedback or
a pending Job closure could cause additional effects. Cancellation and
retirement also refuse to act on a WorkUnit with active children, which
may belong to another Job. Direct Job, Step and Run transitions must be
permitted in the current state. They do not trigger automatic follow-up
work during repair. Syrus checks the resulting graph before resuming automation. The agent can use `release_lock` for a stale
or terminal holder, `retire_work_unit` for terminal cleanup, `cancel_stale_work`
for one stale Workflow, and `reenqueue_work` for one queued Run.
Syrus records the queue job ID before dispatch. If the journal transaction
rolls back, Syrus discards the request. The ID alone does not confirm delivery.
`set_column` accepts only the Job's `branch_name` or `pr_number` and requires
both the expected old value and the new value. Each successful operation
records one journal entry under the confirming administrator's identity.

Syrus offers break-glass access only when no earlier repair on the failure’s
ladder can run. A newer attempt supersedes the old failure. Without a
current classified failure, ordinary options such as approval or a fresh
attempt take precedence. Syrus checks again when you confirm.
After the agent finishes, Syrus checks the Job’s state, ownership
locks, cleanup and required reviews against the current commit.
A valid repair triggers one reconciliation pass.
If the repair fails or leaves invalid state, Syrus restores journaled changes
in reverse order. This includes start and finish times, the Job’s previous
commit count behind the base branch, approval evidence and details of
blocked work. When a repair cancels a Workflow, Syrus defers workspace
deletion to routine cleanup so a rollback can reuse the checkout.
It attempts the recorded GitHub reversals and pauses the Job
with `break_glass_invalid_state`. Check the Run log for failed checks and
any reversal that needs manual attention. If a GitHub ref has moved since
the repair, Syrus leaves it alone and reports an incomplete reversal.
The final push requires a new branch or a fast-forward from the observed
tip. If another writer has already published the same commit, Syrus skips
the reversal for that push. Before restoring issue or PR fields or a label
set, Syrus checks that they still match GitHub’s response to the repair.
If they differ or the response was incomplete, review the changes manually.
Another repair requires fresh confirmation. Syrus never retries a failed
break-glass run automatically.

Syrus records who confirmed manual and break-glass runs. For break-glass
writes, it also records how to undo each change. The GitHub broker supports
issue and PR edits, labels, new comments and Git pushes. Use an authorized
Git push for branch updates. The broker refuses REST ref updates because
they cannot require an exact starting commit. If GitHub returns a label
set inconsistent with the requested change, Syrus records the response
and leaves the labels for manual review during rollback.

Run a separate worker built from your matching worker image with
`docker build -f Dockerfile.break-glass --build-arg WORKER_IMAGE=<worker-image> -t syrus-worker-break-glass .`.
This image installs the GitHub CLI and advertises `toolchain:gh_broker`.
Keep that token if you override `SYRUS_WORKER_CAPABILITIES`. Without a live
broker worker, the repair waits. A failed `gh` check blocks the repair agent.
Distributed graders keep their own platform and toolchain requirements. For
example, a Linux broker can run the repair while a regular macOS worker runs
a macOS grader.

Syrus mints a short-lived credential for that Run and repository only, exposes
authenticated repository-scoped `gh api` and Git transport only inside the
authorized manual step. High-level GraphQL-backed `gh` commands are unavailable.
Direct Git pushes require destructive authority; ordinary committed output
continues through Syrus's normal publication step. Syrus audits remote
operations without retaining the secret. Other repositories
are rejected. After publication, Syrus independently reads the provider state
to verify declared branch SHAs, pull-request state/base, labels, or comments.
The agent's summary alone cannot make the Workflow succeed. Failed verification
fails the Workflow while retaining recovery evidence. Ordinary implementation,
grader, reviewer, and manual Runs receive no GitHub credential.
Use `local_head` as the expected branch SHA when the remote branch must equal
the exact implementation commit produced by the manual Run.

When no previous output should survive, an administrator can request a full
Job reset from chat. Confirmation shows and removes the pull request, branch,
checkpoints, and active workflows, while preserving old workflow and run
history as superseded audit evidence. Syrus then evaluates dependencies again:
blocked Jobs remain blocked, while eligible Jobs start fresh from their current
effective base. Landed work, active landing or merge-train work, and stack
parents with live dependent branches must first resolve the named conflict.

Administrators can also replace one Job dependency atomically, preventing the
Job from briefly appearing dependency-free and starting between separate
remove and add operations. The replacement preserves the prior satisfaction
policy by default and validates repository, cycle, and Epic-chain rules.

For a failed workflow whose completed mutations are still useful but whose base
has moved, an operator can confirm a base-refresh retry. Syrus restores the
published checkpoint into a new workflow, resolves the current effective base
(including stacked parent branches) again when the rebase starts, repairs
rebase conflicts when necessary, publishes a new immutable source snapshot,
and reruns setup and validation before the normal PR-publication steps. The
historical workflow stays immutable.

## Provider Availability

Provider availability is tracked per user/provider/account. Usage-limit
signals can pause matching work, while successful evidence can clear a hard
rate-limit circuit. Low remaining quota is a warning unless it crosses the
configured per-agent threshold. A pause holds new work and the agent steps of
work already running; a started workflow's deterministic steps (graders, the
grader collect, landing) keep running and the workflow waits at its next agent
step.

Operators can recheck usage and, when appropriate, override a provider pause.
Overrides should be used when the account situation changed outside Syrus,
such as buying extra credits or switching credentials.
# Correcting execution placement

Operators can correct a Job's execution profile from the Job management page
before work starts. The control shows the current and replacement capabilities,
compatible-worker availability, and requires an audit reason. It is available
for triage/backlog Jobs and queued initial Workflows only while no Run has
started and no mutable workspace exists. Once execution begins, create a fresh
attempt with the required placement instead of moving its workspace between
hosts.

The profiles keep Linux, macOS desktop, and iOS/Xcode distinct: selecting
macOS desktop does not request Xcode or an iOS simulator.
