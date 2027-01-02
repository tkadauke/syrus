# Admin Recovery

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

## Admin tools

Admin Job and Epic payloads expose `proposer` as either `null` or an object
with `type`, `id`, `label`, and `handle`. Filter list endpoints with a bare
handle such as `proposer=adrian`; an unknown handle returns an empty list. The
CLI exposes the same filter through `--proposer` on Job and Epic lists.

Syrus exposes narrow admin-only recovery actions for open Jobs stuck outside
normal workflow state propagation:

- `force_fail_job(job_id:, reason:)` force-fails the
  active execution records after confirmation. Use it only when normal
  cancellation or failure propagation cannot finish.
- `close_job(job_id:, reason:, references:, note:)` closes an implemented Job
  with a registered semantic reason. Use `not_needed` when no change was
  required; reasons that replace or merge work require their declared references.
- `explain_stuck_job(job_id:)` is read-only. It reports the blocking layer and
  recommended repair before an operator chooses a mutation.
- `repair_queue_affinity` repairs eligible unclaimed queued Runs assigned to a
  dead explicit worker or resume queue. It accepts one `run_id`, up to 100
  `run_ids`, or `detector_scope: true`, and revalidates every Run at
  confirmation time.
- `override_job_planned_execution(job_id:, profile:, reason:)` replaces an
  eligible Job's mutable implementation-workspace placement profile and retries placement.
  It does not change immutable grader-target capability requirements.
- `detach_job(job_id:, destination_base:, reason:, dry_run:)` repairs a Job
  whose branch and pull request were accidentally attached to the wrong stack
  parent. Always dry-run first: the plan shows the live branch head and PR
  base, inferred parent, destination, owned commits and patches, and expected
  topology. Confirmation replays that patch onto the explicit destination,
  uses an agent only for conflicts, publishes with an exact force-with-lease,
  retargets the PR, removes the former parent relationship and its matching
  explicit dependency, refreshes stack footers, and wakes landing. A stale
  lease, failed PR retarget, or failed live postcondition check is a visible
  failure with retry evidence; it is never reported as a successful repair.

Use ordinary rebase when the Job keeps the same logical parent and only its
base tip moved. Use Epic restack when dependency topology is correct but a
whole stack's physical PR bases need reconciliation. Use detach-to-base only
when the Job should stop depending on its former parent and become rooted on
an explicit branch such as the repository default branch.

The stale-Run reaper handles Runs whose worker lease disappeared and asks the
normal state machines and work engine to fail or repair the affected work.
Recovery actions write durable audit records with actor, target, reason, and
outcome. Solid Queue execution remains asynchronous; a successful recovery
request means the repair was accepted, not that every downstream transition
has already completed.

Job detail payloads expose `actions.repair_availability`, with one entry for
each repair operation. An entry is `available`, `disabled`, or `hidden` and a
non-available entry includes a stable `reason_code` plus a localized message.
The Job header, workflow actions, Recovery card, Run resume control, approval,
and reopen control use this common preflight. Availability is advisory: every
mutation repeats its authoritative checks, including approval revision
freshness, under the executor's normal locking boundary.

When a review cannot run, submit its result or capture evidence, open
**Failed review overrides** beside retry on the failed Job. Check the cause
first. If retry cannot resolve it, an operator with write access and override
permission can enter a reason and select **Confirm override**. This audited
exception covers one required or optional review on the displayed commit.
If you cannot skip the review, Syrus explains why. For a failed panel, you may
still be able to override an individual vote. This retries the panel and
counts only that vote as approval for this revision. Check the other findings
before continuing.

In chat, ask to override the failed review and confirm the proposed action
after checking its scope.

Restart mechanics and deployed recovery procedures live in [admin recovery
operations](../../docs/engineering/operations/admin-recovery.md). Admin React
mutation-feedback internals live in [admin recovery
architecture](../../docs/engineering/architecture/admin-recovery.md).

## Administrative Actions

Administrators can choose an eligible target in Actions. On a process, user
or maintenance task detail page, check the current record before continuing.
If the record has changed, refresh and review it again. Workspace cleanup
removes the option to retry from that workspace. Releasing a routing hold
requires a reason.

**Start polling** starts all configured platform connectors. **Resume polling**
restores recurring repository polling. **Refresh installation** queues a sync
of all GitHub App installations. Manage instance accounts and provider settings
on the Connected Accounts administration screen when available.
