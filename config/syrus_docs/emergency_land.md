# Emergency Land

Emergency land is an incident-response escape hatch for Coding Mode. It can submit the active clean, committed checkout directly, creating its audit Job and immutable pushed branch without dispatching normal automation, or land an eligible existing Job branch.

## Availability

Emergency land is controlled by the `emergency_land` feature flag and is off by default. It is also gated by Coding Mode: the tool is only available from a Coding Mode chat that is linked to a Job currently in the `coding` state.

Simple mode forces the flag off in the same way it disables Coding Mode and Local Mode. Enabling ordinary `coding_mode` is not enough; `Feature.emergency_land_enabled?` must be true.

## Permission

The confirming user must be either:

- a global admin user, or
- an admin-tier repository membership for the target repository.

The repository owner gets that membership through the existing owner-membership seeding path. Emergency land does not introduce a new role.

## Confirmation Flow

The `emergency_land` MCP tool never merges code immediately. It first creates a
pending chat action for the operator to confirm or decline; no Job or Workflow
is created at request time. After confirmation, the action remains visibly
`confirming` while Syrus captures and lands the change. Only a successful merge
marks it confirmed; failures remain visible with an actionable error.

Repeating the same request reuses only an identical action that is still queued, pending, or confirming. A failed, rejected, cancelled, or confirmed action is historical: a retry creates a fresh confirmation without requiring the operator to dismiss the old action first.

With `job_id`, the target is the Job's recorded, already-pushed branch; an optional `branch_name` must match that recorded branch. The confirmation records and displays that branch's current head SHA. Without `job_id`, it records the active checkout HEAD, then confirmation captures that exact commit, publishes an immutable emergency branch, and creates the audit Job needed to record the landing. If either head moves before confirmation, landing is refused and the operator must request a fresh confirmation.

If landing fails after that direct capture succeeds, Syrus marks the newly
created audit Job failed so it cannot be approved or appear as awaiting
approval. The immutable branch, captured source SHA, and any pull request that
was already opened remain recorded. Start a fresh emergency-land confirmation
with that Job's `job_id` to retry the same branch and pull request without
capturing the checkout again or creating another Job. A failed attempt against
an existing Job does not change that Job's lifecycle state.

The pending-action UI renders with warning styling and states the consequence explicitly: Syrus graders, adversarial review, and visual review are skipped, and the PR is about to be merged directly through GitHub. Confirmation re-checks the feature flag, Coding Mode session, branch validity, repository access, and repository-admin permission before landing.

Emergency land is mutually exclusive with the normal `complete_implement_step` handoff for the same Job. Direct submission verifies after confirmation that the checkout still has the HEAD recorded on the confirmation and rejects dirty worktrees, the wrong active branch, empty diffs, or an unverifiable push. Existing Jobs may be in `implemented`, `approved`, `failed`, `queued`, or `coding` when they have a trustworthy recorded branch and no active runtime work.

## What It Skips

Emergency land skips only Syrus's own automation gates:

- CodingHandoff workflow dispatch
- format/generate repair loop
- configured Syrus graders
- adversarial review
- visual review
- summarize/test-plan workflow steps
- landing queue admission and landing graders

It does not skip GitHub or repository mechanics:

- Syrus still opens a normal pull request if the Job has no PR yet.
- HTTP 500, 502, 503, and 504 failures while opening that pull request are
  retried up to four total attempts with jittered exponential backoff capped at
  eight seconds. Before each repeated create attempt, Syrus checks for an open
  pull request with the same head and base so an ambiguous response cannot
  create a duplicate. Other errors are not retried. If all attempts fail, the
  error reports the attempt count and the Job and branch remain available for a
  fresh operator retry.
- Syrus merges through GitHub's merge API rather than pushing directly to the default branch.
- The merge API receives the exact SHA shown on the operator's confirmation. A later branch update cannot be included in that confirmed landing.
- GitHub branch protection, mergeability, required checks, repository permissions, and merge conflicts still apply.
- A newly opened PR may temporarily have unknown mergeability while GitHub computes it. Syrus polls for up to about 30 seconds; a reported conflict refuses immediately, while a value that remains unknown produces a distinct retryable refusal.
- Existing Job branches must already have pushed commits ahead of the repository default branch. Direct checkout submission publishes an immutable emergency branch at the captured HEAD.
- Unsatisfied dependencies, active runtime work, and branches shared by multiple open Jobs are refused.
- The merge waits for any landing that is merging into the same branch at that moment, the same way two landings wait for each other, so it cannot land between that landing's base check and its merge. If the branch is still busy after about ten minutes, emergency land refuses with a retryable message.

## Audit Trail

Job detail shows the captured source SHA and a comparison link even when a
direct capture has no Workflow or Run artifact. This evidence remains visible
when landing fails. Successful emergency lands additionally close the Job as
emergency-landed and show the confirming user, membership tier, timestamp, and
skipped controls. Dashboard filters can surface successful uses by closure
reason.

Once GitHub reports the merge completed, that result is final. A later audit or chat-reporting error is logged and reported without force-failing the Job.
