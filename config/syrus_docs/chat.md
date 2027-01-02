# Chat

The browser bootstrap payload carries user-level chat capabilities such as
speech-to-text availability and the Coding/Local Mode feature gates. Individual
chat polling responses contain only session-specific state, so these static
capabilities are not recomputed and retransmitted on every poll.

## Job and Epic tool results

Chat cards show the status recorded when a tool ran. A successful action can
leave a Job failed. A closed Job without an outcome stays neutral. Both
`list_jobs` and `search_jobs` mark Jobs blocked when the agent cannot proceed.
Use `read_job` for the diagnostic reason.

`list_epics` counts only child Jobs visible to you. Its closed count includes
all closures, including cancellations and failures. The `read_epic` card counts
only visible children with a recorded successful outcome toward completion.

## Repository files and Coding Mode workspaces

With a repository attached, the workspace panel exposes a read-only **Files**
tab outside Coding Mode as soon as the chat's checkout is available. It shows
the live file tree and file contents, but no Diff tab or commit selector.
Allowlisted images, SVGs, and PDFs can be previewed; oversized files and binary
files outside that preview policy are not exposed as text or preview bytes.

Before each Coding Mode turn, Syrus creates or restores the writable checkout
and starts repository preparation when needed. The environment snapshot reports
the checkout path, branch/ref, default branch, and preparation status. A turn
may inspect the checkout while preparation is running, but should not edit or
submit changes until preparation succeeds.

After an accepted `submit_coding_changes`, Syrus commits the captured work and
starts a coding-handoff workflow. The chat checkout remains in place and moves
onto the handoff result, so the next submission stacks on the prior handoff
rather than silently starting again from the default branch. Capture failures
leave the checkout and its uncommitted work intact.

`reset_workspace` is the explicit fresh-default-branch escape hatch. With
`confirm_discard: true`, it discards checkout changes, resets to the current
default branch, clears the submission lineage, and runs preparation again. The
next submission then starts a new independent stack.

For relay and storage implementation details, see
`docs/engineering/architecture/coding_workspace_relay.md`.

Syrus Chat can run turns through Claude, Codex, or any enabled plugin-provided
chat provider such as Muse or Antigravity. Each chat stores a concrete
`chat_provider` when it is created. The seed value comes from the first matching
chat-role provider routing rule (for example `chat:planner`), including its usage
conditions, ordered candidates, and account-specific fallbacks; the routed
account is pinned too and is used for both the title and the first turn. With no
matching rule it comes from the user's chat provider setting, then the user's
default agent provider, then Claude. An explicitly selected provider overrides
routing.

Touch and pen users can long-press a live message to reveal the same timestamp,
copy, and applicable pin or bookmark actions available on desktop hover. Run transcript
messages and compact log rows expose Copy through the same gesture. Meaningful
pointer movement or early release cancels the gesture, and opening another
message or tapping elsewhere dismisses the current actions.

In the iOS app, the chat attachment menu can record the screen as a video
walkthrough when the `video_walkthroughs` plugin is enabled. The operator
explicitly chooses whether to include microphone audio, and iOS displays its
system recording indicator throughout capture. Stopping opens the native
preview and trim editor; using the result returns it to the existing chat
walkthrough flow, with the same duration, size, one-video-per-message, upload,
analysis, retry, and retention rules as an uploaded video. Discarding or
cancelling removes the temporary recording.

The primary new-chat form defaults its repository selector to the same backend
rule as the create endpoint: the most recently created accessible chat with a
repository attached, then the first active accessible repository by owner/name,
then no repository. Operators can pick any active repository they can access,
choose "No repository", or clear the current selector value before creating the
chat. The repository quick-start buttons in the recent-chat sidebar still pass
their repository (or General/no repository) directly.

Chat access comes from participation or an explicit read-only share.
`chat_participants` records every human who can open and post to a session,
with `role` currently either `owner` or `member`; the owner is the convenience
`chat.user` for legacy call sites. `chat_shares` grants a person live access to
the complete transcript without making them a participant: recipients cannot
post or start a turn, and revocation removes access immediately. Shared chats
appear under **Shared with me** in the sidebar.
Agent turns in a group chat always use the chat owner's pinned provider and
credentials. Members can mention `@syrus` without configuring that provider
on their own accounts.
When a turn ends, queued messages appear in order. Messages without an agent
mention don’t delay the next queued request to an agent.
Typing `@` in the composer opens chat-scoped mention suggestions. The list is
limited to the chat's human participants and rostered agents, the owner's own
not-yet-rostered coworkers in the owner's chats, and Syrus; it never searches
the instance user directory. Suggestions can be filtered by handle, name, or
role and selected with the arrow keys plus Enter or Tab. User handles are
editable in Profile, use 3–32 lowercase letters, numbers, underscores, or
hyphens, and share the same instance-wide registry as coworker handles.

The chat agent can call `list_pending_actions` to inspect actions created in
the current chat. It returns pending actions by default and can include a
specific resolved state or all outcomes, filter by Job, and cap the result
count. Results contain only target identifiers, short operator-facing context,
status and timestamps; raw tool arguments are not exposed.

The agent can call `withdraw_pending_action` with no selector when the chat has
one pending action, or select by action name and Job when several exist. A
numeric ID remains an internal exact handle for ambiguity, but agents describe
actions to operators by action and target instead of quoting that number. The
tool is scoped to the current chat and its owner, acts immediately without
creating a second confirmation, rejects pending actions, and cancels queued or
otherwise cancellable actions. Repeating an exact call for an already rejected
or cancelled action returns an unchanged, idempotent result. Grouped members
must be rejected together from their group confirmation card so a single
withdrawal cannot leave a partially active group.

Operators can use `reset_job(job_id, reason)` when an implementation must be
discarded completely rather than retried. The destructive confirmation lists
the open pull request, branch, checkpoints, and active Workflows it will
remove. Confirmation cancels active execution and releases its locks, removes
remote and local working state, preserves superseded history for audit, and
starts fresh from the current effective base when dependencies permit.

On the Job page, a failed Job's menu offers **Reset Job**, which runs the same
reset. Choose the recovery that fits: **Retry** continues the existing branch
with a new attempt; **Start over** closes the Job as replaced and creates a
brand-new Job; **Reset Job** keeps the same Job (id, Epic membership,
dependencies, history) but discards its PR, branch, checkpoints and workflows
and restarts it on the current base. Reset is refused for landing or merged
Jobs, Jobs with live stacked children, and Jobs in an active merge train.

`replace_job_dependency(job_id, remove_dependency_job_id,
add_dependency_job_id)` atomically swaps one prerequisite while preserving its
satisfaction mode by default. Repository, cycle, and Epic-chain validation is
applied to the final edge set, and dependency wakeups run only after commit.

Eight chat-sidecar tools wire into this infrastructure: `reopen_job`,
`retry_job`, `close_job`, `force_landing_recheck`,
`admin_kill_process`, `approve_job`, `unapprove_job`, and `archive_epic`.
`archive_epic` always creates a single pending confirmation because confirming
the archive cancels and closes every still-open child Job. The Job/process
tools that support grouping accept either a singular id param (`job_id`/`process_id`) for the
original single-target behavior, or a plural array param
(`job_ids`/`process_ids`) that creates one `PendingActionGroup` instead of one
pending action per id. Passing both or neither is rejected before anything is
created. `close_job` is deliberately single-target: it requires a registered
semantic reason and any references or note declared by that reason, so each
Job's evidence remains explicit. Only the current execution owner or an
administrator can close a Job. Syrus rechecks this permission before cancelling
work or closing the Job, including when the request omits `operation`.

