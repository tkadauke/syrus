---
title: Workflows
description: Templates that define what an agent does for each trigger kind.
---

# Workflows

A Workflow template is a named sequence of Steps tied to a trigger kind.
When something happens, such as a labelled issue, PR feedback, a retry
click, or an unmergeable branch, Syrus creates a Workflow from the matching
template and starts its first Step.

Templates are mostly linear happy paths with bounded loops and declared
typed failure branches:

```text
Workflow(trigger_kind) -> Step -> Step -> Step
```

Each Step owns one or more Runs. A Run is an attempt to execute that Step.
Retries create new Runs without erasing the old transcript.

On a Job's Workflows tab, Syrus expands the most recent Workflow by default
so its Steps and Runs are immediately visible. Older Workflows stay collapsed
until opened, including every Workflow on older history pages.

Under the hood, Work Intents and Work Units now sit between a Job and its
Workflows. A Work Intent records the desired work, such as "land this Job" or
"repair this CI failure"; a Work Unit records one scheduler-owned attempt to
do that work. The UI normally stays focused on Jobs and Workflows, while the
admin UI exposes intents and units for debugging admission control, pauses,
preemption, and retries.

Admin repair actions are preflighted before confirmation and revalidated when
confirmed. Job-state reconciliation handles diagnosed state drift, stale-work
cancellation handles only cancellable queued/running work, and terminal
WorkUnit cleanup can retire stale runtime ownership and release its locks
without changing the Job, pull request, or terminal Workflow.

## Built-In Templates

### Initial

Trigger: a GitHub issue with the repository's trigger label, or a new cron
or direct Job that uses the standard issue-to-PR path. Steps:
`prepare -> implement -> [adversarial review loop] -> [security review loop] -> [coworker review loop] -> [visual review loop] -> grade loop -> coverage_analyze -> dependency_audit -> summarize -> test_plan -> pr_open`.

Adversarial and security reviewer Runs freeze immutable evidence before the
review begins: routed provider/model, reviewed base and head commits, and a
canonical diff digest. Syrus verifies the frozen head and diff when the
reviewer submits a verdict. Evidence becomes permanently stale if the source
changed, so an approval for an older head cannot satisfy the current gate.
Bound stale approvals are presented as stale, while older findings without
evidence remain readable with a legacy marker and no fabricated provenance.
Existing review findings remain the verdict record, linked to evidence when
available; historical findings are not assigned invented provenance.
The agent makes and commits the change during the top-level `implement`
step. Optional adversarial, security, coworker, and visual review loops can ask for revisions
before grading. The grade loop then runs the repository's `grade:`
configuration for the current phase, and failed required graders feed the
next bounded repair iteration. Successful graders retain their declared
coverage outputs from isolated checkouts with grader, project, and source
snapshot provenance. Only bounded regular files whose names and contents
match a supported coverage format cross that boundary. `coverage_analyze` deterministically merges those
retained artifacts (with a shared-workspace fallback) when `coverage:` is configured in
`.syrus.yml`, evaluates thresholds, and pre-renders a PR comment body when
`pr_comment: true`. `summarize` collects PR copy via MCP and
amends the commit message. `test_plan` stores reviewer-facing checks, which
`pr_open` appends as a `Test Plan` section before pushing the branch and
opening the pull request. When a coverage PR comment body was pre-rendered,
`pr_open` posts it as a GitHub comment on the newly created PR. For GitHub issue Jobs, the implement prompt includes the
original issue title and body plus subsequent issue comments in
chronological order, so clarifications added before the Run starts are part
of the agent context. A successful Initial workflow leaves the Job open
with a PR number attached.

A Job stacked on another Job's branch may finish after its parent was rebased.
`pr_open` then replays the finished work onto the parent's current head before
publishing. If the replay conflicts, it expands a recovery branch,
`stack_base_agent_rebase -> grade loop repaired by landing_fix -> pr_open`, so
an agent resolves the conflict in the same workspace instead of the Job
failing. A second conflict fails the Job with a clear reason. A replay that
applies cleanly but whose combined result fails the review graders takes the
same branch, so `landing_fix` repairs the combined tree rather than the same
replay being retried; the repair round always re-runs the graders that failed
on the combined tree, and the PR is opened from the repaired result. A stacked Job that is waiting for its parent to settle
is picked up again when the parent changes or lands.

