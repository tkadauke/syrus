# Job closure reasons

Every closed Job has a registered `closure_reason`. Reasons are grouped as
delivered, replaced, declined, gave up, external, bookkeeping, or cancelled.
The registry also declares whether a reason counts as success and whether it
requires a Job, PR, or Epic reference or an explanatory note.

Job details, the Job jump list, Epic progress, and recent repository Jobs
distinguish **Merged**, **No change needed**, and **Gave up**. A cancelled
Job shows **Closed**. That label alone does not indicate success.

Agents close Jobs with `close_job`; they must choose a registered reason and
provide every required reference and note. Declined outcomes require operator
confirmation. Human UI and CLI closes may omit a reason; Syrus records those
as `cancelled` with human provenance. System automation always supplies a
registered reason.

If you can manage execution and the repair is available, choose
**More actions (⋯)** → **Abandon Job** in the Job header. Confirm to
cancel active work and close the Job as `cancelled`.

In Actions, **Cancel job** records `cancelled`. Choose **Close job** to
decline work as obsolete, out of scope, infeasible, or something you
won’t do. The last two choices require an explanation. Both actions ask
for confirmation before cancelling active work and closing the Job.

**Move to backlog** keeps unstarted work open. Releasing it may start
execution immediately. **Restart** creates a replacement Job and redirects
dependent Jobs to it. Review the Job identifier and consequences before
confirming.

Closing a Job as cancelled, replaced, declined, or gave up also cleans up
after it on GitHub, best-effort: Syrus closes the Job's open pull request with
a short comment and deletes the Job's `syrus/*` branch. It only closes a pull
request whose head is that Job's own Syrus branch in the same repository, and
never one another open Job still tracks; a branch that an open stacked child,
dependent Job, Workflow, merge train, or open pull request still uses is kept.
A failure here never reopens the Job; the outcome is recorded in the Job's
closure history. Delivered closes are cleaned up by landing, external
closes (`pr_closed`, `issue_closed`, ...) leave the pull request as found,
and an ingested outside pull request (`external_pr`) is closed by its own
rules.

The Job page shows the current reason, actor, route, references, and note.
Reopening clears the current reason while the `StateTransition` history keeps
the prior closure audit record.