`approve_job` and `unapprove_job` keep executing immediately and
synchronously for a single `job_id` (unchanged behavior, no pending action
at all), but a `job_ids` array now goes through the same grouped
pending-confirmation path where applicable, since batching several
approvals/unapprovals behind one operator confirmation is exactly the
higher-risk case this infrastructure exists for.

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

A request for changes is a separate decision. In the Workflow graph, an
authorized operator can override a panel’s verdict before repair starts.
Member votes remain visible.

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
attempts. Syrus checks the snapshot ref and restores a missing ref from the
exact commit when available. A conflicting ref or an unavailable commit
stops the rerun.

`retry_job` accepts an explicit retry mode for both single and grouped calls.
Use `auto` (the default) to select the canonical recovery operation without
changing the base, `failed_step` to resume, rerun, or repair the failed step or
grader loop against the same immutable source snapshot, and `retry_from_source`
to retry that step after workspace loss or corruption or when the worker
holding it is gone. If a timeout leaves the workspace usable on a live worker,
use `failed_step`. A source retry uses a verified snapshot, checkpoint,
published mutation or recorded PR head. Local edits and
session state are unavailable in the fresh checkout. Only steps using the
pinned Workflow workspace qualify. Distributed graders keep their own immutable
snapshot. Supply `context` if a repair loop stopped for lack of progress, even
after cleanup. Use `implementation` for a fresh attempt from the Job's
current effective base and `refresh_base` to restore a published mutation
checkpoint onto that base. Base refresh requires an audit `reason`.
`failed_step`, `retry_from_source` and `implementation` also accept operator
guidance in `context`. With either step retry it joins
the existing attempt's operator context, so the next repair round sees it on
the current branch -- the way to steer a Job that has not reached implemented,
where `submit_chat_feedback` does not apply yet. With `implementation` it is the
fresh attempt's operator context. Syrus preflights every selected Job before showing
one confirmation, includes checkpoint and base details in that confirmation,
and durably sequences grouped base refreshes upstream-first. A dependent
refresh remains waiting until every selected upstream refresh workflow
succeeds; an upstream failure fails that dependent without launching it.
Members still report outcomes independently, and a later failure does not
roll back an earlier successful refresh.

Agent repairs after a measured failure or a no-progress grader loop require
specific `context`. Without it `retry_job`
returns `guidance_required`, the persistent failures, and editable suggested
guidance without creating a pending action. Recovery recommendations come from
the failed Step handler's declaration after workflow-shape and retry-policy
checks. Depending on that declaration, Syrus may rerun unchanged, use a fresh
agent session, resume an interrupted session, repair with guidance, restart a
grader loop, run a recovery branch, rebuild a work unit, or start a fresh
implementation. Answering a blocked agent question resumes its captured
session with the operator's answer included in the prompt. When no recovery is
declared or the work definition rejects it, `auto` returns an operator-needed
error instead of silently restarting from the base; an operator may then choose
an explicit supported mode. Starting a fresh implementation from the effective
base requires explicit `mode: implementation`.

Automatic retry selection and Job-page recovery actions still prefer the
narrowest safe retry. An explicitly requested `implementation` mode is an
operator escalation: after confirmation it may start fresh even when a
post-implementation failure would initially recommend `failed_step`, including
when a retry of that step already failed. Active mutation work, duplicate
retries, passing PRs, and landing-specific failures remain ineligible. The
pending action and resulting Workflow record the requested mode plus the source
Workflow and failed Step context for auditability.

`approve_job` uses the same approval-blocking runtime-work policy as the Job
detail approve button, dashboard bulk approval, and app lifecycle endpoint. A
Job can be approved while only non-mutating maintenance/QA work is active
(`rebase`, `stack_rebase`, `manual_visual_review`, or `visual_diff`), but the
tool rejects approval while an implementation, feedback, repair, landing,
deployment, investigation, or unknown/plugin workflow kind still owns active
runtime work. The single-Job path rejects immediately; the grouped path rejects
before creating the pending-action group, and each pending `approve_job`
member re-checks the same predicate when confirmed in case the Job changed
while waiting for the operator.

A second, higher-risk conditional tier reuses the same array-of-ids pattern
for `force_fail_job`, `mark_ci_repair_noop`, `admin_retry_step`,
`reconcile_job_state`, `clear_provider_circuit`,
`repair_provider_circuit_evidence`, `force_rebase`, `cancel_stale_work`,
`admin_pause_user_scheduling`, and `admin_unpause_user_scheduling`. These
tools already take (or now take) a `reason` param; for a plural-id call that
`reason` doubles as the shared root-cause justification for the whole batch:
it must be non-blank or the call is rejected before any `ChatPendingAction`
or `PendingActionGroup` is created, and it is stored both on the group
(`PendingActionGroup#reason`, rendered on the confirmation card) and on every
member (for the per-item audit trail `PendingActions::Base#reason` reads at
confirm time). `reconcile_job_state` additionally rejects a plural `job_ids`
call up front unless `mode` is `auto` -- the constrained explicit
reconciliation modes (`mark_implemented_from_ready_pr`, `mark_failed`,
`mark_queued`) stay single-item. `force_rebase`'s `dry_run` (plan preview,
no pending action) is likewise single-item only and is rejected when
combined with `job_ids`. The remaining strong-tier-adjacent tools --
`replace_pr_branch_with_workflow_output`, `retry_from_current_pr_branch`,
`adopt_current_pr_head`, `manual_agentic_run`, `override_landing_blocker_once`,
`restack_epic`, and `submit_chat_feedback` -- intentionally do not wire into
this infrastructure and stay single-confirm.

`repair_provider_circuit_evidence` also takes an optional `reclassify_as`: a
known failure code (for example `provider_transient`) the failed Run should
have been classified as. It applies only to `run_failure_classification`
evidence and requires the `reason`; an unknown code is rejected, and because it
is validated inside the same transaction as the evidence repair, a code that
turns invalid before confirmation leaves nothing half-repaired. On
confirmation the verdict is rewritten as a repair-owned classification that the
classifier never re-derives (it also survives diagnostic pruning), and the
consequences of the old verdict are re-evaluated: the reconciler re-decides
retry, the Job's landing failure code is recomputed, and a landing pause the old
code caused is released unless another of the owner's Jobs still holds it, and a
deferred landing (an approved Job waiting to retry) whose new verdict is no
longer retryable fails back to implemented with its approval cleared, as a
non-retryable landing failure would have. This is the repair for a failure wrongly recorded as, say, a
usage limit.

`cancel_stale_work` uses a `targets` array rather than a flat `job_ids` array
because each of its members can select different `workflow_ids` and `run_ids`.
Each target contains one distinct `job_id` and its optional selections. The
array is capped at 100 targets, is mutually exclusive with the single-Job
arguments, and shares one `reason`. A top-level `reconcile` supplies the
default while each target may override it. Syrus preflights every
target before creating anything; one missing or ineligible target rejects the
whole request. Once confirmed, grouped members execute independently and the
group reports each member's success or failure.

Use `hold_job_relaunches(job_id, reason)` to pause scheduled retries or
queued relaunches, including after runaway protection trips. The confirmation
records the trigger and the hold lasts until manual unpause. It keeps the
current work and dependencies intact.