`pr_open` always publishes the implementation the reviews and graders
validated. When the replay leaves nothing to publish, Syrus compares the
validated changes with the parent: if the parent already makes all of them,
the Job closes as `no_changes`; otherwise the validated implementation is
checked out again and replayed onto the parent in the same step, without
implementing it again. A Workflow that moves to a worker without its
workspace rebuilds the unpublished branch from the latest implementation
checkpoint, never from the bare base branch.

### PrFeedback

Trigger: new review feedback or PR comments on an existing Syrus PR. Steps:
`prepare -> [adversarial review loop] -> [security review loop] -> [coworker review loop] -> [visual review loop] -> grade loop -> coverage_analyze -> coverage_pr_comment -> summarize_amend -> try(push)`.
The agent receives the new comments plus PR context, commits follow-up
changes on the existing branch, and graders can force another bounded
response iteration before `summarize_amend` rewrites the follow-up commit
message. A successful workflow pushes to the already-open PR. If the
remote PR branch advanced before the push, Syrus first tries a mechanical
rebase; if that conflicts, it expands a recovery branch:
`push_agent_rebase -> grade loop repaired by landing_fix -> push_after_rebase`.

### ChatFeedback

Trigger: operator-confirmed feedback proposed from Syrus Chat on an
implemented or approved Job. Steps:
`prepare -> [adversarial review loop] -> [security review loop] -> [coworker review loop] -> [visual review loop] -> grade loop -> coverage_analyze -> coverage_pr_comment -> summarize_amend -> try(push)`.
The agent receives the agreed chat feedback as structured workflow input
and commits follow-up changes on the existing branch. Submitting feedback
on an approved Job unapproves it so the updated PR returns to review before
landing. Feedback proposed while the Job is queued or running is held as a
queued pending action that can be cancelled while it waits, and becomes
confirmable once the Job is implemented or its implementation blocks. When the
implementing agent has reported that it cannot proceed, feedback is
confirmable right away, and confirming it starts a fresh implementation
attempt with the feedback as operator context instead of a `chat_feedback`
Workflow -- the same retry as the Job page's "Retry implementation".
Confirmed feedback on an implemented or approved Job can also wait behind
unrelated active work, such as visual review; Syrus only rejects it when a
`chat_feedback` Workflow is already queued or running for the same Job.
The app API can also create this Workflow directly for implemented or failed
Jobs when an operator submits feedback outside the chat flow. Push recovery
uses the same remote-advanced branch as PR feedback.

### Rebase

Trigger: polling finds a PR branch we control that GitHub reports as
unmergeable. Steps: `auto_rebase -> agent_rebase -> force_push`. Syrus first
tries a deterministic `git rebase`. If that succeeds, it cancels
`agent_rebase` and proceeds to `force_push`; if conflicts remain, the agent
resolves them. A successful workflow force-pushes the rebased branch and
does not open or rewrite PR copy. The push uses an explicit
`git push --force-with-lease=<branch>:<observed_sha>` lease so Syrus does
not overwrite an unexpected remote update.

Automatic rebases are patient when another workflow is still preparing a
push to the same branch. Syrus records the system request, keeps the rebase
blocked, and rechecks it through normal workflow admission after the active
workflow finishes. A rebase explicitly requested from the Job UI or chat may
instead cancel that active workflow; the confirmation message makes that
preemption visible. If explicit preemption cancels chat feedback before its
push, the Job remains marked as needing attention rather than appearing ready
for approval. Ordinary pull-request review polling does not clear that distinct
unapplied-feedback hold, so the missing feedback stays visible for follow-up.

When the unmergeable PR has stack children, Syrus uses `StackRebase` instead
of opening one rebase workflow per Job. Steps:
`stack_auto_rebase -> stack_agent_rebase -> stack_force_push`. The workflow
walks the stack root-first, tries deterministic rebases for each branch, and
falls back to one agent run for the first conflicted branch and everything
below it. After pushing, Syrus refreshes PR bases and re-checks approved Jobs
for landing.

