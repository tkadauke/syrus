# Dashboard Views

Jobs and Epics dashboards support **list**, **kanban**, and **dependencies**
views. List is the compact operational view, kanban groups by lifecycle state,
and dependencies shows a topological graph of blocking relationships. The
dependencies view is desktop-only.

Job status reflects active work and blockers across list rows, Kanban cards,
and landing queue entries. An approved Job waiting for a landing lane stays
Approved until it holds the lane. A landing failure shows its reason. Filters,
sorting, and Kanban lanes still use lifecycle state. Workflow status, priority,
and attention indicators are separate.

Open **Actions** on the dashboard to switch views, sort results, configure
columns, copy a filtered link, or manage smart folders. In the Jobs table,
**Group by** keeps Jobs from the same repository, priority, or state together
and preserves the chosen sort within each group.

Select at least two visible Jobs to put available selection commands first
in **Actions**. **Change priority** shows the current priority or indicates
that the selected Jobs have different priorities. Review the exact
Job IDs before confirming a change. If a Job changes or becomes inaccessible,
refresh and check the selection again. **Add to epic** accepts unassigned
backlog Jobs with the same repository and owner. **Export selection** downloads
the displayed selection as CSV or JSON. Review approvals open a separate
screen that shows the latest implementation diff and commit for each Job.
If the commit changes, reopen the review. Each vote follows the repository's
review policy. Jobs awaiting another vote stay implemented. Epics with open
Jobs owned by someone else are excluded from the destination list.

In the Dashboard Jobs list, **Latest** shows the running Workflow’s current
step and how many top-level steps are done. Skipped steps count as resolved.
A grading loop counts once, even when it runs many graders or needs repairs.
On desktop, the line below the bar shows the grader count or repair round.
On mobile, only the bar appears below the Job details. Screen readers also
announce the current step and counts.
The bar advances when the loop resolves. An approved Job can still show a
running Workflow while it lands.

Hover previews and dependency graphs show **Merged** only when the Job has a
confirmed merge outcome. A Job closed without a known outcome shows **Closed**.
A pull request preview shows the linked Job’s status separately from whether
the pull request can merge.

An active Epic shows **Landing** while a visible member Job is landing. In the
full Epic preview, hover over, focus, or tap the progress bar to see counts by
status for all visible Jobs, including those omitted from the short list.
Merged includes
external PR merges. Cancelled Jobs are counted separately from external PRs closed
without merging. Neither counts as a merge.

On mobile, **+ New** opens the available creation actions. Tap the active
folder to reach saved folders and filters. In the Jobs list, the title opens
the Job and the chevron reveals its kind, Epic, source chat, cost and exact
time when available. The age uses the latest Workflow start, then the Job
start, then creation time. Open questions and blockers stay visible when
details are collapsed. Use the checkboxes for bulk actions and **Clear
selection** to deselect all Jobs without closing their details.

The Inbox includes work actionable by the current user, including Jobs where
the user is an eligible approver. Proposed direct Jobs can be reviewed and
routed before confirmation. Backlogged Jobs may be released, reprioritized,
assigned, tagged, claimed, or returned to triage through their available
actions.

Claims and explicit owner assignments never change the execution identity of
an attempt that has already started. The active Workflow remains pinned to its
current owner; the requested owner takes over when the next attempt launches.

Queued cards show why execution has not started, including unfinished or
failed dependencies, main-branch health, active higher-priority work, linear
Epic sibling execution, provider availability, placement, and workflow
admission. Manual pause lets the active Step finish and then stops before the
next Run; only an explicit unpause clears it.

In **Dashboard → Jobs → Blocked**, a queued Job can start once its Epic
releases it and each ordinary prerequisite has a usable implementation
with a branch, pull request, and head SHA. The folder shows which prerequisite
is still implementing or which detail is missing. For landing, approved
siblings can land together, while an external dependency can still require
a merge. Explicit closure, landing, and deployment requirements keep their
own conditions. If several prerequisite branches are ready but Syrus
cannot find a branch containing all their changes, the Job stays in
**Blocked** until a combined base is available. If you cannot view a
blocking Job or Epic, **Blocked** and **Landing Queue** show a generic wait
and omit the target from the dependency list. This also keeps a restricted
sibling’s CI status private. On desktop, the **Blocked reason** column
appears when you open **Blocked** and disappears when you return to **Queued**.

A Job can remain `running` while its WorkUnit is blocked and no Run executes.
These Jobs appear in **Blocked**, not **In progress** or **Paused**, and Job
detail shows the reason and recheck time. Provider-availability pauses are
automatic and reversible; operators can recheck or resume anyway. Provider
routing applies ordered Job, repository, then user rules. The rules editor's
**Test** button dry-runs the effective rules, and `explain_provider_routing`
returns the same explanation.

Bulk management applies actions per selected Job and reports skipped items.
Bulk retry chooses the narrowest safe recovery path rather than always starting
a new implementation Workflow. A failed agentic step usually resumes its
captured agent session; a failed review step (adversarial, security, or a
plugin review) reruns in place in a fresh session instead, because resuming
the conversation that produced no verdict tends to repeat it. Explicit
**Retry implementation** remains on
Job detail when an operator intentionally wants a full retry.

The dependencies graph accepts the same effective dashboard filter and lets an
operator navigate from nodes to Job or Epic detail. All searchable/filterable
dashboard views use the shared FilterBar behavior and SmartFolder persistence.

Frontend composition, folder-exclusion invariants, payloads, and the developer
FilterBar/SmartFolder contract live in [dashboard-view
architecture](../../docs/engineering/architecture/dashboard-views.md).