For a recovery decision, pass `operation: "close_no_change"` and
`reason: "not_needed"` to `close_job` for a successful no-change close.
Use `operation: "abandon"` with `reason: "cancelled"` to cancel remaining
work and close unsuccessfully. Both require confirmation and refuse landing
or deployment evidence. No-change closure requires a current no-change or
empty-publication failure and a Job without a pull request.

`hold_job` stops a Job that is executing before its turn without closing it.
You may hold Jobs you own; admins may hold any Job. On confirmation it cancels
the Job's active Runs and Workflows, releases their
work-unit locks, and returns the Job to waiting on its unsatisfied
dependencies (or to backlog with `to_backlog`, for Jobs without a PR). The Job,
its PR and its branch are kept. It requires a `reason` and refuses a Job with
no active work, or whose dependencies are all satisfied.

Dependency edits (`add_job_dependency`, `replace_job_dependency`,
`remove_job_dependency`) on a Job that is running check its start gate
afterwards. If the new dependencies are unsatisfied and the Job has an active
Run, the edit is rejected by default, naming the Run. Pass `hold_running: true`
(with an optional `reason`) to request a `hold_job` confirmation that carries
the edit instead: nothing changes until the operator confirms, and confirmation
applies the edit and holds the Job together. It follows the same owner/admin
rule as `hold_job`. A running Job
with no active Run (blocked or failed) returns to the waiting state so its
label matches its work intent. When the dependency lands, resume a Workflow
that blocked as non-retryable with the normal `retry` in implementation mode.

Incident fan-out operations also accept bounded, deduplicated plural inputs:
`retire_terminal_work_unit` (`work_unit_ids`), `admin_cleanup_workspace`
(`workflow_ids`), and `force_state_transition`,
`override_job_planned_execution`, `rerun_ci_repair`,
`check_job_mergeability`, `poll_job_feedback`, and normal `rebase_job`
(`job_ids`). Shared policy, provider, instructions, event, profile, and reason
fields are copied to each member, while revision-sensitive actions retain an
observation for each target. Normal bulk rebases use the same stack selection
and active rebase/merge-train guards as a single `rebase_job`; they do not use
the force-rebase bypass path. Confirmation revalidates every member
independently, so an ineligible or failed member does not roll back or conceal
the others. The compact completion summary and expanded member list distinguish
applied members, no-op or confirmation-time ineligible members, and execution
failures.

`wake_provider_admission` prepares a single confirmed repair action after
provider evidence has recovered. Its pending-action payload and immediate MCP
result both include an `observed_preview` snapshot with `provider`,
`workflow_ids`, `workflow_count`, `auto_retry_attempt_ids`, and
`auto_retry_count`; confirmation still re-enters the normal provider,
admission, and retry guards rather than promising that every previewed record
will start. The chat card shows the requested provider, linked user scope (or
all users), Markdown audit reason, pending-action state, and the previewed
workflow and delayed-auto-retry counts. Confirmed and rejected actions use the
live pending-action state instead of the original pending result snapshot.

The chat-reading MCP tools return compact navigation payloads intended for
both agent context and chat UI cards. `list_chats` accepts an optional `scope`:
`global` selects regular Syrus chats and a coworker name selects that
coworker's chats. With no scope, regular Syrus chats default to `global` and a
coworker chat defaults to its own coworker. Reading another coworker's scope
requires explicit permission; a permanent permission applies consistently to
both listing that scope and reading the transcripts it exposes. Normal user
and tenant access boundaries still apply. The tool also accepts optional `mode`,
`job_id`, and `has_attached_jobs` filters and returns `chats` with `id`,
`title`, `mode` (nil is reported as the effective default `planning`),
`repository`, `message_count`, `attached_jobs_count`, `attached_jobs`, and
`updated_at`, the resolved `scope`, plus pagination metadata. `attached_jobs` is capped to the first
five attached Jobs and includes each Job's `id`, `slug`, `title`, `state`, and
`repository`. `search_chats` returns one row per matching message with
`chat_session_id`, `message_id`, `chat_title`, the same chat mode/attached-Job
summary fields, `repository`, `role`, `snippet`, and `created_at`, so clients
can link directly to `/chats/:chat_session_id#message-:message_id` while still
showing repository context and highlighted snippets. `read_chat_messages`
returns `chat_title`, `page`, `has_more`, `next_page`, and `messages` with each
message's `id`, `role`, `content`, and `created_at`; callers should treat
`has_more` as a neutral "another page is available" signal because page
direction is defined by the tool's ordering contract, not by the field name.

`repo_info` always returns the authoritative metadata stored for the current
attached repository. Remote default-branch metadata, recent commits, and
branch heads are best-effort additions. The response includes per-field
`provenance` and bounded `incomplete_fields` entries when GitHub access is
missing, denied, rate-limited, unavailable, or points to a renamed repository.
If the chat already has a local checkout, commit and branch data may fall back
to that checkout and is labeled accordingly; provider request details and
credentials are never returned.

For `list_chats`, `list_repositories`, `read_chat_messages`, and
`read_run_transcript`, one-based page numbers are capped at 10,000 before SQL
offset calculation. A normal page beyond the result set still returns an empty
page; callers should not use the cap as a deep-pagination discovery mechanism.

Sidebar pinning is exposed separately from pinned context. `pin_chat` and
`unpin_chat` mutate `ChatSession#pinned`, the same state the recent-chats
sidebar uses for its pin control; `update_pinned_context` and
`remove_pinned_context` continue to mutate only the per-chat context note.
Both pinning tools default to the current chat session and accept an optional
`chat_session_id` for another visible, active chat in the current chat user's
accessible chat scope, but only the chat owner may change this shared pin
state. They are idempotent: pinning an already-pinned chat or
unpinning an already-unpinned chat succeeds and returns the current `pinned`
state.

`remove_pinned_context` returns the current chat's `chat_id`, the cleared
`pinned_context` value, and the previous text as `removed_pinned_context`.
The chat card links back to that chat and renders the removed text as a
bounded Markdown preview with a full-content dialog. Pending, empty,
malformed, and tool-error responses use explicit card states; raw details
remain available through the standard redacted tool-result disclosure.

Job-navigation MCP tools use the same compact-card posture. `search_jobs`
searches across all repositories visible to the current chat user by Job title
and stored body text, accepts an optional exact `state` filter, defaults to 20
results, and caps `limit` at 100 to match sibling list tools.

Job inspection stays progressive for Jobs with long histories. `read_job`,
`list_job_workflows`, and `explain_stuck_job` return bounded Workflow and Run
summaries; use `read_run_transcript` for paginated transcript chunks. Transcript
metadata reports both cumulative `agent_diff_bytes` and per-Step
`step_agent_diff_bytes`, plus the Run's base and head SHAs. `get_job_diff`
selects the newest Run with a stored diff and prefers its per-Step diff. Pass
`run_id` to inspect a particular iteration and set `artifact` to
`step_agent_diff` or `agent_diff` when the caller needs that exact artifact;
diff text remains paginated and redacted.

`read_job` also returns the canonical bounded recovery decision and durable
intervention history: outcome, headline, measured and inconclusive failures,
whether infrastructure affected the verdict, compared repair revisions, stop
reason, recommended action, canonical references, and actor/origin provenance.
`read_workflow` returns the same decision plus bounded repair-loop and stop
summaries; callers do not need to reconstruct recovery state from every Step or
the transcript.