### Retry

Trigger: an operator retries a failed or completed Job. Steps:
`prepare -> [visual review loop] -> grade loop -> coverage_analyze -> summarize -> pr_open`.
It has the same shape as Initial, but runs on the existing Job and branch.
`pr_open` is idempotent: if a PR already exists, it pushes the new commits
instead of opening a second PR.

### AutoMerge

Trigger: an approved Job reaches the landing queue. Steps:
`mergeability_preflight -> prepare -> landing grade loop repaired by landing_fix -> push -> auto_merge`.
The final gate first verifies mergeability and then runs graders on the
exact PR branch Syrus is about to merge, after any last rebase. If required
graders fail, the agent receives the grader output and gets a bounded
`landing_fix` repair iteration before the graders run again. `push`
publishes any final fix commits, and `auto_merge` re-checks GitHub approval,
mergeability, branch state, and repository policy immediately before
calling the merge API. Because GitHub recomputes mergeability
asynchronously after a push, `auto_merge` briefly polls for a transient
`unknown` state to settle before deferring, so a completed green grade is
not thrown away just because GitHub had not finished recomputing yet.

A landing always grades the tree it merges. If another landing moved the base
after the graders ran, `auto_merge` never merges on the old grade: it defers,
or, with **Trust clean rebases**, rebases onto the new base. A clean rebase
keeps the grade and the merge goes ahead; a rebase that changes the grader
configuration or the changed files runs the landing grade loop on the rebased
head before a fresh `auto_merge` merges it. A base that keeps
moving repeats this a bounded number of times before the landing defers.

Landing attempts reuse a prior green grading result when the exact same
head SHA has already passed required graders, or when a different commit
has the same Git tree SHA, base ref, base SHA, and required-grader
fingerprint. Repositories can also opt into **Trust clean rebases**
(`trust_clean_rebase_grade`) to carry a green result across a
conflict-free rebase, including onto a base that moved since the grade, for
solo landings and merge trains alike. A merge train's grade still carries when
the rebase only drops files from the train's diff because the new base already
made the same change to them; a file the rebase adds to the diff sends the train
back through its graders. Without the setting, a base that moved
since the grade always re-grades, and a merge train always grades the exact
tree it lands. Landing logs name the reuse path (`exact_head`,
`same_tree`, or `clean_rebase_carry_forward`) or explain why graders ran
again. With the same setting on, a rebase the agent had to resolve re-runs only
the graders whose scope covers a file the agent's resolution or the moved base
changed; every other grader's passing result is carried forward, and the log
says why.

When a pull request's CI checks are red, Syrus distinguishes a failure the Job
introduced from one it inherited from a base branch that was already broken. It
compares the checks failing on the PR against the checks already failing on its
base: if every failing check is also red on the base, the Job did not cause the
breakage. That verdict, and the evidence behind it (which checks fail here,
which fail on the base, and the base commit compared against), appears on the
Job page and in the API.

By default an inherited failure still holds the Job, but an operator can
override it — unlike a failure the Job introduced, which cannot be overridden.
Each repository chooses **when pull request CI checks hold a Job out of the
landing queue** (`pr_check_gate`), in its settings:

- **Every failing or pending check** (`all`) — the default.
- **Only failures not already failing on the base** (`own_only`) — keeps landing
  while the base is broken. Check names are coarse, so how safe this is depends
  on how granular a repository's checks are; it never excuses a check that is
  red only on the PR.
- **Never — checks are advisory only** (`none`) — checks are still polled, still
  shown on the Job, and still feed main branch health and repair, but they never
  decide whether work lands.

`none` is for a repository whose own graders already cover what its CI runs. The
two execute in different environments, so a gate on CI then adds no coverage and
can only disagree with the graders. A deployment that cannot run its full grader
set itself should stay on the default.