Mention gating: `ChatSession#should_trigger_agent?` is computed live
from `chat_participants.count`, not a stored setting — chats with 0-1 human
participants trigger the agent on every message; chats with 2+ require a
resolved mention of Syrus, the chat's implicit coworker, or an agent on the
chat roster in that specific message. Mentions are stored on the
message as `{ kind, id, handle, start, end }`; exact handle resolution prevents
prefix collisions, and rendering uses the mentionable's current handle. Human
mentions are highlighted and create an in-app notification for the mentioned
participant, but never trigger an agent turn. Users can disable mention
notifications in their notification preferences.

An exact structured mention of the chat's implicit coworker or a rostered
coworker runs that coworker with the chat owner's provider settings and spend.
Coworkers that are neither the chat's implicit coworker nor on its roster are
not resolved, rendered, notified, or run. All turns in one chat share the same
serialized chat-turn concurrency lane.

Archive and clear-history mutate the shared conversation and are therefore
owner-only, as is the session-level sidebar pin. Archiving soft-deletes the
chat, removes its active workspace, and stops in-flight work. Archived chats
are omitted from the sidebar by default; enable **Show archived chats** in the
recent-chat sidebar settings. The owner can select **Unarchive** beside a
disabled row to reopen the same conversation. Search entries and the workspace
are rebuilt. Removed workspace files, revoked shares, cancelled wakeups and
stopped turns stay gone. A loop interrupted mid-iteration stays paused until
you resume it. Hiding and unhiding only change personal visibility.

The recent-chat sidebar also summarizes Jobs created from confirmed proposals
in a chat and Jobs for which that chat is the earliest active discussion
attachment. A clock marks queued work and a spinner marks running work.
The active count excludes landing and CI-repair workflows. Fresh failures
and review or approval results keep their status icons until that participant
opens the chat. Hovering or focusing a
row's indicator cluster opens a portaled breakdown of agent, Job, Epic, goal,
pending-action, and scratch-pad activity. On touch devices, tapping the
indicator cluster toggles that breakdown; touching elsewhere in the row opens
the chat without opening the breakdown. Collapsed groups roll up Job activity
so work remains visible. Within each running, failed, or PR-ready section, Jobs
from the same Epic share one compact Epic summary with its title, segmented
state progress, and current-step counts. Open the progress bar to read
the count at each stage. Landing, approved, merged, and no-change outcomes
have separate labels. Healthy and finished Epics start
collapsed; Epics with failed or attention-marked Jobs start expanded. Epic and
Job slugs retain their entity preview, copy, and navigation interactions, and
long Job lists scroll inside a bounded popover. Unread messages use the existing
bold title without a separate dot.

### Confirmed-proposal Job outcomes

Meaningful outcomes for a Job created from a confirmed proposal automatically
start a turn in each originating chat. This includes becoming ready for review,
implementation or landing failure, successful landing, and abnormal closure.
When an Epic merge train or an epicless Job bundle lands, Syrus sends one
aggregate landing turn per originating chat after member reconciliation instead
of waking the agent once for every landed member. The aggregate identifies the
landing unit and integration commit and lists both landed and unresolved member
Jobs. A partial reconciliation is a warning; a later repair can notify only for
the members that were unresolved. Standalone Job landings remain separate.
Routine scheduling and progress states do not start turns. These outcome turns
go directly to the normal live chat agent rather than through ambient-event
relevance filtering. The agent first checks current Job state, then responds or
acts normally when useful. If the full conversation shows that the outcome is
irrelevant, the agent can explicitly dismiss that one event. Once dismissal is
recorded, the complete event turn collapses into an expandable audit row,
including progress commentary, routine provider telemetry, inspection and
dismissal tools, their results, and the dismissal reason. An active question,
pending confirmation, warning or error, failed tool, or structured request for
operator attention keeps the turn expanded. Future subscription features
may widen the watched transitions, but are not required for this baseline
delivery behavior.

The sidebar settings can filter the paginated list to unread chats. The chat
currently open remains visible after it is marked read and drops out when the
operator navigates away.

The normal UI only offers chat provider selection before a chat has started;
after the first message, chat settings show the stored provider as read-only.
Operators can still intentionally switch an existing chat through the chat
provider switch endpoint. That path enqueues `SwitchChatProviderJob`,
rehydrates provider-specific session state, rewrites the stored session
metadata, and updates `chat_provider` deliberately. Direct chat updates cannot
change `chat_provider`; user-level chat/agent provider settings remain
defaults for future chats only.

When the current user's usage is exhausted for a provider, chats whose effective
provider matches that provider include `provider_availability` in list/detail
payloads and show a red triangle warning in the sidebar, header, and chat
settings. Starting a new chat on another configured provider avoids the warning
for that new conversation; an existing chat only clears it after the explicit
provider switch endpoint updates that chat's stored provider. Transient
provider circuits are not treated as usage exhaustion and keep their existing
non-red UI.

## Chat about this

A Job whose page shows no chat link at all -- a bug report or an externally
ingested Job, neither of which was proposed from a chat -- offers a
"Chat about this" action (`POST /api/v1/app/jobs/:job_id/start_chat`,
`Api::V1::App::JobChatsController`). It is hidden once the Job already has
either kind of chat link: the proposal-provenance `source_chat`/`origin_chat`
above, or a discussion chat already started this way.

Starting one creates a fresh ordinary chat scoped to the Job's repository,
seeds a first user turn with only a durable Job reference, pins the chat
provider, and enqueues the title-generation and chat-turn jobs so the agent
responds immediately after redirect. It also attaches the Job via the same
`ChatAttachment` polymorphic join that backs the sidebar attachment lists in
this doc -- so the link is immediately visible both ways: the chat's Jobs
attachment list includes the Job, and the Job detail page's chat link now
points at this chat going forward (`Job#discussion_chat`, the earliest-attached
active chat session; see `App::JobDetailPayload#discussion_chat_json`). Re-running
the action once a discussion chat exists redirects to that chat without creating
a second thread or synthetic turn. Only a participant can continue an existing
discussion chat; repository write access alone cannot post into another user's
private chat. The endpoint itself requires write access to the Job (creator,
write-tier repository member, or admin -- the same
`authorize_job_mutation!` gate other Job actions use); `ChatAttachment`'s
validation only requires read access to the Job's repository, matching the
looser bar Repository attachments already use, so it never blocks the
write-gated action above it. This link is plain conversation, not ownership:
unlike Coding/Local Mode's `linked_chat_id`, it never blocks automation or
takes over the Job's implement step.

The `chat_context_compaction` feature flag currently has no effect: its
algorithm would keep a chat's durable `ChatMessage` transcript while no longer
replaying all older raw messages into the provider session, but its only
consumer (the admin Supervisor chat) has been removed, and
`ChatContextCompactor` is hard-coded off pending a decision on whether to
generalize it to ordinary chats. See `config/syrus_docs/feature_flags.md`.

The chat composer recognizes leading slash commands. Typing `/` opens the
command palette.

System commands run in the browser without sending a message to the agent.
Navigation commands include `/jobs [filter]`, `/job [id]`, `/epic [id]`,
`/prs`, `/issues`, `/proposals`, and `/review [id]`. ID commands without an ID
open the shared Job/Epic picker, scoped to the attached repository when
possible. `/review` opens the selected Job's pull request. `/bookmark <label>`
stores a chat bookmark, and `/schedule [time] [message]` stores a one-shot
operator message for later.

Mutating commands show an inline confirmation before running. `/approve [id]`
approves an implemented Job for landing through `POST /api/v1/app/jobs/:id/approve`.
It accepts `JOB-123`, `job-123`, or `123`; without an ID it opens the Job picker
filtered to `implemented` Jobs. Interactive approval clients send the Job's
displayed `entity_revision` as `expected_revision`; the endpoint rejects a
missing or superseded revision and requires the operator to review again.

Skill commands, such as `/canvas`, `/feedback`, `/propose`, and `/remind`, are
sent through the normal chat message path so the agent can interpret them and
call the matching MCP tools. `/remind` routes to `schedule_wakeup`: the agent
uses `delay_minutes` for short relative reminders within 24 hours, or `fire_at`
with an absolute UTC ISO 8601 timestamp for specific dates/times and longer
one-shot reminders.

The wakeup tools have dedicated transcript cards. `list_wakeups` shows each
pending wakeup's prompt and fire time, and `cancel_wakeup` shows a linked wakeup
reference plus the cancelled prompt and fire time. Cancellation failures,
including a wakeup that is missing or no longer pending, render as an explicit
error state rather than generic tool output. A successful `cancel_wakeup` MCP
result includes `cancelled`, `wakeup_id`, `fire_at`, and `prompt`; older
transcripts that only recorded the first two fields can recover the display
context from an earlier `list_wakeups` or `schedule_wakeup` call when present.

Choose a scheduling mechanism by what must execute, before considering whether
the cadence is one-shot or recurring. `schedule_wakeup` continues the current
conversation: it stores a one-shot prompt, needs no confirmation, and starts a
future agent turn in the same chat without creating a repository Job. Use it
for “remind me here,” “wake this chat,” conditional follow-ups, and chained
rechecks. For example, “check every other day; if blocked, set a new reminder
here” is a chain of one-shot wakeups: each turn checks the condition and, only
when needed, schedules the next wakeup.

Because wakeups need no confirmation, the chain is bounded instead. A turn that
a wakeup started may schedule only one follow-up wakeup; a second
`schedule_wakeup` in the same turn is refused. A chain of more than
`wakeup_chain_limit` wakeups in a row (default 100), each scheduled by the
previous one's turn with no message from the user in between, is refused too:
the agent asks in chat whether to continue, and the user's reply starts a new
chain. A turn the user started can schedule as many wakeups as it needs; each
starts a chain of its own.

`schedule_recurring` is unattended repository automation. It proposes a
recurring task for operator confirmation; once confirmed, every fire creates a
new `cron` Job and Workflow against the repository. It never wakes or resumes
the originating chat. Use it for work such as “run the dependency audit every
Monday and open a PR,” not conversational reminders. Its confirmation card
warns about these execution semantics, and obviously chat-directed prompts are
rejected with guidance to use `schedule_wakeup`.

## Coding Mode existing-Job takeover

Coding Mode exposes `open_in_coding_mode(job_id)` to let a chat agent take over
an existing `implemented` or `approved` Job when the operator explicitly asks
for that Job. The tool reuses the same `JobCodingMode::Takeover` service as the
Job detail **Open in Coding Mode** action: approved Jobs are unapproved first,
the Job moves into `coding`, `linked_chat_id` records the owning chat, and the
chat checkout is materialized on the Job branch. If checkout setup fails after
the database claim, the service releases the Job back to `implemented` so there
is no chat-owned Job without a usable checkout.

The takeover service enforces the one-active-Job rule for Coding Mode. It
rejects a takeover when the chat already owns another active coding Job, when
the chat has an active coding checkout for different work, when the target Job
is already linked to a different chat, or when incompatible runtime work owns
the Job. Queued initial workflow work is the explicit exception: the workflow
trigger-kind registry marks it as a coding takeover hold, so a parked first
attempt does not block an operator from taking over implementation in chat.

Canceling a Coding Mode checkout uses `JobCodingMode::CancelTakeover`. For a
taken-over Job, this single backend operation discards the chat checkout and
calls `release_coding_mode_takeover!`, clearing the link and returning the Job
to `implemented`. If the checkout belongs to fresh chat-authored work rather
than a taken-over Job, cancel keeps the existing checkout-discard behavior.
Chat agents can call the `cancel_coding_checkout` MCP primitive for this exact
flow. It is intentionally non-magical: it releases the active checkout/takeover
state and reports before/after status, but it does not preserve, migrate, or
apply code changes. Agents must create a local backup branch or tag first when
the operator wants to recover commits from the current checkout.

The three pieces of state are related but distinct:

- The **git checkout state** is the local branch, HEAD, dirty state, and commits
  ahead of the default branch in the chat workspace.
- The **chat coding checkout state** is the chat session's active checkout
  branch and any linked Coding Mode checkout ownership.
- The **Job lifecycle state** is the Job's state machine value (`implemented`,
  `approved`, `coding`, and so on) plus `linked_chat_id` when a chat owns the
  implement step.

Use `reset_workspace` with no confirmation as the read-only status check. It
reports the active checkout branch, HEAD, dirty/ahead state, linked coding Job
if any, and valid next handoff lanes. `reset_workspace(confirm_discard: true)`
is only the fresh-default-branch escape hatch; it is not the takeover cancel
path.

Recovery recipe for "I committed before opening/taking over the existing Job":

1. Preserve the current local work first, for example with a backup branch or
   tag in the checkout.
2. If the chat has a conflicting active coding checkout, call
   `cancel_coding_checkout` to release it. This may discard the current checkout,
   so step 1 must happen first.
3. Call `open_in_coding_mode(job_id)` for the existing `implemented` or
   `approved` Job.
4. Cherry-pick or apply the saved commits onto the Job branch now checked out by
   Coding Mode.
5. Commit, verify the working tree is clean, and call
   `complete_implement_step(job_id)` when the operator confirms handoff.

Use `submit_coding_changes` only for new chat-authored work with no existing Job
handoff lane. Submitting from a branch that already belongs to a Syrus Job would
create a new CodingHandoff Job rather than update that existing Job, so the
chat MCP tool refuses existing Job branches and points the agent back to
`open_in_coding_mode` plus `complete_implement_step`.

An explicit `submit_coding_changes(branch:)` value names the branch the worker
must find in that repository's chat checkout; request time does not assert that
it is currently checked out. After confirmation, worker-side capture rejects a
missing checkout, a different active branch, a dirty tree, or no committed
changes before creating a Job. Normally the request remains a pending action
for operator confirmation. An active Chat Goal with `auto_submit_jobs` instead
auto-enqueues confirmation immediately, so the tool returns `confirming` and
capture may enter the chat worker queue without a separate operator click.

Repository skill commands, one per skill resolved for the chat's attached
repository (`/skill-name key=value ...`), are appended to the palette
dynamically — they are not part of the fixed command list above and vary per
repository. They execute immediately with no confirmation card, reusing the
chat's own Coding Mode turn rather than a separate execution path. See
`skills.md`'s "Slash-command execution in chat" section for the full
resolution, Coding Mode gating, and handoff-confirmation behavior.

## One-shot shell commands in Coding Mode and Local Mode (the chat shell-command cancellation feature)