In the dashboard, the landing queue treats each Epic as one contiguous
landing unit. The Epic's child Jobs stay grouped together, with their
internal order still following parent and dependency relationships, so the
displayed queue positions match the order Syrus uses when landing the
individual Jobs. Epic merge-trains use the same dependency-aware child
ordering when building the integration branch.

### MergeTrain (Epic merge-train)

Trigger: an Epic whose every open child is approved. Steps:
`merge_train_assemble -> merge_train_build -> merge_train_reconcile -> prepare ->
landing grade loop repaired by landing_fix -> merge_train_land`.

Instead of landing an Epic's PRs one at a time (each rebased onto the
previous merge and graded again), the train integrates all of the Epic's
children — topologically sorted by dependency — into a single integration
branch, runs the graders **once** on the combined tree, lets the agent
commit reconciliation fixes if needed, and then lands the whole branch in
a **single atomic merge**. The child PRs and source issues are closed with a
back-link to the integration merge, and their Jobs are marked merged. Members
whose commits cannot be verified on the landed integration remain open. If a retry rebuilds
the same integration SHA or the same integration tree that already passed
required graders for the same base and grader configuration, Syrus reuses
that signal and proceeds directly to landing.

The guarantee is **Epic consistency**: an Epic advances as a whole,
green, dependency-closed set or not at all — there are never half-merged
Epics on the base branch. If the grade-and-fix loop can't make the
integrated tree green (or a child won't integrate), the whole attempt
fails and nothing lands. The repository can declare an ordered
`merge_train.failure_policy` ladder in `.syrus.yml`; when that config is
confirmed absent, Syrus uses the instance compatibility default. If the config
cannot be parsed or read, Syrus takes the conservative `restart` path. The
implemented rungs are `restart`, which tears the failed assembly down and
returns members through normal landing-failure handling; `keep_assembly`, which
keeps a train whose failure was not a member's own fault and schedules the
retry that resumes it, so the integration branch and the grades already earned
are reused instead of rebuilt; and `keep_fixes`, which also preserves verified
repair commits for reconstruction after stale-base failures or exhausted grader
repair loops. Replay requires the same ordered member set and only uses commits
that are both reachable from the failed integration branch and recorded as the
head of a successful landing-fix run; member and unrelated commits are skipped.
A train is only kept when that retry can actually be scheduled; otherwise it is
torn down for the failure that caused it. Epic children land only via the train,
never individually.

Repositories can opt into a focused multisect failure rung in `.syrus.yml`.
When a train's required graders fail, Syrus can validate that the focused
selector reproduces on the full assembly, confirm the failure is not already
known flaky or inherited from the base revision, and then section the train's
members to attribute a single culprit. The rung is visible in the merge-train
workflow as prepare, section-evaluation, and collect/narrow Steps. Section
evaluations are separate Runs, and repositories with distributed workflow DAG
execution enabled can run a round's focused subset checks across immutable
worker workspaces. Before narrowing to a reproducing section, Syrus also
confirms the omitted section so interaction failures are escalated instead of
misattributed. A terminal multisect result is record-only: it preserves the
train for the next rung or operator review instead of withdrawing members. The
section width is an instance setting because wider rounds trade more concurrent
focused grades for fewer wall-clock rounds.

### Manual

Trigger: an operator starts a free-form run. Steps: `manual`. The operator's
prompt is passed directly to the configured agent provider. Manual
workflows capture transcript and diff information, but they do not push or
open a PR by themselves.

### CiFailure

Trigger: polling sees failed CI checks on an existing Syrus PR. Steps:
`prepare -> grade loop repaired by analyze_and_fix -> summarize_amend -> try(push)`. The agent receives
the failing check payload, diagnoses the failure, commits a fix, and pushes
the updated branch. CI repair runs the graders configured for the `ci`
phase, including CI-only checks. If the remote PR branch advanced first,
Syrus rebases before blaming the PR branch, and it avoids running many
CI-failure Workflows with the same failing base at once. A rolling cap
prevents endless CI-failure loops on the same Job.

### Compensating rollback Jobs

Unlanding is experimental and off by default. An admin enables it with the
`unlanding` feature flag; turning it off later blocks only new unland
operations, while existing rollback Jobs and their history stay visible and can
finish. When enabled, unlanding creates a linked rollback Job; it never rewinds or reopens the
original landed Job. The workflow verifies the original's recorded landed
commits on the current default branch, reverses them in safe reverse order,
uses an implementing agent if conflicts need resolution, and then runs
`prepare -> grader fanout -> grader collect -> summarize -> PR open`. Both the
initial rollback check and final landing check use only the repository's
explicit `unland` phase and refuse to pass when changed-file filtering leaves
no required grader selected. The resulting PR follows ordinary review and
landing.

Landed Epics roll back as one coordinated unit, not one PR per child. Before
starting mutable work, Syrus derives the ordered commit set from child landing
provenance and merge-train membership and presents affected records, commits,
files, dependents, deployment reach, selected fast graders, and warnings. Partial or mixed landing,
shared commit ownership, and previously reverted children fail preflight. The
single rollback relationship preserves each child's original successful
closure facts while making the Epic's reversal visible.

Job and Epic details keep the original completion audit intact while showing
whether an unland is in progress, failed, or landed and then reverted, with a
link to the rollback Job and PR. Unlanding changes Git through an ordinary
revert PR; it does not automatically roll back a deployed environment. Recover
the deployment separately, retry failures from the linked rollback Job, and
reapply reverted work later through a new reviewed change rather than by
rewriting the original record.

## Step Kinds

Required adversarial, security, coworker, and contributed review panels form a
single immutable-HEAD gate. A panel fanout is only setup: formatting, graders,
summaries, PR publication, and later review work do not start until every
required panel aggregate approves the same implementation commit. When a
review triggers a repair, Syrus retires the old commit's review work and runs
the complete required review set again against the repaired commit while
budget remains. If the last permitted opinion requests work, the final repair
still proceeds: Syrus marks the old evidence stale, records a visible pending
warning that the repaired commit was not re-reviewed, and continues through
graders and PR publication. The warning is an explicit exception for that
gate and exact commit; the stale verdict is not treated as current approval.
Optional panels do not block this gate.

Panel availability rules also apply after execution starts. A provider policy
refusal or another permanent provider failure is treated as an unavailable
member, so `drop`, `hold`, `fail`, and the configured minimum-member count still
govern the result without futile retries. Authorized exact-commit overrides can
make a negative or unavailable member non-blocking; Syrus retains the original
verdict and evidence in the review record.

The same exact-evidence override is available for technically overridable
implementation and landing grader failures. Authorized operators see the gate,
revision, evidence fingerprint, and consequence before confirming, and must
provide an audit reason. The original failed result remains visible as
`failed, overridden`; a new revision or changed evidence cannot reuse it.
After confirmation, Syrus resumes at the blocked collector or gate rather than
rerunning implementation. Workflow status and Run transcripts retain the
`failed, overridden` marker while later work continues. Repeated requests for
the same evidence are idempotent, and cancellation or supersession prevents a
stale request from advancing the Workflow.

| Step | Agentic | Purpose |
| --- | --- | --- |
| `prepare` | No | If the repository is a fork, sync its default branch with upstream (merge, then push); then run deterministic setup from `.syrus.yml` or auto-detected lockfiles |
| `implement` | Yes | Make the requested code change for Initial, Retry, cron, and direct work |
| `adversarial_review` | Yes | Independently review Initial and feedback workflow changes when `.syrus.yml` configures review rounds |
| `security_review` | Yes | Run a security-focused review loop when configured |
| `coworker_review` | Yes | Run an explicitly enabled coworker-only organizational review after technical review and before visual review and graders |
| `visual_review` | Yes | Drive a preview in a browser and report visual findings when visual review is enabled |
| `respond` | Yes | Address PR review feedback on an existing branch |
| `analyze_and_fix` | Yes | Diagnose failed CI checks and commit a fix |
| `format` | No | Run configured formatting commands inside the grade loop when present |
| `generate` | No | Run configured generation commands inside the grade loop when present |
| `landing_fix` | Yes | Make final merge-gate fixes before the landing graders run |
| `summarize` | Yes | Collect PR title/body/summary through MCP |
| `summarize_amend` | Yes | Produce follow-up commit copy for PR feedback and CI-failure workflows |
| `test_plan` | Yes | Collect reviewer-facing test steps for Initial PR bodies |
| `coverage_analyze` | No | Parse coverage artifacts, compute diff annotations, evaluate thresholds, and pre-render a PR comment body when `coverage.pr_comment: true` |
| `coverage_pr_comment` | No | Post or update the coverage report comment on an existing PR (subsequent workflows); always a no-op when no coverage comment body was produced |
| `pr_open` | No | Push the branch and open the pull request. For cross-fork Jobs (target repository differs from the working repository), opens a **fork review PR** (feature branch → fork default branch) as a staging artifact instead of the upstream PR directly. The upstream PR is created after the fork review PR is approved or merged. |
| `push` | No | Push commits to an existing PR branch, update the cost footer, and clean-rebase once if the remote branch advanced |
| `push_agent_rebase` | Yes | Resolve a conflicting follow-up push rebase onto the current remote PR branch |
| `push_after_rebase` | No | Push a branch after the agentic follow-up rebase and grade loop |
| `stack_base_agent_rebase` | Yes | Resolve a conflict replaying a stacked Job's unpublished work onto its rebased parent, before `pr_open` runs again |
| `grader` | No | Run one configured repo grader. The UI groups grader setup, fanout, and aggregation under a single Grade row. Unland workflows select the dedicated `unland` phase and reject a selection with no required grader. |
| `auto_rebase` | No | Try a deterministic rebase before involving an agent |
| `agent_rebase` | Yes | Resolve rebase conflicts with the agent |
| `force_push` | No | Force-push a rebased branch with an explicit `--force-with-lease` lease |
| `auto_merge` | No | Re-check GitHub merge gates and merge the approved PR |
| `merge_train_assemble` | No | Validate an Epic train's locked members |
| `merge_train_build` | Yes | Merge the Epic's members into one integration branch, handing conflicts to the agent |
| `merge_train_reconcile` | Yes | Reconcile cross-Job inconsistencies on the integration branch before validation |
| `merge_train_rebase` | No | Try a deterministic integration-branch rebase when the base branch moves during landing |
| `merge_train_agent_rebase` | Yes | Resolve a conflicting merge-train integration rebase before re-validation |
| `merge_train_land` | No | Atomically merge the integration branch and close verified members' PRs and source issues |
| `merge_train_land_after_rebase` | No | Land a merge train after base-moved recovery and validation |
| `manual` | Yes | Run an operator-supplied prompt |

Planned Step kinds include
[`triage`](https://github.com/tkadauke/syrus/issues/176) for a short
readiness check before an expensive implementation run. That is a roadmap
item, not a current template step.

## Template Selection

Syrus chooses the template from the trigger kind:

| Trigger kind | Template |
| --- | --- |
| `initial` | `Workflows::Initial` |
| `pr_comment` | `Workflows::PrFeedback` |
| `chat_feedback` | `Workflows::ChatFeedback` |
| `ci_failure` | `Workflows::CiFailure` |
| `rebase` | `Workflows::Rebase` |
| `stack_rebase` | `Workflows::StackRebase` |
| `auto_merge` | `Workflows::AutoMerge` |
| `merge_train` | `Workflows::MergeTrain` |
| `retry` | `Workflows::Retry` |
| `base_refresh_retry` | `Workflows::BaseRefreshRetry` |
| `coding_handoff` | `Workflows::CodingHandoff` |
| `external_pr_ingest` | `Workflows::ExternalPrIngest` |
| `skill` | `Workflows::Skill` |
| `manual` | `Workflows::Manual` |

The template creates a Workflow row, creates each Step row in order, and
wires `next_step_id` from each Step to its successor. The dispatcher starts
the first Run, then advances the chain as Steps succeed.

`base_refresh_retry` normally restores a failed Workflow's published mutation
checkpoint onto the Job's current effective base. It can also recover a
terminal blocked Workflow when structured infrastructure-failure evidence,
durable checkpoint provenance, quiescent Runs, and retired mutation ownership
make that recovery unambiguous. The reconciler uses the same admission path for
that strict blocked state, so repeated recovery passes converge on one
replacement Workflow while preserving the blocked source as audit evidence.

## Fork Review Flow

When a Job's `target_repository` differs from its working `repository` (cross-fork
mode), the `pr_open` step creates a **fork review PR** on the fork rather than
opening the upstream PR directly. This PR — feature branch against the fork's
default branch — acts as a staging review artifact that the operator or
a repository member must approve before the change reaches the upstream.

**Approval signals** (polling only — no webhooks):

| Signal | How detected |
| --- | --- |
| GitHub review approval on the fork PR | `PollForkReviewPrJob` reads `/reviews` and finds an `APPROVED` state |
| GitHub merge of the fork PR | `PollForkReviewPrJob` finds `merged: true` (accidental merge, treated as implicit approval) |

All signals are equivalent. On detection, `ForkReviewApprover`:

1. Closes the fork review PR (skipped when already merged).
2. Opens the upstream PR from the feature branch against `target_repository`'s default branch.
3. Updates the Job's `pr_number` and `pr_repository_id` so normal PR polling takes over.
4. Records approval based on the repository's review policy:
   - **`self`** — records a GitHub review approval immediately; the Job becomes eligible for auto-merge.
   - **`two_person` / `final_say`** — creates a `JobApproval` for the fork PR approver (matched by GitHub handle to a Syrus user; falls back to job owner). Additional approvals on the upstream PR are also polled — `PollPullRequestJob` reads `/reviews` on the upstream PR and creates a `JobApproval` for each `APPROVED` reviewer it can match to a Syrus user. When `approval_satisfied?` becomes true, the Job is auto-approved for landing.

**Feature branch lifetime** — the feature branch is never deleted while the upstream PR is open. When the upstream PR is later closed or merged, `PollPullRequestJob` handles cleanup:

- **Merged** — closes the Job as `pr_merged`; the fork branch is deleted.
- **Closed without merge** — Syrus checks the branch against the PR base before deciding: commits that all have equivalents on the base mean the work landed anyway (`pr_merged`), a branch with nothing ahead of the base closes as `not_needed`, and a branch that still carries unmerged commits closes as `pr_closed`. The fork branch is deleted and an `upstream_pr_closed` notification is sent to the job owner.

**PR feedback iteration history** — each round of review feedback (a `pr_comment` or `chat_feedback` workflow) is stamped with a sequential iteration number in workflow artifacts (`pr_feedback_iteration`, `pr_feedback_auto`, `pr_feedback_source_handle`). The Job timeline (`Jobs::Timeline`) surfaces these as labeled "Feedback iteration N" events, showing whether each iteration was triggered automatically or confirmed by an operator, and who sent the triggering comment.

## Next: Workflow Engine V3

The chain shapes above are data-defined per trigger kind, not a fixed
linear pipeline — an implementing agent can already extend its own running
workflow at runtime via the `patch_workflow` MCP tool (append-only: it can
add a check like `visual_review` but can't remove a step or add one that
publishes). The active engine-level initiative is
[Workflow Engine V3](https://github.com/tkadauke/syrus/blob/main/docs/plans/workflow-engine-v3.md),
which consolidates the separate vocabularies that chain composition,
admission, failure classification, and reconciliation each use for the
same failure event into one shared `Problem` code and remediation table.

## Job actions

Job actions use the Job you’re viewing or ask you to choose an eligible Job.
Check the identifier before confirming a change. If the Job changes while you
are deciding, reopen Actions to review its current state.

Use **Give feedback** on an implemented or failed Job to request another
attempt. **Start discussion** opens a linked chat. **Explain why stuck**
checks for a pause, a permission request, or a dependency blocking progress.

You can replace a manual dependency in one operation. The new dependency
keeps the original completion requirement. If it would create a cycle, the
original dependency stays in place. Removing a dependency may start waiting
work immediately.

**Plan reversal** previews the effects of reversing a landed Job. **Unland
job** requires reviewing the plan and confirming creation of a rollback Job.