Typing `!` as the first character of an empty composer, in a `coding`- or
`local`-mode chat, flips it into command-mode styling (red border/background/
text, like the slash-command derived state; shown every time, no one-time
dismissal) and routes Send to this endpoint instead of the normal
message/enqueue path. Backspacing the draft back to empty reverts to a
normal message. While a command is running, a second `!` submission is
blocked client-side (mirroring the endpoint's one-in-flight rule) and the
composer shows a stop control in place of the normal "stop agent" button,
calling the cancel endpoint below. There is still no dedicated read/poll

Requirements enforced by the endpoint and `ChatShellCommandJob`:

- Gated on the mode's feature flag (`Feature.coding_mode_enabled?` /
  `Feature.local_mode_enabled?`), the chat being in `coding` or `local` mode,
  a repository attached, the same repository write-tier check Job mutations
  use (`RepositoryPolicy#write?` via `BaseController#authorize_repository_write!`),
  and the mode's own readiness check (`ChatShellCommandExecutor#precondition_error_code`)
  — an active coding checkout for Coding Mode, a daemon that has completed the
  real "connect" handshake for Local Mode (`ChatSession#daemon_connected?`,
  not merely `LocalDaemonSession#connected?`'s row-exists/not-yet-disconnected
  check — a session row is minted as soon as the operator requests a connect
  token, before `syrus local` has actually dialed in).
- In Coding Mode, refused with the error code `containment_required` while
  the instance requires contained chat execution: the command would run on
  the worker, in the checkout the contained agent writes, outside its
  container. A command queued before the setting changed is refused when its
  job runs. Local Mode commands are unaffected; they run on the operator's
  own machine.
- Only one command may run at a time per chat session, and a command is
  refused while an agent turn already owns the checkout
  (`turn_in_flight?`/`agent_busy?`). `ChatShellCommandJob` also joins
  `ChatTurnJob::CONCURRENCY_GROUP` so a shell command and an agent turn can
  never touch the same checkout concurrently.

- `POST /api/v1/app/chats/:chat_id/shell_commands/:id/cancel` interrupts an
  in-flight command through the mode's executor: Coding Mode stamps the
  associated `SpawnedProcess`'s existing `kill_requested_at` switch (the same
  cross-pod kill mechanism the admin Processes page uses); Local Mode calls
  `LocalToolCall#request_cancel!`, which broadcasts a `"cancel"` message on
  the daemon's tool-call stream that `LocalTunnelChannel` turns into a
  `{ type: "cancel_tool_call", tool_use_id: }` frame over the tunnel — a new
  protocol message type added for this (the tunnel previously had no
  mid-command cancellation). The daemon CLI (`cli/cmd/local.go`) tracks a
  cancel function per in-flight tool call and kills the shell subprocess on
  receipt, replying with its normal `tool_result` frame carrying
  `"killed": true`. If the daemon disconnects entirely while a command is
  outstanding, `LocalDaemonSession#mark_disconnected!` fails any
  pending/dispatched `LocalToolCall`s immediately rather than leaving the
  chat's single-in-flight lock held for the full 24-hour backstop.
- Local Mode tool calls persist the requester's response deadline. A call is
  claimed for daemon execution only once and only before that deadline; if the
  requester times out, the call becomes terminal and is not dispatched by a
  later daemon reconnect.
- On completion or cancellation, the command and its captured combined
  stdout+stderr (capped at `ChatShellCommand::MAX_OUTPUT_BYTES`) are recorded
  on a `ChatShellCommand` row, and a `role: "user"` `ChatMessage` carrying
  `content["chat_shell_command_id"]` is always posted and a normal
  `ChatTurnJob` is enqueued so the agent sees and responds to the command and
  its output.

Independently of bookmarks, user and assistant messages can be pinned via
`ChatMessagePin` (`POST`/`GET`/`DELETE /api/v1/app/chats/:id/pins`), gated on
the same `pinnable?` role restriction as `bookmarkable?`. Pin state is shared
across all chat participants, not per-user. The SPA shows a hover-revealed
pin toggle on each pinnable message bubble and a top-of-chat bar with the 3
most-recently-pinned messages as truncated single-line previews (newest
first); clicking a preview scrolls to and highlights that message, reusing
the bookmark scroll-to-anchor mechanism. When more than 3 messages are
pinned, the bar's "+N more" affordance opens a "Pinned" tab in the right-side
workspace panel (`availableWorkspaceTabs` in `workspaceTabs.ts`) listing every
pinned message with its sender, a relative timestamp, and the same
click-to-navigate behavior. `ChatMessagePin` broadcasts `upsert_pin`/
`remove_pin` app events (`changed: ["pins"]`) so the bar, panel, and toggle
stay live for every participant.

## Media attachments

The composer accepts raster images (JPEG, PNG, GIF, and WebP), PDFs, and a
conservative allowlist of readable text, markup, structured-data,
configuration, diagnostic, changeset, and source-code files. The shared
`config/chat_attachment_policy.json` policy combines recognized extensions or
extensionless build filenames with compatible MIME types; this permits the
`text/plain` and `application/octet-stream` values browsers commonly assign to
source files without permitting arbitrary binary uploads. Text payloads must
be strictly Base64 encoded, NUL-free valid UTF-8. ZIP archives (`.zip`) are the
only accepted archive type; they are stored as opaque files and never
enumerated or extracted on upload (agents may inspect one explicitly in their
isolated workspace). Each attachment is limited to
5 MB and a message's attachments to 20 MB total.

Every accepted file is materialized under the chat workspace's `attachments/`
directory with a collision-safe prefix and a sanitized recognizable basename.
The agent prompt names the display file and its exact path for every provider.
Provider-native image input and Claude PDF input remain optional optimizations;
they are not the compatibility contract. HTML and SVG remain source text in the
transcript and are offered only as downloads, never rendered in the application
origin.

`propose_job`, `propose_epic_with_jobs`, and `submit_chat_feedback` all accept
an optional `media` array of refs in the form `snapshot:ID` (a whiteboard
snapshot saved via `save_canvas`), `chat_image:ID` (a pasted/attached chat
image), or `preview_panel_version:ID` (a preview panel mockup's published
source files, see `preview_panels.md`; `show_preview`'s response includes
`version_id`). `list_chat_media` lists the refs currently available in the
session and includes chat-scoped image file paths for inline thumbnail preview
in the operator transcript. Its transcript card links image sources and saved
snapshots, opens every media kind in the shared full preview, and displays
scalar context supplied by registered media sources. The refs remain the
stable values to pass back to proposal and feedback tools. The `ChatMediaRef` format is shared across
proposal and feedback validation so a malformed or out-of-session ref is
rejected consistently.

`propose_job` and `propose_epic_with_jobs` also accept `for_active_goal`.
It defaults to false. Set it true only when the proposed work directly advances
the chat's active goal; unrelated or opportunistic follow-up proposals should
remain unlinked so their later Job state changes do not wake the goal loop.

The chat `update_job` tool may change a Job's title or description only before
execution begins. The editable states are `backlog`, `needs_triage`,
`triaging`, `blocked_by_epic`, and `queued`. Once the Job enters `running` (or
any later execution state), its source prompt is immutable; use feedback or a
new Job instead of rewriting the definition that an existing attempt consumed.
Started Workflow, WorkUnit, or Run evidence also freezes the definition when a
Job's denormalized lifecycle state has become stale.
The state check and definition update hold the Job row lock together, so a
concurrent start cannot race a late edit.

Standalone direct Job and Epic bundle proposals accept `route_to_backlog`. It
defaults to false, preserving normal confirmation behavior. For a direct Job,
Backlog creates the owned Job without advancing triage. For an Epic bundle, it
creates the Epic in `backlog` with its complete child Job chain, proposal media,
chat link, and goal link intact. Its children remain blocked by the Epic, and
no initial Workflow or Run is created until an operator starts the Epic through
the normal lifecycle. Grouped Epic proposal children cannot be routed
individually.

The Jobs workspace's Proposed section adds selection checkboxes to these
pending Job and Epic proposals, including a select-all control. Once anything
is selected, operators can backlog, implement, or reject Job-only, Epic-only,
or mixed selections. Implement starts a newly materialized Epic just like the
Epic proposal card's Implement action. Each Implement or Backlog click submits
one batch. Syrus confirms prerequisites first, continues after failures, and
lists each failed proposal with its reason. Successful proposals stay filed.
Each response chat gets one acknowledgment summarizing its successful Jobs,
Epics, and child Jobs. A busy chat receives it after its active turn.

`propose_job` also accepts `investigation` for a read-only "go look into X and
tell me what you find" request (a QA walkthrough, an audit, answering a
question about behavior) where no pull request is expected. It defaults to
false. When true, confirming the proposal creates a Job with `investigation:
true` (see `Job#investigation_launch?`), which dispatches `Workflows::Investigation`
(`prepare -> investigate -> submit_report -> auto_close`) instead of the normal
implement/PR chain, so a thorough answer with no code changes is a fully
successful outcome. The proposal card shows an "Investigation" badge when set.
Unlike `route_to_backlog`, `investigation` is not restricted to the standalone
direct Job proposal card — it can be combined with `epic_id` to target an
existing Epic, and both `ChatProposalFiler` and `ChatEpicProposalMaterializer`
propagate it onto the created Job either way.

Chat is not the only way in. An issue labelled `Workflows::INVESTIGATION_LABEL`
(`syrus-investigation`) is filed as an investigation at ingest, so an
investigation can be requested from GitHub without going through a chat
proposal. The label is read once, when the issue becomes a Job: adding it later
does not convert an existing Job, because the chain is chosen when the first
workflow is instantiated.

Two related notions are deliberately separate:

- `Job::Kind` `investigable` says a kind may carry `investigation: true` at
  all. `direct` and `issue` are investigable; so is the operator-briefing
  plugin's `briefing_generate`.
- `Job#investigation_launch?` says the investigation *chain* should be
  dispatched, and additionally requires the kind to be operator-facing. An
  infrastructure kind such as `briefing_generate` carries the flag
  descriptively while owning its own workflow, and launching the investigation
  chain for it would replace that workflow.

`propose_job` accepts an optional `provider` override, and
`propose_epic_with_jobs` accepts an optional `provider` per child Job
(`jobs[].provider`), to pin the implementing provider for the filed Job
(e.g. `muse`). Omit it (or pass `"default"`) to keep the current behavior:
the Job inherits the repository/user default provider at confirmation time.
Values are validated against `Job::ProviderSetting::Base.values` and unknown
providers are rejected before the proposal card is created. The override is
persisted on `ChatProposal#provider_setting` (default `"default"`) and applied
at filing time: `ChatProposalFiler` and `ChatEpicProposalMaterializer` set
`Job#job_provider_setting` from the proposal and resolve `agent_provider`
through `Job::ProviderSetting::Base`, preserving the existing
advance-after-triage ordering. Proposal payloads and the chat proposal card
surface the override for confirmation display; dependency and linear-chain
validation are unchanged.

`propose_job` accepts `priority`, and `propose_epic_with_jobs` accepts a
`jobs[].priority` for each child. Valid values are `urgent`, `high`, `medium`,
and `low`; omission defaults to `medium`. The proposal card displays the
selected priority, and confirmation copies it onto the Job before the initial
state transition, so admission and the first queued Run use that priority.

`propose_job` requires `planned_execution.capabilities`, and
`propose_epic_with_jobs` requires `jobs[].planned_execution.capabilities` on
every child Job. Callers must choose explicit execution capabilities before the
proposal card is created: `{"os":["linux"]}` or `{"os":["macos"]}`. `os` is
the only permitted dimension; architecture, runtime, toolchain, feature, and
free-form dimensions are rejected with guidance to put dependencies in
repository preparation. Missing or
empty capabilities are rejected instead of being inferred from proposal
title/body text.

## Proposal and Automation actions

In an active chat you own, available actions depend on your repository access,
chat mode, enabled plugins and permissions. Pick the exact proposal, group or
pending action to review. If it changes, reopen the review before continuing.

- **Propose job** and **Propose epic with jobs** create editable drafts.
  Choose a writable repository and a platform for each Job. **Propose epic**
  (727) is retired because a new Epic needs at least one child Job.
- **Edit proposal** saves changes without confirming. **Confirm proposal**
  lets you choose Backlog or Implement where supported. **Reject proposal**
  discards the draft. **Create batch** lets you review and select up to 500
  proposals. Prerequisites can be included automatically. If a draft, its
  children or a required draft changes before filing, review the failure
  before retrying. Other successful filings remain in place.
- **Confirm group** and **Reject group** apply to the listed actions together.
  **Delete group** (91) only hides a resolved group and leaves its results intact.
  For standalone pending actions, confirm, edit supported fields or cancel
  where available. **Withdraw pending action** rejects a pending request or
  cancels a queued one.
- **Update pinned context** and **Remove pinned context** affect future messages.
  **Create coding job** requires Local Mode, an eligible repository you own and
  no active coding Job linked to the chat. It links the Job without submitting
  changes. If Syrus requests permission, review the request in chat first.

## Proposal dependencies

Chat proposal cards can declare dependency edges to existing Jobs/Epics or to
other Job proposal slugs in the same chat.
If you file the dependent Job first, it waits for the upstream proposal to
become a Job. Syrus keeps the chosen dependency mode and stage when it
connects the Jobs. If the proposal becomes unavailable, the dependency
continues to block the filed Job.

Pending dependency payloads include `unresolved_ref_kind` and
`unresolved_ref_state`, allowing operators and tools to distinguish actionable
pending proposal references from stale or orphaned references.

Syrus checks each dependency against its chosen mode when you create, edit,
or confirm a proposal. For example, a cancelled Job cannot satisfy `success`
but can satisfy `closed`. A merged Job can satisfy `success` while a
`deployment_stage` dependency still waits for the requested rollout.

The chat MCP `add_job_dependency` tool accepts `satisfaction_mode`. The default
`success` mode is for implementation ordering: it can release dependent execution
once an upstream Job has an implemented PR with a durable head, before landing,
while final dependency satisfaction still requires a successful close.
Use `landed` when execution must wait until an upstream Job closes through a
genuine landing outcome with a recorded `landed_sha`. A genuine `not_needed`
close also satisfies `landed`, because there was no repository change to land.
`landed` accepts only Job targets. Epic completion is not
proof that one individual Job landed, so Epic targets are rejected for this mode.
Use `closed` only for cleanup or teardown gates where the dependent Job should
start once the target Job is terminal even if it was cancelled.
For a rollout gate, use a stage declared in the upstream repository’s
`deployment_stages`. Use `dependency_requirements` on `propose_job` or on
each child in `propose_epic_with_jobs`. Each entry names
one existing `job_id` or a `proposal_slug` from this chat, including a sibling
in the submitted bundle. Bare `depends_on_job_ids` and `depends_on` entries
default to `success`.

For a Job prerequisite shared by every child, set
`epic.dependency_requirements` with the same modes and an external Job
`proposal_slug` or existing `job_id`. Bare `epic.depends_on_job_ids` wait for
successful closure. Reserve `epic.depends_on` and
`epic.depends_on_proposal_slugs` for Epics. Choose an Epic proposal slug
such as `release-api`. The form `epic:<number>` refers to a filed Epic
and is reserved. Either card can be confirmed
first. A withdrawn Job card keeps the filed Epic blocked. A
`deployment_stage` gate requires delivery to the named upstream stage,
even after merge.
Epic details show a generic blocker if you cannot view the upstream Job.
For pending proposals, you need access to both the original chat and the
target repository to see the proposal details.

Before confirming, choose **Edit** on a Job, an Epic child, or the whole
Epic. Search **Proposal dependencies** for an unfiled Job or **Job
dependencies** for a filed one. Choose a mode for each Job. Only
**deployment stage** asks for a stage name. Enter the upstream repository’s
configured name, even when the downstream repository uses different names.
Switching modes clears the stage. Removing a dependency removes its condition.
Filed Epics appear under **Epic dependencies**. You can remove one there
without changing a Job prerequisite that has a matching proposal slug.
Save and check the conditions on the card before confirming.

To wait for production before the upstream Job exists, use
`{"proposal_slug":"release-api","satisfaction_mode":"deployment_stage","required_deployment_stage_name":"production"}`.
Filing the dependent first keeps it blocked until the upstream Job exists
and reaches production. Syrus checks the stage again at filing and resolution.
If the stage disappeared, restore it or correct the dependency before retrying.
Open children on the same Epic train must use `success` because they land
together. Put work that needs a prior landing, closure or rollout in a separate
landing unit.

Withdrawing or rejecting an upstream proposal leaves every filed Job that
depends on it blocked, including Jobs waiting for default success. Use
`add_job_dependency` in Chat to add a replacement Job with the intended mode
and stage. Then remove the unavailable proposal from the dependent Job’s
dependency list. The Job stays blocked until you remove all unavailable
dependencies and the remaining requirements are satisfied. Remove all references
to the unavailable proposal before permanently deleting it or its chat.

A `propose_job` card with `epic_id` set targets an existing Epic — confirming
it adds the Job as that Epic's child instead of creating an epicless direct
Job. The proposal edit modal shows the target Epic as a removable pill; an
operator can clear it before confirming so the Job materializes without an
Epic. There is no UI to assign or change the target Epic to a different one
from the edit modal — only remove it.

## Break-glass GitHub access for manual runs

Use deterministic repair tools whenever they can express the repair. As an
explicit last resort, `manual_agentic_run` accepts `github_access: true` plus
provider-verifiable `expected_outcomes`. The confirmation identifies the
repository, GitHub App identity, permissions, credential use, external-write
risk, and whether destructive operations were separately requested.

Confirmation starts a `break_glass_repair` Workflow on a worker advertising
`toolchain:gh_broker`. A failed `gh` check blocks the repair agent. Each repair
Run stops at 15 minutes or 100 provider-reported tool calls and requires
operator review if either limit is reached.
Distributed graders use their own target requirements and can run on workers
without the broker capability.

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

The credential exists only for that manual Run, is scoped to the Job's
repository, and is removed when the agent invocation ends. Authenticated
repository-scoped `gh api` and Git transport reject other repositories.
High-level `gh pr`, `gh issue`, and other GraphQL-backed commands are
unavailable because their requests cannot be safely repository-bound. Direct
Git pushes are treated as destructive because the credential boundary cannot
safely distinguish every force/delete ref update; ordinary committed output
should use Syrus's normal publication step. Invocations are audited without
recording the credential, and Syrus checks declared branch/PR state, labels,
or comments through its own provider client after publication. Agent prose is
never accepted as proof. A failed check fails the Workflow and records
publication recovery evidence. Ordinary implementation, grader, reviewer, and
manual Runs remain credential-free. Permission, pending-action, repository
policy, and secret-redaction boundaries still apply.

For a branch produced by the manual implementation itself, set the declared
branch `sha` to `local_head`; verification then requires the provider branch to
equal the exact implementation HEAD recorded by the Run. Otherwise provide an
exact 40-character SHA.

## Cross-chat messaging bridge

Chat agents can ask to create a coordinated batch of new threads with the
deferred `spawn_chats` tool. A request contains one to ten initial prompts,
with optional titles, configured chat providers, and accessible repository
slugs. Syrus validates the entire request first and shows one grouped
confirmation; rejecting it creates nothing. Confirmation creates each chat
independently, starts its first agent turn through the normal message path,
pre-opens a zero-hop bridge thread from the originating chat with a coordination
budget of `ChatBridgeThread::DEFAULT_MAX_HOPS` (100), and posts every resulting
`CHAT-<id>` and bridge `thread_id` back into the originating chat. The agent can
then use `send_chat_message(thread_id: ...)` from the confirmation-triggered
turn without repeating the spawned chat's initial prompt. A
failure in one member is reported alongside the successfully created chats
instead of rolling the batch back.

The chat MCP `send_chat_message` tool is the agent-facing entry point.
Supply `target_chat_session_id` to open a brand-new thread, or `thread_id`
to reply within one that is already open — exactly one of the two is
required. Authorization for both the calling chat and the target chat
reuses `find_chat_session!` (`AuthorizationSupport`, the same
same-operator-owns-both-chats check `read_chat_messages` and `search_chats`
use), and `ChatBridgeThread`'s own validation backs that up at the model
layer. Opening a new thread additionally requires that the operator's own
message in the calling chat is what triggered the current turn — checked
via `server_context[:current_message]`, which must be a real `role: "user"`
`ChatMessage` with no `requested_by` marker in its content (every automated
origin -- a wakeup, a scheduled message, a goal continuation, another
cross-chat delivery -- stamps one). This keeps an automated/system-
originated turn, such as one a wakeup fired, from spontaneously opening a
new bridge thread on its own initiative; replying within an already-open
thread has no such restriction, since the second hop of any exchange is
itself always delivered through a `cross_chat` wakeup. Opening a new thread
and its first delivery run inside one transaction, so a failure partway
through never leaves a stray open thread with no first message. The tool
returns the thread's id, `state`, `hop_count`, `max_hops`,
`hops_remaining`, and the recipient chat session id.

## Workflow questions

Implementation, response, and review agents can ask the operator up to four
structured questions in one batch. The workflow step waits in
`awaiting_answer` rather than failing or entering the retryable blocked state.
An answer from chat or another operator surface closes the question everywhere
and resumes the same provider session when possible. Chat and coworker agents
can use `list_open_agent_questions` to read open questions they are authorized
to see; each result carries the Job's state and link plus the Run, Workflow and
step it is parked on. `answer_agent_question` only requests approval: it takes
`question_id`, `answers` (one entry per question, in order; arrays when
`multiple`) and a required `reason`, validates them, and creates a confirmation
card. Nothing is answered until the operator confirms, and the question is
re-validated at confirmation time (an answered, withdrawn or timed-out question
fails with a clear outcome). Chats should propose an answer only when the
operator asked for it or agreed to it. Coworkers use the same confirmation.
Answering requires write access to the Job. A workflow already blocked by
`report_cannot_proceed` appears as one free-text question; answering it resumes
the blocked run and its provider session. Workflows waiting for an answer do
not delay patient automatic rebases.

Question eagerness resolves from a Job override, then repository setting, then
user setting, and defaults to `balanced`. The available levels are
`autonomous`, `independent`, `balanced`, `collaborative`, and `inquisitive`.
Proposal tools accept an override only with a reason recording the operator's
agreement. Optional answer timeouts use the same precedence, accept values
from one hour through four weeks, and otherwise wait indefinitely. When a
timeout expires, the agent's stated defaults answer the question and resume
the workflow.
