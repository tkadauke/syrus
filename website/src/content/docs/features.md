---
title: Features
description: Product feature reference for Jobs, Epics, schedules, chats, credentials, and repository automation.
---

# Features

## Actions for memory, insights and reviews

Available actions depend on the enabled plugins, your permissions and the
selected record. Choose a target when there is no current one. If the
record changes while you work, reopen it before trying again.

- **Memory** lets you create and edit global or repository memories, search by content, and confirm deletion or publication changes. Preview a backup before restoring it, or confirm a download to create a backup.
- **Insight** lets you confirm an analysis, preview a suggestion, open it for review or discuss it in chat. Administrators can open scheduling settings and confirm eligible suggestions for promotion to memory.
- **Briefing** opens subscription and source preferences. Confirm source suggestions or regeneration, investigate a topic in a live briefing, discuss it in chat or send feedback.
- **Review note** lets reviewers acknowledge an open range, start a discussion or reply. A reply is a draft on the original diff. Submit it separately from the Job’s Review tab.
- **Main branch** lets repository administrators confirm a grader run, check CI or open the Health page to review and request a repair.

## Actions in the inbox and settings

In the notification inbox, refresh the list, choose an unread notification or
confirm marking all notifications read. In Tags, create a personal tag, rename
one without changing its color or confirm deleting it.

In Themes, preview light and dark colors before creating a copy. **Duplicate
theme** copies the saved theme under a new name. **Export theme** downloads its
name and tokens as JSON. Edit, delete and reorder apply only to your custom
themes. Review the new order before applying it.

In Teams, creating a team makes you its first owner. Owners and administrators
can rename or delete teams and manage members. Check the team, email and role
before confirming a role change or removal. The last owner must remain.

## Smart folders in Go to…

Search **All** or **Navigation** for a built-in or personal smart folder from
any page. The parent shown next to each result distinguishes folders with the
same name. Type `jobs blocked` or `epics blocked` to narrow the results.
Repository folders show the repository they open. Only folders you can access
appear, even when their sidebar section is collapsed or hidden.

## Repository pages and Job views in Go to…

Search **All** or **Navigation** for a repository, its pages and the tabs
enabled plugins add to it. Equal names stay distinct: `documents` lists the
Documents page of each repository you can open, with the repository shown next
to it, and the repository you are viewing comes first. Add part of a name to
narrow it, for example `documents alpha`. Repository settings appear only for
repositories you administer.

Name a Job to open one of its views, for example `job 42 runs` for its
Workflows and Runs, or `job 42 source`. A saved destination stays attached to
the repository or Job it was saved for; switching repositories never retargets
it. A page or tab disappears when the plugin that provides it is disabled, the
parent is deleted or you lose access.

## Automatic recovery

Syrus chooses repairs from the recorded cause of a failure. For example, after
losing a worker it can retry the step and then restore a verified checkout.
If a required commit is missing, the checkout must contain that exact revision.
A temporary blocker can delay recovery. When the next repair needs your
decision, review the failed Workflow before starting a new attempt.

Repeated landing and rebase failures can stop automatic launches. Changing
providers or seeing different error wording does not reset that limit.
Reconciler activity records changes in the repair decision and outcome.

## Admin records in Go to…

Admins can find users by name or @handle, teams by name, maintenance tasks
by title or key, and installed plugins by their translated or default name.
A disabled plugin still has
its management page while it remains installed. These lookups work without
Global Search.

Enter a number to find matching users, teams and maintenance tasks, or narrow
the lookup with `user 42`, `team 42` or `task 42`. If a team is named
“Team 42”, it appears alongside the team with ID 42, with the ID match
first. For a process, enter
`process 42` using the record number from Admin → Processes. Ordinary text
and bare numbers leave processes out.

## Operator questions

Workflow agents can pause and ask structured single-choice, multiple-choice,
or free-text questions. Waiting questions appear in the sidebar inbox, in the
mobile Activity tabs, and at the top of the affected Job. Answering resumes the
same agent session and is the panel's primary path. Filing a repair Job that
becomes a dependency and giving up are separate alternatives. Retrying without
an answer is kept under secondary recovery options and requires confirmation:
it cancels the attempt, withdraws the question, and starts a fresh implementation
attempt without added context, so the agent may ask the same question again.

In Questions and mobile Activity, each question links to its repository and
Job. Select the Job or Epic slug to preview it, or use the adjacent copy button
to copy the slug. **Show job description** opens the description above the
question without clearing your draft or selections.

Question eagerness has five levels from Autonomous through Inquisitive. It can
be set for a user or repository, overridden while filing a Job, and paired with
an optional answer timeout in user and repository settings.

This page is the broad product-level reference. Use [Concepts](/docs/concepts)
for the data model, [Workflows](/docs/workflows) for execution chains,
[Landing Code](/docs/landing) for merge behavior, [Tests and
Graders](/docs/tests-and-graders) for validation, [Previews and Visual
Review](/docs/previews) for browser review, and [Observability](/docs/observability)
for debugging production behavior.

## User-specific permission management

Actions on a pending request let you approve one invocation, deny it, or
review similar requests. Select requests in the approval inbox and choose
**Review selected requests** to check the full selection before deciding.
In Permissions settings, review the preview before applying a rule, profile,
or bulk change. Delegating approvals requires an enabled approval provider
and an explicit resource scope.

Routing actions use the account, repository, or Job whose rules you are
editing. The first matching rule wins. Use **Explain routing** to check a
Job before reordering rules. Account credentials stay in the account editor.

The Permissions Hub at `/settings/permissions` shows the durable authority a
user has delegated to agents. User-owned rules can be added or revoked, while
inherited core and provider policy remains visible and read-only with ownership
and decisive-default explanations. Operational requests needing an immediate
decision remain a separate approvals workflow rather than durable settings.
It opens in a Simple view containing only the permission profiles. Advanced is
an obvious, remembered per-user choice for the matrix, resources, rules,
leases, history, and AI approvals; direct links to those workspaces open
Advanced automatically. Inherited policy is shown once with the default
Advanced matrix rather than repeated across its tabs.
Matrix and resource views make it possible to compare evaluator-derived
agent-by-capability states or inspect access by typed resource scope. The
matrix marks authority that varies by resource rather than presenting it as a
single global policy. Operators can edit rules, see provider presets, and
preview every item in a bulk grant or denial before confirming an atomic
change. Capability, operation, and effect names are presented in plain language
with a short explanation; their stable identifiers remain visible as secondary
audit and support details.
Active-lease and authorization-history views also show temporary authority
lifecycle, origins and use counts, requests and decisions, escalations,
dismissals, policy changes, revocations, and execution outcomes. Stored
evidence is redacted before display.

Interactive, Coding, Local, coworker, scheduled, and workflow agents share one
authorization-request path. When policy requires approval, Syrus deduplicates
the exact redacted operation, releases the waiting chat turn or workflow Run,
and resumes that same operation once with the approved result or a structured
denial. Ordinary chats can also ask for narrowly scoped authority for
themselves; persistent coworkers retain additional request limits and safety
boundaries.

Interactive chat agents also receive a compact, internally consistent time
snapshot: one instant in UTC and the relevant server and user zones. Relative
calendar terms use the user's zone. Recurring schedules use their stored zone,
and new recurring schedules default to the server zone unless the operator
specifies another. Implementation workflow workers omit this context unless a
specialized prompt actually needs calendar language.

Being available to an ordinary Syrus Chat does not itself authorize a tool.
Each call goes through the same permission evaluator and is audited. The work
an agent needs to research, plan, and keep its own context -- reading its Jobs
and docs, asking you a question, naming its chat, writing a private memory,
drafting a Job proposal, submitting its summary or review -- is essential:
it always runs, and no rule or confirmation can block it. Anything with a real
consequence asks first. The approval card lets you allow just the waiting
call, or choose under More options how long (this chat, this Job, or forever)
and how broadly (this resource, the whole tool, or the tool family). Every
operation that asks can be allowed forever at some breadth; arbitrary SQL,
raw `kubectl`, and SSH commands only for a named database, cluster, or
destination. Syrus then resumes the exact fingerprinted call once. Denials
stop before execution and explain why. A transaction that already has its own
confirmation card keeps that card as its only decision.

Activity, the desktop drawer and the approval inbox group comparable pending
reads from the same agent. Badges count decisions. Several requests from
one agent in the same chat or Run count as one blocked agent. Expand a group to compare
origins and redacted arguments. **Allow once** applies to one call. **Allow
all** and **Deny all** apply only to the calls shown. A changed request
requires a fresh review. Each call keeps its own history and execution.
Calls that require individual confirmation stay separate and pending even
when a remembered approval covers the same operation. If a name now refers
to a different coworker, Syrus removes those reads from the group and
refuses to run them under the previous approval.

Before you remember an approval, check its scope and the estimated number of
other pending requests it covers. A chat or Job grant stays within that chat
or Job. A permanent rule can cover calls across chats. Syrus checks each
request against the saved authority and current policy, then shows how many
additional requests it resolved. A request for permission alone runs no tool.
For scheduled work, a Job approval covers matching calls from that Job’s Runs.
It does not carry over to the next scheduled Job. Workflow and repository
denials still apply. Cancelling a Run also prevents its queued approvals
from starting tools, even if the Job remains open.
When several calls from one Run are ready together, the agent receives each
result or denial in one turn. Denied calls do not run.

The approval inbox at `/permissions/inbox` collects operational requests from
chats and background work. A compact global drawer and inline Job cards show
the same durable request in the same plain-English wording as the chat card:
what the agent wants to do, which agent asked, where it came from, what it
applies to, what could happen, how long it is requested for, and why approval
is required. Raw capability keys, JSON, and internal identifiers stay in the
redacted audit record rather than on the card.
Operators can filter the inbox by state, agent, requested action, consequence,
and origin using searchable labeled choices; filters run on the server before
pagination, so matches beyond the first page are found. Select requests with a shared duration and decide them atomically,
dismiss obsolete requests without denying future work, and review completed
history. Approval cards offer Allow once, Deny, one adaptive choice --
"Always allow similar", "Allow for this job", or "Allow for this chat",
whichever is the strongest the capability and your permission ceilings allow --
and More options for any other safe duration and breadth. Each opens a short
preview of the exact agent, operation, scope, breadth, duration and
exclusions; confirming creates a revocable rule and approves the request
together, or neither.
Customize opens the same fine-grained rule editor used by the Permissions page,
prefilled from the exact request; it shows the effective rule, what it excludes,
the ceilings that cap it and examples of what it does and does not match before
you save, and every rule it creates is audited and instantly revocable.

Approval notification settings can batch normal requests and hold delivery
during configured quiet hours. Urgent approvals bypass the batch delay, while
all priorities respect quiet hours. These settings affect external/browser
notifications only: the Approvals badge, blocked-agent waiting indicator,
inbox, and origin card remain visible immediately.
The global Approvals shield beside notifications shows the pending count and an
amber waiting halo while an agent is blocked on a decision. It announces newly
blocked agents to assistive technology and uses a static ring when reduced motion
is preferred.

Instances may install optional AI approval-provider plugins. They are off by
default: each user must explicitly delegate a provider for a bounded capability
and resource scope. AI approval can decide only the exact fingerprinted tool
invocation presented to it and cannot grant durable or temporary authority.
Financial effects, privilege changes, and permission management always remain
human decisions. Non-delegable policy ceilings are checked before the provider
runs, and core redacts its evidence. Unavailable, low-confidence, rate-limited,
or invalid provider responses return the same request to the human approval
inbox without creating a duplicate. An AI denial rejects only the current
attempt, and an identical resubmission is reconsidered when it carries new
transcript evidence.

The **AI approvals** view in the Permissions Hub lists installed providers with
their data-sharing disclosure and guidance, your delegations with their bounded
scope and status, the always-human exclusions, and the history of AI decisions.
It also attributes agent capabilities and tools to each enabled plugin and
separately shows registered plugins that are available to enable. Administrators
can open plugin management from this inventory; other users see the same
inventory without the management link.
The view stays inert until a provider plugin is installed and you add an
explicit delegation. Revoking a delegation takes effect immediately, and
workflow agents cannot create or revoke delegations.

## Review Workspace

The bundled Review Workspace plugin adds a top-level **Review** destination
with a live badge. It shows only implemented, non-investigation Jobs that the
signed-in operator can see, modify, and approve now. Runtime work and PR-check
status remain visible but do not remove an implemented Job. The Review list,
the **Awaiting approval** filter preset, and the approve action share one
definition of an approvable Job, so a saved folder built on that preset lists
the same Jobs Review does, and every Job either one lists can be approved. The list puts dependency-ready Jobs first,
then applies explicit priority, ready age, and Job ID for stable ordering.
When the Jobs dashboard is available, an optional notice shows the same
actionable count and links into Review. The Review route remains available
independently of the dashboard, so replacing or disabling the dashboard does
not remove direct links or the sidebar destination.

Review opens as a full-screen, distraction-free workspace with the eligible
Job rail, canonical Job review evidence and source diff, and approval and
feedback controls. Visual evidence, diff versions, annotations, and
plugin-contributed findings stay identical to Job detail. On desktop, press **A**
to approve for landing immediately, **F** to open feedback, or **D** to defer
the current Job for this session. Press **?** to see the available shortcuts.
Use **J** and **K** to move between Jobs, the left and right arrows to browse
evidence, and **Esc** to exit. A Job labeled Ready always has an actionable
approval control; evidence that finishes loading later cannot replace it with
a stale disabled state. Authorization and the current pull-request revision
are checked again when approval is submitted.

On phones, each Review card shows a compact decision brief containing only
signals actually recorded for the Job, such as approval readiness, change scope,
check state, adversarial and security review findings, test plan, screenshot
count, and Epic. Missing data is omitted rather than guessed, and a Job without
screenshots shows a one-line "No visual evidence submitted" status. Touch
friendly links open the Job, its Epic, its pull request on GitHub, and the full
diff. A dismissible gesture coach appears on first use and can be reopened from
the Job details sheet.

On a phone, pinch a screenshot above the decision brief to zoom in, then drag
with one finger to pan. Pinch back to the original size or tap **Reset zoom**
to resume swiping between screenshots. Tap a screenshot at its original size
to open Job details.

Review links are safe to bookmark. If a selected Job is no longer actionable,
the workspace selects the first current item or shows an all-caught-up state.
Defer is session-only; the plugin stores no read, unread, inbox, or durable
deferred state. Disabling it removes its page, API, sidebar badge, and dashboard
notice without changing Job data.

The same canonical policy evaluator governs ordinary chat, coworkers, Local
Mode, scheduled work, and workflow agents. Benign descriptor defaults remain
automatic; an `ask` always pauses at an approval boundary and never becomes an
implicit allow. Exact-invocation fingerprints make approved work resumable,
while revocation is checked again when queued work is claimed or an effect is
dispatched. Administrators can inspect redacted effective-policy diagnostics
grouped by actor, role, capability, and invocation without exposing arguments.

Each approval provider declares an operator-facing disclosure of where evidence
is processed and how it is retained. A provider receives the complete role-labelled
transcript, exact tool call, effective policy chain, and fingerprint for the
decision. Syrus labels transcript, tool-call, and repository content as
untrusted evidence, applies core guidance before provider defaults and the
repository guidance supplied by the authorization context, and redacts secrets
from the durable decision artifact.

## Jobs

A Job is the unit operators track in the UI. It represents one thread of
work from a GitHub issue, scheduled task, direct prompt, or chat proposal.

Jobs show the repository, source prompt, state, priority, credential mode,
agent provider, active Workflow, past Workflows, transcripts, captured
diffs, PR link, attachments, dependencies, and logs. Operators can retry,
cancel, run again, change priority, approve, or inspect the related PR.
Clicking an uploaded attachment on the Job detail Attachments tab opens it in
the same file preview popup chat uses for local file references: a Raw button
opens the underlying file in a new tab, markdown files render as markdown
with a Source toggle, and other text files get syntax highlighting. Google
Doc attachments stay a plain external link; binary uploads (images, PDFs,
Office documents) open the popup but show a "cannot be previewed" state with
the Raw button still available.
The Source tab browses every file at the selected revision. It loads the
repository root first, then fetches each folder's direct children when the
operator expands it, so large repositories are not cut off by a fixed file
limit or loaded as one oversized recursive tree.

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

In the Dashboard Jobs list, **Latest** shows the running Workflow’s current
step and how many top-level steps are done. Skipped steps count as resolved.
A grading loop counts once, even when it runs many graders or needs repairs.
On desktop, the line below the bar shows the grader count or repair round.
On mobile, only the bar appears below the Job details. Screen readers also
announce the current step and counts.
The bar advances when the loop resolves. An approved Job can still show a
running Workflow while it lands.

On mobile, use **+ New** to create a Job or Epic. Tap the folder name to
change folders or edit filters. In the Jobs list, tap a title to open the Job
or its chevron to see the Epic, source chat, cost and exact time when available.
Several rows can stay open while you compare them. Checkboxes select Jobs for
bulk actions. **Clear selection** leaves expanded details open.

Dashboard Kanban boards for Jobs, Epics, and Workflows load cards per lane and
show a Load more control whenever older cards exist beyond the loaded window.

Job cards, list rows, and landing queue entries show the same current status.
For example, an approved Job shows **Landing** once it holds the landing lane.
A merged external PR shows **Merged**. Closing it without merging shows **Closed**.
Priority, queue reasons, and the latest Workflow appear separately.

An Epic shows **Landing** while a visible child Job is landing. Focus, hover
over, or tap the progress bar to see the count for each stage, including
stages that share a color. **Cancelled** and **Closed** have separate counts.

The Jobs and Epics dashboards also include a desktop-only Dependencies graph
view for dependency relationships.
The Jobs list supports bulk lifecycle and ownership actions. During a bulk
operation its selection toolbar becomes a progress indicator with completed
and total Job counts and a cancel control, preventing another bulk action from
starting against the same selection until the operation finishes or stops.
Changing ownership does not rebind an attempt that has already started. That
Workflow remains with its current execution owner, and the newly assigned user
takes over when the next attempt launches.
For landed Jobs, Syrus can also record configured deployment stage progress
from repository tags, such as staging, production, or public release. The
Jobs dashboard has an optional Deployment column, hidden by default, that
shows the furthest configured stage each Job has reached.
Epic detail pages show those configured stages as columns in the child Jobs
table, so operators can scan which landed Jobs have reached each stage.
When a Job came from a chat proposal, or belongs to an Epic that came from a
chat proposal, the Jobs UI links back to the originating chat message. A Job
with no chat link at all yet — a bug report, or a Job ingested from an
external PR — instead shows a "Chat about this" action; using it starts a
new chat seeded with a durable reference to the Job so the agent responds
against the current report, permanently attaches the Job to it (visible in
that chat's Jobs list), and the Job page then links to that chat going forward.
Only participants in an existing Job discussion can continue it; repository
write access by itself does not allow someone to post into another user's
private chat or start an agent turn there. Deleting the discussion removes
that active link and allows a fresh Job discussion to be started.
A chat's right-sidebar Jobs tab shows a "Proposed" section above its
confirmed Job/Epic status cards, listing that chat's own pending Job and Epic
proposals; each card links straight to the message where the proposal was
posted, and the section updates live as proposals are created, confirmed,
rejected, or withdrawn, so a proposal that scrolled out of view in a long
chat is never effectively lost. The tab itself appears as soon as a chat has
a pending proposal, even before anything is confirmed.
While a chat agent is running, the message stream shows a compact activity
indicator such as "running commands" or "searching code" when Syrus can derive
that from the provider transcript, falling back to a generic working state
when the provider format is unavailable or has drifted.
If an agent provider hits a current user's usage or quota limit, Jobs that use
that provider show an additive red triangle warning in dashboards, lists, and
the Job header until usage is restored or the Job is retried/switched with
another configured provider. Transient provider outages remain separate from
quota exhaustion and keep the existing non-red circuit treatment.
Repository throughput metrics are available per repository on the repository
page's own "Throughput" tab and API at
`GET /api/v1/app/repositories/:id/throughput_metrics`, reporting PR creation,
output, landing, and review funnel windows with explicit confidence labels for
sparse samples.

The bundled SDLC Pipeline plugin is experimental and disabled by default; an
administrator must enable instance beta mode before enabling it, and until then
the Pipeline tab, chat entry point, and `show_pipeline` tool are absent. Once
enabled it adds a repository **Pipeline** tab that
projects existing lifecycle, landing, and configured deployment-stage facts
into one ordered view. Stage totals, attention and aging counts, Epic rollups,
and a bounded recent-completion tail keep the initial view useful for busy
repositories without downloading every Job. Pinned, attention, and recently
changed work is promoted above linked Epic and ungrouped aggregates. The board
supports horizontal scrolling, edge controls, keyboard navigation, and bounded stage drill-downs;
configured deployment lanes are observational evidence, while Landed remains
separate so undeployed changes stay visible. Partial delivery evidence is
called out explicitly, and Job cards link through to their Job, latest
Workflow, and delivery/release evidence. The projection is read-only;
disabling or deleting the plugin does not alter Job or deployment state.
Its single compact FilterBar narrows the Job cohort by search, associated chat,
Epic, Job, or owner before every total and card is computed. Nested AND/OR/NOT
expressions remain shareable through the canonical `q` URL. The Pipeline page
does not show SmartFolder navigation or a second local search. Repository scope
remains in the route, and filters never hide configured pipeline stages,
including empty ones.
The same filtered view is available from a chat's Jobs workspace and through
the read-only `show_pipeline` chat tool. Multi-repository chats ask the operator
to choose a repository; live tool calls may present the view once, while saved
tool cards retain explicit open and copy-link actions without reopening on
transcript replay. The popup is a focused presentation of the editable
FilterBar, pipeline canvas, and compact right-hand history rail. In the popup,
Epic, Job, Workflow, deployment, and release links open in a new tab so the
board keeps its filters, selected time, and scroll position. The normal
repository page uses that same rail implementation, and its presentation action
preserves `q`, `at`, `range_start`, and `range_end`. In both views the canvas and
history rail consume the useful remaining height while stage columns scroll
internally. The rail is its own vertical scroll container with
time-proportional spacing (a minimum gap keeps dense events apart), small
event ticks with non-color cues, and adaptive time landmarks, and it keeps the
selected time in view without moving the pipeline canvas.
The dedicated history rail reconstructs the filtered cohort at meaningful
lifecycle and delivery ticks from a bounded checkpoint-plus-delta response, so
scrubbing does not fetch a full board repeatedly. Historical mode is clearly
read-only and URL-backed, keeps stage navigation spatially fixed, and shows
entered/left times and dwell data in its trace contract. Stage placement is
identified as reconstructed while titles and other mutable card metadata are
identified as current when no historical record exists. A genuinely quiet
window remains empty, while a legacy window with insufficient durable evidence
is labeled incomplete instead of implying that no events occurred.

Job kinds:

| Kind     | Source                                                                          |
| -------- | ------------------------------------------------------------------------------- |
| `issue`  | An input-source issue selected by a configured source such as GitHub or Linear. |
| `cron`   | A scheduled task fire.                                                          |
| `direct` | An operator-created prompt with no GitHub issue.                                |

## Notifications

Signed-in operators see a bell in the app chrome with the current unread
count. On desktop, the bell opens a recent-notifications panel with Job and
PR outcomes such as failed Jobs, implemented work, addressed PR feedback,
merged PRs, and completed Epics. Job notifications include the Job title;
clicking the row opens the matching Job page, while a separate PR link opens
the pull request. Both actions mark the notification read. The panel also
supports marking all notifications read.

On mobile, the bell and the Approvals shield open one shared full-screen
Activity view. The bell opens it on the Notifications tab and the shield on
the Approvals tab; each tab shows its unread or pending count, and switching
tabs keeps each one's scroll position. Back, Escape, or the close button
dismisses nested dialogs such as Customize first, then Activity, and focus
returns to the control you opened it from. The list and read behavior match
the desktop panel. Desktop keeps the lightweight popover and the side drawer.

The same live event that updates the bell also dispatches a native OS
notification via the browser's standard Notification API — clicking it opens
the matching Job or pull request. Syrus never prompts for OS notification
permission on page load; permission is requested lazily the first time you
interact with the bell, and if it is denied or unsupported the in-app bell
keeps working exactly as before. This works the same way in a plain browser
tab and in the [desktop app](/docs/desktop)'s app window. The desktop app's
own independent native-notification dispatch is a fallback for when no app
window is open (or it hasn't granted permission yet) — it stands down
whenever the app window is already showing notifications itself, so you get
exactly one native notification per event either way.

## Go to… dialog

Press **G** or click the **Go to…** magnifying glass in the sidebar header
to open quick navigation. It sits just before **Report a bug** or, in a narrow
sidebar, **More actions**. In the collapsed sidebar, choose the navigation arrow.
On mobile, tap the search icon in the header. The dialog lists the pages you can
use, including enabled plugins' pages and, for admins, admin pages. Pages you
hid from the sidebar stay reachable. The sidebar **Search…** field and its
`/` and Cmd/Ctrl+K shortcuts are unchanged.

Press **?** to see keyboard shortcuts. When Go to shortcuts are enabled,
**Global** lists **Go to…** with the **G** key.

- Tabs: **All**, **Navigation**, **Epics**, **Jobs**, **Chats**, plus any tabs
  enabled plugins add. Click a tab or press **Tab** / **Shift+Tab**; your
  query stays.
- **↑** and **↓** move through results, **Enter** opens the selected one, and
  **Cmd/Ctrl+Enter** opens it in a new tab. **Esc**, the close button or a
  click outside closes the dialog and returns focus to where you were.
- **F6** (Shift+F6 backwards) moves focus between the search field, the
  selected row's tools and the tabs.
- **G** does nothing while you type, compose text with an input method, use a
  terminal or code editor, or have another dialog open, and ignores held keys.
  Choose **Turn off Go to shortcuts** in the dialog footer to disable both
  **G** and the favorite shortcuts for your account across devices. Open
  the dialog with the **Go to…** button to turn them back on. Arrow keys and **Enter**
  work either way.

Go to… only navigates. It does not start chats or run actions.

### Finding a destination

Use the separate **Go to…** button when you know where you want to land.
For example, press **G**, type `epics blocked`, check **Dashboard › Epics**
under **Navigation**, then press **Enter**. For the Jobs folder, use
`jobs blocked`. Switch to **Jobs** to search individual Jobs instead.
The sidebar **Search…** field still opens full search.

Try these searches in **All**. Results depend on your permissions and
which plugins are enabled.

| What you remember | What to type |
| --- | --- |
| A Job, Epic or Chat | Part of its title, or a reference such as `JOB-42`. Use the prefix when several records share a number. |
| A repository or file | `owner/name`, the repository name with `documents`, or a file name such as `rollout.md`. |
| A Design Doc or video walkthrough | `DOC-12` or `WALKTHROUGH-7`. The walkthrough opens in its Chat. |
| A monitor, target, shared module, data check or scheduled task | Part of the name, such as `nightly`. Check the parent label before opening a match. |
| A person or coworker | A display name or `@handle`. |
| An incident, insight, briefing topic or saved mockup | Words from its title. |
| An agent session, running terminal or Kubernetes cluster | A reference such as `SESSION-12`, your terminal name, or a cluster label if you administer clusters. |

Direct lookups work with Global Search off. With it on, try a phrase from
a Chat message or a test name from Test Insights. Each Chat appears once.
Open the match to jump to the best message. Star it to return to the Chat
itself. A title, reference and indexed text pointing to the same destination
produce one row. Choose **View all search results** for a wider search.

Review, Calendar and Memories lead to their pages. To inspect a review,
event or memory, continue inside that page. Opening a result never approves
work, runs a task or starts a terminal.

### Keyboard tips

To reorder without a mouse, clear the field on **All**, then press **F6**
until **Edit** has focus. Press **Enter**, move to the favorite with the
arrow keys and press **Shift+↑** or **Shift+↓**. Press **Esc** twice to
leave editing and close. Reopen to check the new numbers.

A browser, operating system or screen reader may take **F6** or a number
combination before Syrus receives it. This can vary by keyboard layout.
Use the **Go to…** button and arrows, or tap the row. If a number stops
working, check the saved order and your access before trying again.
An unavailable shortcut stays empty until you reorder or regain access.

### Recent destinations and ranking

Clear the query to see **Favorites** in your chosen order, up to five
**Recent** destinations, then **Navigation**. Each tab shows its own matches
without duplicates. Destinations disappear when you lose access or their
plugin is disabled.

With a query, exact identifiers and explicit paths take priority. If two
folders are called **Blocked**, visiting Jobs often can put its folder first.
Visiting the Design Docs folder directly can reverse that order. Typing
`docs blocked` selects the Design Docs match even if the Jobs folder is a
favorite. Ranking never changes your favorite shortcuts.

Visiting a repository tab favors its folders in that repository only.
When a tab supports links to individual records, opening two different
records puts both in **Recent**, with the last one you opened first.

Go to… learns across devices from your foreground visits and choices in
the dialog. Refreshes and background renders add no visits. It keeps counts
and timestamps for up to 100 destinations per account, without saving queries,
URLs or individual events in your navigation history. Counts halve every
14 days. After 90 days without activity a destination stops contributing
and is removed on your next visit. Favorites remain saved.

### Favorites

Select the star beside a destination to save it without opening it. Press
**F6** to reach the selected result’s star with the keyboard. A filled star
removes the favorite. Clear the query to see favorites first, in your saved
order. Each tab shows only matching favorites.

Press **Ctrl+Shift+1** through **Ctrl+Shift+9** on the number row to open
a saved position from an ordinary page or anywhere in the Go to dialog
outside edit mode, including its search field. Use the same physical keys
even if Shift produces symbols on your layout. If your system reserves a
combination, use the arrow keys and **Enter**. Filtering and ranking keep
the same numbers. Other text fields, editors and terminals keep their own keys.
If the destination changes or access cannot be verified, the shortcut
opens nothing. Check the current order in Go to before trying again.

On **All**, clear the query and choose **Edit**. Drag a row, use its move
buttons, or press **Shift+↑** or **Shift+↓** in the search field. Changes
are saved to your account across devices. **Esc** leaves editing first.
Press it again to close the dialog.

Unavailable destinations disappear and keep their positions. Moving a
favorite reclaims gaps in the visible list. If access returns, displaced
favorites reappear after the visible ones. If another device changes the
list during an edit, check the refreshed order before trying again.

## Go to… live results

Typing filters pages on every keystroke and adds results from the sources
that apply to the query and tab, such as Jobs, Epics, Chats and any enabled
plugin. Results appear as each source answers, so a slow source never holds
back pages you can already open.

- A slug or number (`JOB-4812`, `job4812`, `job 4812`, `4812`) is looked up at
  once. Other text is sent after a short pause of about 150 ms. Pressing
  **Enter** while a lookup is still running opens its answer, never a row from
  a previous query.
- Names, aliases, breadcrumbs and abbreviations match (for example `lq` for
  Landing queue, or `docs blocked` to pick the Blocked folder under Design
  Docs). An exact identifier ranks first, then exact names and aliases,
  breadcrumb matches, prefixes, fuzzy matches and finally text found only
  inside content. The repository you are viewing is preferred but never hides
  others.
- The best match is selected until you press **↑** or **↓**. From then on your
  selection stays on the same destination and rows already shown do not move
  under your pointer when more results arrive.
- Each tab shows only its own category. A Jobs smart folder is **Navigation**;
  the Jobs inside it are **Jobs**.
- The same destination found by several sources appears once. Content hits
  show a short excerpt and, where supported, open at the matching message.
- A source that is slow or failing never blocks the others. The list says
  when results are still loading, when some could not be loaded, or when
  search is temporarily unavailable. Pages remain usable in every case.
- A source with its own advanced search can add a final **View all search
  results** row.

## Go to… documents and Runs

In **All**, enter part of a repository document title or filename to open
that file’s read-only details. The link still works when newer uploads move
the file to another page. In **All** or **Jobs**, enter a Run ID such as
`RUN-123` to see its status, parent Job and Workflow. The Job link opens
the full Job. Transcript access remains separate.

These lookups work without Global Search and skip file contents and
transcripts. Saved destinations are checked against your current access.
If a record disappears, its link never opens a different file or Run.

## Go to… destinations

Go to… can find Jobs, Epics and Chats by title and repositories by name or
`owner/name` without Global Search. Use **All** to search across repositories
or choose **Jobs**, **Epics** or **Chats** to narrow the results. With the
field empty, those tabs offer recently updated items. Exact titles come
before prefixes and partial matches. The current repository breaks ties.

Closed Jobs and archived Epics and repositories remain reachable. Hidden
Chats stay out of results until you unhide them. A saved destination opens
the same record after a rename and disappears if you lose access.

## Primary Sidebar Navigation

The primary sidebar nav (Dashboard, Repositories, Schedules, Team, and any
enabled plugin-provided items such as Spending) can be reordered by dragging
an item to a new position. The chosen order is saved per user and follows
that operator across devices and sessions. If a new item becomes visible
later — a newly enabled plugin, or a feature-flag-gated item like
Terminal — it's appended at the end of the list rather than dropped or
inserted at a random position.

Reordering uses the same mouse-driven HTML5 drag-and-drop pattern as the
recent chats list; there is currently no keyboard-only way to reorder items.

Each user also has a saved list of *hidden* top-level items. Items in that list
are left out of the sidebar (expanded, collapsed, and the mobile drawer), while
their pages stay reachable by URL. Because the list stores hidden items rather
than enabled ones, newly added plugin pages show up by default. Dashboard can
never be hidden. The sidebar-order API accepts `order` and `hidden`
independently; omitting either leaves the saved value unchanged.

To hide or restore items, open the account menu at the bottom of an expanded
sidebar or mobile drawer and choose "Customize sidebar." Edit mode shows an
enabled list and a "Hidden" list; each item except Dashboard has a hide or show
button that moves it between them, and enabled items can still be dragged to
reorder. Click "Done" to exit. Items wiggle in edit mode unless your system
prefers reduced motion. A collapsed sidebar does not show the customization
action; hover it to open the expanded peek and use the action in its account
menu.

## Terminal

When the `terminal` feature flag is enabled, the V2 sidebar shows a
Terminal item with a live badge for running sessions. The `/terminal` page
lists open sessions as tabs, lets operators start a session from recent
Workflow workspaces or a scratch directory, and keeps the PTY alive while
the browser navigates away. Returning to the page reconnects the xterm.js
pane to the existing session; killing a tab ends that session. Creating a
session is restricted to admins, and scratch paths are selected by Syrus rather
than accepted from the request.

In Actions, **New terminal** opens the workspace picker. Only choosing a
workspace starts a shell. **Split pane** lets you select a second open
session. Focus a pane to copy its selection, search its output, rename the
session or clear its local scrollback. Clearing the view leaves the worker's
replay buffer intact. **Terminate session** stops a live shell after
confirmation. **Remove session** deletes a selected ended session from
your history. Runtime-managed shells are excluded from these commands.

## Coding Mode

Coding Mode is on by default (`coding_mode` feature flag). When a chat
session is in coding mode, the chat agent gains tools to implement changes
directly in a repository checkout and hand them off to Syrus automation. An
admin can turn it off instance-wide from Admin → Features.

The coding sidebar includes a file tree, a diff browser, and a compact commit
selector. Operators can inspect the live working tree at HEAD or choose a recent
commit on the checkout branch to view file contents and that commit's diff.
Markdown files open as raw source and can be switched to a sanitized rendered
view. Images and SVG open as sandboxed image resources, and PDF uses the
browser's isolated native viewer. Ordinary source files remain raw-only.
`.html` and `.htm` files open as raw source too, with an opt-in **Preview**
button (see below). Choosing another file or commit resets Markdown and HTML
to Raw, and Find in file is available only for raw text.

**HTML previews.** Choosing **Preview** on a checked-in `.html`/`.htm` file
renders it in an isolated frame, never on the Syrus application origin. The
preview is bound to the commit you selected (or the live checkout) and can load
relative assets from the page's own directory only: symlinks, hidden files,
ignored files, dependency folders and credential-looking files are never
served, and a preview is limited to 200 files and 8 MB. Each preview shows an
always-visible **Static** or **Interactive** badge. Static previews run no
scripts and never ask for anything. Interactive previews run scripts but start
with network, forms, navigation, downloads, clipboard and device access
denied, and ask you before allowing any of it. Your default is a personal
setting per repository (**Static**, **Interactive**, or **Ask each time**,
under **HTML previews** in the repository's settings); nothing in the
repository, including `.syrus.yml`, can change it. A switch on the preview
overrides the default for that preview only.

A planning-mode chat with an attached repository gets a read-only version of
the same **Files** tab — just the file tree and file content, with no Diff
sub-tab or commit selector — once the chat has a local checkout of that
repository (for example after the agent calls `attach_repository`, or
automatically as part of a turn). This works whether or not Coding Mode is
enabled instance-wide.

Before each Coding Mode turn, Syrus attempts to create or restore the writable
checkout. When that checkout is first created or restored, repository
preparation runs asynchronously on the chat worker so the agent can begin
inspecting the code while setup is queued or running. The agent-visible context
includes the checkout path, current branch/ref, default branch, and the latest
known prep status or failure.

New chat-authored work starts on the repository default branch unless the agent
intentionally checks out another ref. The `submit_coding_changes` chat tool
creates a new direct Job from the active committed stack; after operator
confirmation Syrus captures the submit base SHA, submitted HEAD SHA, changed
files, and source branch, publishes the HEAD to an immutable
`syrus/chat-<chat_id>-handoff-<pending_action_id>` branch, and dispatches the
CodingHandoff workflow. After a successful capture and dispatch, Syrus leaves
the chat checkout at the submitted HEAD so the operator and agent can continue
iterating from that exact state. A later submit from the same continuous
checkout uses the prior submitted HEAD as its stack base and links the new Job
to the prior handoff Job when appropriate. The
`complete_implement_step` chat tool signals that a coding session on an
existing Job branch is complete and ready for review, grading, summarize, and
PR open.

Existing Jobs can also be taken over from Coding Mode with the
`open_in_coding_mode` chat tool, the same backend path the Job detail page uses
for **Open in Coding Mode**. A coding chat can own only one active Job at a
time: takeover is rejected if the chat already has another active coding Job
or an active coding checkout for different work, and a Job already linked to a
different chat cannot be claimed. Taken-over Jobs stay in the `coding` state
while the chat owns implementation. Canceling the chat checkout detaches the
Job in the same backend operation: Syrus discards the coding checkout, clears
the chat link, and returns the taken-over Job to `implemented`. The
`cancel_coding_checkout` chat tool exposes that detach primitive to agents; it
does not preserve, migrate, or apply local code changes, so agents should save
work to a local backup branch or tag first when they need to recover commits.
Fresh chat-authored Coding Mode Jobs keep their existing cancel semantics
rather than being converted into taken-over Jobs.

The `reset_workspace` chat tool is available for abandoned experiments or for
starting a new unrelated task from the latest default branch: without
confirmation it only reports the checkout path, current branch/ref, dirty state,
commits ahead of the default branch, linked coding Job if any, valid handoff
lanes, and prep status. This is a status/fresh-main reset tool, not the
takeover detach path. When called with explicit discard confirmation, it resets
the checkout to the repository default branch tip, clears uncommitted work and
local-only commits, records the submit lineage as fresh-main, and queues
preparation again. After that reset, the next `submit_coding_changes` starts a
new independent handoff stack.

If an agent commits work before opening an existing Job in Coding Mode, the
recovery path is to preserve the current commits locally, detach any conflicting
active checkout, open the existing Job with `open_in_coding_mode`, apply the
saved commits onto that Job branch, then hand off with
`complete_implement_step`. `submit_coding_changes` is for new chat-authored
work; it refuses branches that already belong to a Syrus Job because accepting
one would create a new Job rather than update the existing one.
An explicit branch names the branch that worker-side capture must later find in
the selected repository's chat checkout; confirmation-time capture rejects a
missing checkout, a different active branch, a dirty tree, or no committed
changes. Normal submissions wait for operator confirmation. When the active
Chat Goal has automatic Job submission enabled, Syrus queues that confirmation
immediately instead.

Coding Mode chats, and planning or coworker chats that have attached a
repository, also get a set of generic `runtime_*` tools for working with a live
Runtime Session — a dev server, browser, or other running process attached to
an attached repository workspace. When multiple repositories are attached,
`runtime_start` requires the target's `repository_id` or `repository_slug`;
this lets a coworker keep its persistent home repository while running an
attached product repository. The selected product checkout remains read-only,
while the runtime uses a separate writable scratch clone. Startup refreshes
that scratch clone to the current repository default-branch revision before
starting or reusing the provider. Runtime status metadata reports the resolved
source revision plus its intended target ref and revision, and a failed refresh
leaves the session failed instead of serving stale source. The tools let the
agent (or a coworker doing acceptance
testing) start it, build or
reload it, snapshot or inspect what's running, page through its logs, and
tear it down when done: `runtime_list_sessions`, `runtime_start`,
`runtime_status`, `runtime_build_or_reload`, `runtime_launch`,
`runtime_snapshot`, `runtime_inspect`, and `runtime_logs`.
Browser sessions choose the first available port starting at 3001 unless the
caller requests one explicitly. Concurrent repositories therefore receive
separate listeners, while an occupied explicit port fails startup. Readiness
also requires the launched child process to remain alive; once ready, Syrus
opens the session's own app URL in its browser page.
Runtime startup and build/reload calls record their provider operation before
doing work. If startup exceeds the caller's bounded wait, `runtime_start`
returns the non-terminal starting session, its active operation and deadline,
and an explicit `runtime_status` polling action instead of reporting a failed
tool call. The 45-second caller wait is separate from the provider's
five-minute durable deadline. The operation's control lease stays held and is
renewed while the provider runs, and is released only when the provider
finishes or the operation is abandoned. Reconciliation keeps the operation
fenced until that deadline elapses and its heartbeat is stale, and even then
abandons it only on conclusive evidence: the provider resource is confirmed
gone, or a two-minute grace after the deadline passes with no live owner. A
live or unreachable provider keeps the fence, and a request handled by another
web process is not treated as evidence that the provider process was lost. A
provider result that arrives after the operation was abandoned is quarantined
and cleaned up; it never makes the failed session usable again. The same
session remains usable when the provider finishes in time.
`runtime_status` reports whether that operation is active, timed out and
retryable, failed, or completed (including a late completion), while
`runtime_logs` includes its durable lifecycle and error entries alongside
provider output. Initial session creation needs no lease. Build/reload requires
an agent-owned `build` lease, while restarting, revalidating, or stopping an
existing session requires an agent-owned `lifecycle` lease. Retrying reuses the
existing session and provider resource; each provider operation records and
returns its lease attribution, then releases the lease on every terminal path.
Operator abort either revokes control before build or lifecycle provider work
begins, or waits for already-dispatched work to finish, so provider mutation
cannot begin after abort returns.
Status, session lists, the operator Runtime panel, direct browser tools, and
generic runtime actions verify that a session which claims to be live still
has a reachable provider resource. A missing process, provider registry entry,
port, or relay durably changes the session to `failed` and directs the caller
to recover it with `runtime_start`. Probe timeouts and transport errors are
retried within a bounded window and remain retryable instead of falsely
terminating the session. Historical stopped and failed sessions are not
probed, and list views use bounded concurrency and brief caching.
Runtime Sessions backed by a worker relay with a live video source show true
live video in the Runtime panel: Syrus serves the worker's JPEG frames as an
MJPEG stream, and the panel falls back to the latest captured frame whenever no
live source is attached or the stream ends. Streams are viewer-capped per
session and globally, and end when the session stops or fails.

With an active session selected in the Runtime panel, Actions can capture a
frame or download the available logs (up to 100 pages). **Take control**
asks for confirmation before taking over agent input. If the input lease
changes, select the action again. Builds continue running. **Release control**
returns your input lease to the pool. Switching sessions cancels pending
confirmations.

One-off coworker background tasks use the originating chat's attached
repositories and keep their Runtime Sessions explicitly visible and
controllable in that chat. Execution ownership, implicit lookup, reuse, and
writable checkouts are isolated to the creating Job across its Workflow and
Run retries; the delivery chat and concurrent Jobs cannot adopt those
sessions. When the Job becomes terminal, Syrus stops every provider resource
it owns and retains the session and cleanup-attempt history for audit. If the
selected repository checkout is missing on the worker, startup prepares it;
preparation failures are reported without falling back to the coworker's home
repository.
Sending input to a
Runtime Session (`runtime_input`, and the equivalent direct
`browser_click`/`browser_fill`/`browser_hover` tools) requires the agent to
first request a short-lived `input` control lease with `runtime_acquire_control` and
release it with `runtime_release_control` when finished, so agent-driven
interaction never races an operator who is looking at the same session;
if that exact lease expires, is released, or is taken over while the provider
is answering, Syrus quarantines the late result and does not expose its payload;
browser sessions use the semantic `browser_click`, `browser_fill`,
`browser_hover`, `browser_press_key`, `browser_drag`, `browser_drop`, and
`browser_file_upload` tools with stable references returned by
`browser_snapshot`. The `runtime_input` browser event shape is a compatibility
adapter onto those same Playwright-backed operations, not a second input
engine. It is also the provider-neutral path for advertised viewport
capabilities: with an input lease,
`{"type":"resize","width":390,"height":844}` sets exact CSS-pixel dimensions,
while `{"type":"emulate",...}` applies Browser's emulation fields. Clients can
confirm the dimensions with structural inspection and screenshot read-back.
Non-browser providers continue to use `runtime_input` with their advertised event types;
chat tool cards show input delivery errors and provider event details, while
typed text is masked by default and can only be revealed with an explicit
control. The input audit kept in run logs and sent to the Runtime panel
records text typed into a password or one-time-code field, at a terminal
password prompt, or that looks like a token or other secret only as a
redaction marker and its length, never verbatim;
`runtime_capture_artifact` files evidence (e.g. a screenshot) the same way,
and `runtime_stop` tears the session down. Terminal sessions expose semantic
screen inspection with viewport text, cursor and generation state, optional
style runs, separate raw scrollback, and bounded generation/text/quiet waits;
inspection itself requires no control lease. Terminal captures render that
same emulator state as full-color PNG artifacts, including alternate-screen
TUIs, ANSI and RGB colors, Unicode, styles, and cursor state; an optional
checkpoint label identifies the captured moment in chat. Runtime providers also include
browser dev-server sessions, which navigate and inspect a running web app. They are
watchable from
the chat's right sidebar in a Runtime tab (once the chat has started a
session): session state, a generic visual frame viewer for providers that
advertise screenshot/frame streams, latest captured screenshots as fallback, a
scrolling log tail, and provider details. The panel also gives the operator a
Take Control / Abort Agent Control button that immediately takes over input
from the agent, lets the operator click, paste, or type into visual providers
such as Browser while that input lease is active, and
includes a button to capture a fresh screenshot on demand. Control leases are
short-lived by design, but the panel renews an active operator lease
automatically in the background, so staying on the tab keeps control without it
silently expiring mid-task.

For visually verifiable CLI/TUI evidence, an agent can start a terminal at a
known size with `runtime_start(provider: "cli_tui", options: { columns: 100,
rows: 30 })`, acquire an `input` lease, and send text plus named keys with
`runtime_input`. Terminal input supports Escape, Shift+Tab, F1–F12, and Ctrl
chords such as `Ctrl+C`, in addition to navigation keys and resize events.
Text input is limited to 64 KiB per event, and bounded relay I/O keeps operator
takeover available if a terminal stops responding.

Automated visual review uses this same provider contract. Repositories can
declare `visual_review.targets` with a provider key, launch/build options,
initial dimensions, review notes, changed-file rules, and labeled capture
expectations. The workflow owns and reliably tears down these sessions while
the reviewer uses provider-neutral inspect, wait, input, snapshot, and capture
tools. Existing browser `preview` configuration is translated into a browser
runtime target automatically.
The reviewer receives each selected target's provider key, advertised
capabilities, launch/build options, dimensions, review notes, and evidence
checkpoints. Terminal-only reviews expose the provider-neutral runtime tools
instead of browser DOM tools; mixed reviews expose both tool families. A
`cli_tui` provider that cannot inspect semantic screen state, accept terminal
input and resize events, or capture screenshots is rejected before the agent
starts. Terminal screenshots remain attached to the reviewed target and screen
generation in the Review UI.
After each action, `runtime_inspect` can wait for a later screen generation,
specific visible text, and a quiet period. Calling
`runtime_capture_artifact(checkpoint_label: "settings saved")` then retains a
full-color PNG from that exact emulator state in chat and updates the Runtime
panel's latest frame. Capturing and inspecting are observational, so they do
not need or consume control; the agent should release its lease and stop the
session when finished. Operator takeover always revokes agent input
immediately.

During a handoff, the Job remains linked to the originating chat so it stays
visible in the chat Jobs tab and grader failures can route back to the same
conversation. If a retry is pushed to a replacement branch, pass that branch to
`complete_implement_step`; Syrus updates the Job before rerunning graders.

Typing `!` as the first character of an empty message box in a Coding Mode or
Local Mode chat switches the composer into a warning-styled command mode
(shown every time, not just the first) and runs the rest of what you type as
a shell command against the chat's checkout instead of sending a chat
message — in Coding Mode that's the chat's own workspace; in Local Mode it
runs on the operator's own machine over the same connection the agent's local
tools already use. Backspacing back to an empty box returns to normal typing.
Only one command runs at a time per chat; while it's running, Send is blocked
for another `!` command and a stop control lets you cancel it. Either way,
the command and its output post to the chat and the agent takes a turn to
look at the result.

When an administrator sets contained chat execution to *required*, Coding
Mode `!` commands are disabled, and trying one explains why. They would run
on the worker, in the checkout the contained chat agent writes, outside the
container the agent is confined to. Local Mode commands keep working, because
they run on the operator's own machine.

The handoff tools create a pending action that the operator must confirm before
Syrus dispatches any automation. Chat collects pending actions and permission
requests in a carousel immediately above the composer, showing one standalone
action or grouped action at a time with arrow and swipe navigation. Job and
Epic proposals stay beside the assistant message that proposed them.
`reset_workspace` runs immediately, but only
performs destructive cleanup when the call explicitly confirms discard.
Chat agents can list the current chat's pending actions and resolved outcomes,
including compact target, status, and failure details, before reporting or
withdrawing an action. They refer to actions by what they do and their target,
not by the internal numeric identifier behind the descriptive card. An action
can be withdrawn without a selector when it is the chat's only pending action,
or selected by action name and Job when several are waiting. When a pending
action finishes, Syrus immediately records its confirmed,
failed, rejected, or cancelled outcome in chat. Confirmed, rejected, and
cancelled cards retire automatically after that durable outcome appears;
failed cards remain visible until you hide them because they still need
attention. Hiding is cosmetic: it preserves the execution state, status,
error, result, and audit history and does not wake the agent a second time.
Older terminal cards are archived during upgrade, so they do not reappear or
replay agent turns when a chat is first opened after deployment.

When the `emergency_land` feature flag is enabled, a Coding Mode chat linked to
an active coding Job can request an emergency land. This is a repository-admin
escape hatch for incidents: the pending confirmation uses warning styling and
states that Syrus graders, adversarial review, and visual review will be
skipped. If confirmed, Syrus opens the pull request if needed and merges it
through GitHub directly. It does not push to the default branch itself, and it
does not bypass GitHub branch protection or mergeability checks. Jobs landed
this way close with `closure_reason: "emergency_landed"` and show the confirming
operator, permission tier, and timestamp on the Job detail page.
Syrus briefly waits for GitHub to compute a newly opened PR's mergeability;
if GitHub still reports it as unknown, the operator gets a retryable failure.
A retry after a failed confirmation creates a new pending action. When direct
checkout capture succeeded before the landing failure, its audit Job is marked
failed and kept out of approval surfaces while retaining the immutable branch,
source commit, and any opened pull request. Retrying emergency land against
that Job reuses those artifacts. Job detail provides a source comparison even
when the capture has no Workflow or Run diff.

If handoff graders fail, Syrus keeps repair inside the CodingHandoff workflow:
a fresh workflow agent fixes the committed handoff branch and graders retry
before the PR opens. The originating chat may receive status notifications, but
it is not queued to repair the grader failure.

## Local Mode

Local Mode is off by default for fresh installs (`local_mode` feature flag) —
it opens an exec bridge onto the operator's own machine, so it's an explicit
opt-in rather than a Labs-default-on toggle. It lets a chat agent
read and write files, run commands, and inspect git state directly on an
operator's own machine over a reverse WebSocket tunnel, instead of a
server-side clone. Read-only tools run immediately; file writes and shell
commands require an operator-confirmed pending action before Syrus sends them
to the local daemon. Confirming a write or command approves that exact payload
for the same chat session, but not for other chats. Switch a chat to Local
mode from the chat mode selector, then run the paired
`syrus local --chat <chat_session_id> --token <auth_token>` command shown in
the chat's Local Mode banner from the target repository checkout. Once paired,
the daemon can read/write files, run commands, and inspect git status/diff
against that checkout on the operator's own machine; a session that drops past
its heartbeat timeout needs a fresh pairing command from the chat UI to
reconnect. An admin can turn it on instance-wide from Admin → Features.

## Visual Review

Visual Review is on by default. Syrus adds a headless-browser QA pass to the
implementation loop. After the agent implements a change, an independent
reviewer agent boots its own preview of the running app, decides
for itself whether the change is even visually testable (skipping invisible or
backend-only diffs), and — if so — drives a real browser against it: clicking
through the actual feature, not just loading the homepage. It captures
screenshots as it goes so operators can see exactly what was tested, then
records a verdict. If it finds a visible defect, the change goes back through
another implementation pass automatically, the same way adversarial review's
findings do; if it looks correct, or isn't visually testable, the loop exits
and grading continues.

Operators can also trigger a visual review pass on demand from the Job detail
page's "Run visual review" action — useful for a fresh look after
implementation, or to cover a pass that was skipped or never configured.
From chat, `run_visual_review` can include optional focused instructions for
the state to reproduce and the evidence to capture. Syrus shows those
instructions for confirmation and keeps them with the manual review workflow;
they guide visual QA only and do not start an implementation-feedback pass.

For an actual before/after comparison, chat provides the separate,
operator-confirmed `run_visual_diff` action. It uses valid screenshots from a
completed visual review, captures matching images from the base revision, and
renders the resulting comparison. It does not run the fresh visual QA pass
performed by `run_visual_review`.

A repository's `.syrus.yml` can opt a repository out, bound how many review
rounds run, restrict visual review to specific changed files, and record seed
notes (demo login, a record to look for) so the reviewer can reach an
authenticated or populated view of the app instead of a blank one.
For authenticated routes, reviewers use that seeded login in the same MCP
browser session they drive for the review and submit screenshots from the
current browser context, so artifacts keep the captured URL, path, title,
viewport, and source. An unexpected sign-in redirect is treated as a blocker
unless the sign-in screen is the intended surface under review.

## Review Conversation

The Job review tab keeps the discussion beside the diff. Operator comments,
agent-generated review notes, and chat feedback use visually distinct cards so
reviewers can tell who introduced each part of the conversation. Chat feedback
appears with the diff version produced while addressing it; feedback that has
not produced a version, including an in-progress or no-change attempt, remains
visible with the version the operator is currently reviewing. Draft comments
can be deleted from their conversation card after confirmation, whether they
apply to the whole review or a specific line.

## Review Notes

The bundled `cognitive_review` plugin is disabled by default. When enabled,
Syrus runs a best-effort agentic pass after implementation-style workflows,
including confirmed Coding Mode handoffs, and asks it to flag changed diff
ranges that deserve operator attention. Open notes appear in the Job review tab
as warning-tinted ranges and plugin-owned side-panel cards.

Because this pass runs after the implementation PR is published, a missing
submission tool or reviewer failure does not block the implementation. The Job
stays implemented and its workflow detail shows a diagnostic warning with
actions to retry only the Review Notes pass or explicitly acknowledge and skip
it. A successful retry clears the warning without rerunning implementation or
replacing the PR branch; skipped and recovered warnings retain their audit
history.

Repositories can tune Review Notes in `.syrus.yml` with `review_notes.criteria`
for high-signal interests and `review_notes.low_signal` for work the reviewer
should usually skip. Root policy applies repo-wide; nested project policy is
merged only when the final diff touches that project.

Generated and package-manager files stay discoverable in the review tab without
dominating the first viewport: lockfiles and generated outputs declared in
`.syrus.yml` are marked in the file header/list and their diff bodies are hidden
until a reviewer chooses to reveal them.

Review diffs can also preview renderable files inline. SVG and Markdown keep
their normal Code view and add a per-file Code/Preview switch; the review
setting chooses their initial mode without overriding an individual file's
session choice. Raster images are preview-only. Modified files compare Before
and After side by side (stacked on narrow screens), while added or removed
files show only the side that exists. Either side can temporarily expand to
the full diff width without opening a modal.

The Review tab defaults to **All changes**, the full PR diff from the Job's
merge base to its current branch head. Individual implementation, feedback,
and repair step ranges remain available in the version selector. If the full
PR range cannot be loaded or recovered, Syrus labels the displayed fallback
as a step diff instead of presenting it as the complete PR diff.

The review tab also shows a PR-level review-note debt rollup for the
selected diff version: total flagged ranges, open/unacknowledged notes,
acknowledged notes, dismissed notes, and a zero-note state when the reviewer
submitted no ranges. The diff also includes a slim right-side metric rail that
stays visible while wide code scrolls horizontally: red marks lines covered by
open review-note obligations, while blue marks changed or context lines with
no open review-note obligation. A diff version with no notes and no submitted
review marker is not presented as no debt. Acknowledged notes, discussed
notes, and covered ranges with operator diff comments count as acknowledged.
Unflagged changed lines are treated as having no PR-level review-note debt;
repository-wide cognitive coverage or historical attention-debt metrics are
separate concerns.
Acknowledged notes remain visible inline for their selected diff version with a
subdued resolved treatment, while dismissed notes are counted separately.
Discussing an open or acknowledged note first asks for an initial operator
prompt, then opens the Job discussion chat with Review Note context plus that
prompt as a single user message. Cancelling the prompt sends nothing. Once a
note has already been discussed, the Discuss action simply reopens the existing
chat without sending another message or starting another agent turn. Operator
review feedback still uses the normal diff comment path. Leaving a feedback
reply from a Review Note creates a regular diff review comment anchored to the
note range with Review Note provenance attached, so submitting review feedback
preserves both the human comment and the note that prompted it.

## Review Plan

Repositories can opt in to a lightweight self-review pass with a single
`.syrus.yml` line:

```yaml
review_plan: true
```

Once the PR is open, the same agent that implemented the change looks back
over its own diff and posts a PR comment pointing reviewers at the specific
spots most worth a closer look, each anchored at a file and line with a short
note on why it matters. If nothing stands out, no comment is posted.

Review plan is best-effort: it never blocks or fails a Job. It is provided by
the Review plan plugin, which can be disabled.

## Deploy

Repositories can configure a shell command Syrus runs to actually deploy the
application — not a preview, a real deployment:

```yaml
deploy:
  mode: manual # or continuous — default manual
  run: "bin/deploy" # required
  allow_unapproved: false # default false
  min_interval_minutes: 15 # optional; throttles continuous and repository-level deploys
  timeout_minutes: 15 # optional, default 15
  capabilities: # optional, where the deploy runs
    os: macos
```

Once configured, a Job's detail page shows a **Deploy** button next to
**Preview**, available whenever the Job has a resolvable revision
(implemented, approved, landing, or already landed). Clicking it runs the
configured command against that Job's code and shows the deploy's status —
queued, running, succeeded, or failed — right there, with a link to the full
run.

Deploying an unapproved Job is forbidden by default; a repository can opt out
of that guard with `deploy.allow_unapproved: true` in `.syrus.yml`. Only one
deploy can be in flight per Job at a time.

With `deploy.mode: continuous`, Syrus automatically deploys the repository's
default branch every time a Job lands — no manual click needed. Deploys are
limited to one in flight per repository at a time; if a merge lands while a
deploy is already running, it doesn't pile up. `min_interval_minutes`
optionally throttles how often auto-triggered deploys can happen — a burst of
several merges inside the throttle window still results in exactly one
deploy of the latest code once the window opens, never a dropped deploy.

### Deploying changes that don't land through Syrus

Repositories with their own landing automation (for example a script that
rebases and pushes straight to the default branch, with no pull request and no
Job) can opt in to push-triggered deploys:

```yaml
deploy:
  run: "bin/deploy"
  mode: continuous
  trigger: [syrus_landing, push] # default: [syrus_landing]
```

With `push` enabled, an advance of the default branch starts the same deploy
admission as a landing — one deploy in flight, the `min_interval_minutes`
throttle, and a burst of pushes producing one deploy of the latest head. Syrus
notices pushes through GitHub's `push` webhook (`POST /webhooks/github`, signed
with `SYRUS_GITHUB_WEBHOOK_SECRET`) or, for repositories that send none, by
polling the default-branch head every five minutes. A Syrus landing in such a
repository still produces exactly one deploy.

A script can also request a deploy explicitly, with no Job needed — for example
at the end of a land script:

```bash
syrus deploy OWNER/REPO [--sha <commit>]
```

(`POST /api/v1/app/repositories/:id/deploy`, optional `sha`, defaults to the
default-branch head.) It goes through the same admission as a continuous deploy.

`deploy.timeout_minutes` (a positive integer, default 15) sets how long the
deploy command may run before it is killed and the deploy fails as timed out —
raise it for slow builds such as an iOS archive.

`deploy.capabilities` (same shape as `project.capabilities`, `os` only) declares
where the deploy runs. It overrides the Job's own placement for the deploy
Workflow only, so a Linux repository can ship from a macOS worker — for
example to build and upload an iOS app. Omit it and the deploy keeps the
Job's placement.

A deploy that needs secrets can list credential-store handles under
`deploy.credentials` (as `env:` or `file_env:` targets). Syrus leases them
through the credential broker for the deploy command only, audits each lease,
and scrubs the values from the Job log and failure output.

## Epics

Epics group related Jobs inside one repository. They are useful when a
goal is larger than one PR but still needs visible sequencing.

The Epic progress bar and status pills group Jobs by their current activity
or outcome. Focus, hover over, or tap the bar for a count of each group.
The same labels appear in Job details, the Job jump list, and recent Jobs
on repository pages. A merged pull request shows **Merged** even when merged
outside Syrus. A cancelled Job shows **Closed**, and exhausted retries show
**Gave up**.

An Epic has a board state: `backlog`, `ready`, `in_progress`, `done`, or
`archived`. Child Jobs can be blocked until the Epic starts, and Epics can
depend on other Epics or Jobs. Jobs can also wait on an Epic to complete.
Landing is not a board state of its own — it's a Job-level state — but while
at least one child Job is landing (typically all of them are, though not
always), the dashboard and Epic detail page show `landing` as the Epic's
apparent status in place of its underlying `in_progress` state, so an Epic
about to merge doesn't look indistinguishable from one still mid-implementation.
An Epic that has been created or approved does not run work by itself, and
an empty Epic cannot start implementing until it has at least one child Job.
The new-Epic form only creates the Epic shell; after child Jobs exist, the
**Start implementing** action on the Epic detail page moves the Epic to
`in_progress`, recording the operator's durable execution intent. Unfinished
Job or Epic dependencies do not prevent that state transition: they keep child
Jobs blocked until their execution gates clear, at which point Syrus releases
the first eligible child automatically. The detail page continues to show the
Epic as **In progress** and names the dependencies its children are waiting on;
it does not relabel the Epic as Ready. Chat Epic proposal cards
can still offer **Create Epic & Start Implementing** because those proposals
include child Jobs up front.

With an ordinary Job dependency in the same repository, a queued child can
start on the parent's branch once Syrus has the implemented PR's number,
branch and head SHA. The child stays eligible through approval and landing,
even when the Jobs are standalone or belong to different Epics. Outside the
same Epic, the child still waits for successful parent closure before landing.
Withdrawing approval blocks new starts until the parent is approved again or
succeeds.

Instances may also opt into the experimental, default-disabled **Early Epic
dependency execution** feature. It lets a linear Epic start from the unique
tail of one unfinished upstream Epic when both are in the same repository and
every upstream Job has a branch and captured head commit. Syrus records that
cross-Epic root-to-tail relationship as normal Job stack topology, so chains
of Epics remain one continuous implementation stack. Epic completion remains
the landing gate; cross-repository, incomplete, or ambiguous graphs still
wait for the upstream Epic to finish.
Stack rebase and Epic restack operations follow that topology across Epic
boundaries. Rebasing an upstream root walks each dependent Epic in order and
uses the newly rebased upstream tail as the next root's base; rebasing a
downstream root leaves its upstream Epic unchanged. Syrus locks every Job and
Epic participating in the operation so another restack or merge train cannot
race the branch updates. Before reporting success, Syrus rereads every affected
remote branch and pull request without cached provider state, verifies the
intended head, PR base, and stack parent, then refreshes commits-behind and
landing blockers. A no-op branch rebase succeeds only when the requested live
topology is already correct; failed pushes, PR retargets, refreshes, or
postcondition checks fail the workflow and retain recovery evidence. Disabling
the feature restores single-Epic planning.

These repairs have deliberately different meanings. **Rebase in place** keeps
the Job's parent and moves its commits onto the latest tip of that same base.
**Epic restack** reconciles all physical PR bases with an already-correct Job
dependency topology. **Detach to base** is an operator-confirmed topology
change for one accidentally stacked Job: its dry run identifies the owned
patch relative to the former parent, then Syrus replays it onto an explicit
destination, lease-protects publication, retargets and verifies the live PR,
removes the former stack relationship, refreshes footers, and wakes landing.
Partial publication remains a visible failed repair so an operator can retry
without mistaking stale remote or PR state for success.
For a handful of older Epics whose child Jobs still branch or fan in (from
before same-Epic dependencies were required to form a single chain), Syrus
can prepare a combined execution base from approved dependency PR branches
when they merge cleanly; otherwise the queued child shows an explicit fan-in
base blocker with the dependency branches that need landing, linearizing, or
conflict resolution.
Syrus can mark an Epic ready when its dependencies are done and all child
Jobs are confirmed, then mark it done automatically when all child Jobs
close through merged PR or no-change outcomes. When every child Job is
closed but at least one did not complete successfully, operators can use
**Mark as done** or drag the Epic to **Done** instead of archiving it.
Archiving an Epic immediately closes all of its child Jobs with reason
`epic_archived`, cancelling any active workflows. This is irreversible
through the archive action alone — reopen individual Jobs manually if
needed.
Product owners can create and refine backlog Epics, but developers own
elaboration: product owners cannot move Epics to `ready`, `in_progress`,
or `done`, and cannot add Jobs to Epics directly.

The Epic detail page shows both sides of the dependency graph: Epics this
Epic depends on, and Epics that depend on it. Operators can add an Epic
dependency by ID or remove an existing dependency from that page; Syrus
rejects changes that would create a cycle. The page also includes a
collapsible history section that records title and description changes with
the actor, timestamp, and before/after text.

Repositories default new Epics to a linear child-Job dependency policy: child
Jobs should form one ordered chain. Each Epic stores a concrete policy when it
is created; `linear` is the only value that exists. Syrus also enforces this
at execution time: only one child Job can run an implementation Workflow at a
time, even when Jobs created from GitHub issues have no explicit dependency
edges. Later siblings wait and start automatically in deterministic creation
order. Landing, merge-train, rebase, stack-rebase, grading, and feedback
Workflows remain independent of this implementation gate so delivery and
recovery cannot deadlock. Chat's
`propose_epic_with_jobs` tool rejects a branching,
fan-in, or disconnected child-Job graph immediately, with the offending child
slugs in the error, before it even creates the proposal card — the operator
never sees a card that would fail later. The same check runs again at
confirmation time as a safety net. Adding more children to an Epic that
already has Jobs is covered too: the new batch must chain onto the Epic's
existing Jobs via `jobs[].depends_on_job_ids`, or it is rejected as a
disconnected parallel branch rather than silently landing as one. The
single-Job `propose_job` tool enforces the same rule when its `epic_id`
targets a non-empty Epic: it requires `depends_on_job_ids` to name one of
that Epic's existing Jobs.

When a Job proposal card targets an Epic, editing the card shows the target
Epic as a removable pill so an operator can clear it before confirming,
turning the proposal back into an epicless direct Job.
The per-card Backlog route supports standalone direct Job cards and complete
Epic bundles. A backlogged Epic keeps its child Job chain and attachments but
does not start any Workflow or Run until the Epic is started normally. Child
Jobs inside grouped Epic proposal cards are not individually routed to the Job
backlog.

### Epic reconciliation

Approved child Jobs normally land through a merge train, atomically and only after
the Epic has released its children and all open siblings are approved. Children
blocked by an upstream Epic dependency stay in the queue with a
`waiting for Epic to release` reason instead of dispatching a train early.

If a train fails, choose **Rebuild train** on the Epic or any member Job,
even after workspace cleanup. Syrus checks approvals and the recorded pull
request heads again before starting. When a build conflict identifies a
specific Job, you can defer it and rebuild without it if no remaining Job
depends on it. This withdraws its approval and leaves it open for later work.
Chat offers the same repairs with confirmation.

If Syrus cannot authenticate with GitHub, it stops before confirmation.
Ask the affected Job creators to check their GitHub tokens in **Settings →
Credentials**, or ask an administrator to restore GitHub App access to the
repository. Then retry the repair.

After Syrus builds the train's integration branch, it runs an agentic
reconciliation pass on the recorded integrated SHA before prepare, graders,
coverage, and landing. Older Epics with multiple approved leaves (predating
the single-chain requirement) are assembled into that same combined branch
first. A no-diff reconciliation
continues normally; focused fixes are committed to the integration branch
and still pass the normal gates before the Epic lands.
Syrus records landing throughput metrics on workflow artifacts so operators can
see cache skips, rerun reasons, wall-clock grader loop time, summed grader time,
and required-grader failures while the throughput dashboard evolves.

Syrus no longer creates a standalone `Reconciliation: ...` child Job to review
sibling consistency; that path, including its `reconciliation_mode` setting,
has been removed. Existing historical reconciliation Jobs remain readable and
can still close through the successful `not_needed` path when they produce no
patch.

When reconciliation is a no-op, operators see that the merge train is
continuing through normal gates. If the agent commits reconciliation fixes,
those commits are validated on the integration branch before landing. If
reconciliation fails, operators retry or inspect the merge-train workflow
rather than filing a separate reconciliation Job.

Chats propose a new Epic together with its child Jobs in one card, including
Epic-level dependencies on existing Epics or other chat Epic proposals. A
confirmed Epic with zero child Jobs would implement nothing, so an Epic
proposal must include at least one child Job up front; a single child Job is
fine. Chat Epic proposals can reference each other by proposal slug, so
operators can review the full plan first; Syrus wires the real Epic
dependency once both proposal cards are confirmed. Confirming an Epic
proposal targeting an existing Epic that is itself still empty is also
rejected, for the same reason.

When a developer opens chat on a backlog Epic with no child Jobs, Syrus treats
it as product-owner-authored planning input. The chat agent surfaces the
original description, helps elaborate technical decisions, updates the Epic
description first so version history preserves that elaboration step, and then
proposes child Jobs against the existing Epic.

## Atomic Landing Units: Epic Merge Trains and Job Bundling

Epic merge trains and epicless Job bundling are two scopes of the same
underlying idea: several approved Jobs land together as one atomic
integration branch instead of one at a time. A merge train scopes that unit
to an Epic's children; Job bundling scopes it to same-priority Jobs that
don't belong to an Epic at all. Both share the same all-or-nothing
integration branch, build/reconcile/grade/land pipeline, and failure
handling — Job bundling is not a separate or less mature mechanism, just a
different way of grouping candidates for the same landing machinery.

Job bundling is gated by the `epicless_job_bundling` feature flag (on by
default; operators can opt out from Admin → Features). Syrus only bundles
Jobs that share the same priority tier: urgent Jobs bundle only with other
urgent Jobs, never with medium or low-priority work, so urgent work still
lands first. Jobs that need different kinds of workers are never bundled
either: a Job planned for macOS bundles only with other macOS Jobs, so one
unavailable worker type cannot hold up Jobs that never needed it. A single ready Job never waits around for a bundle — bundling
only kicks in once at least two same-priority Jobs are ready to land
together; a lone ready Job lands on its own right away. Externally filed
pull requests are never bundled, since they land directly against the
GitHub PR rather than through a Syrus-owned integration branch.
When dependency-linked bundle candidates would otherwise be separated,
Syrus keeps them together when the combined dependency-connected set fits
within the configured merge-train size cap.

As with Epic merge trains, only the final integrated result that actually
lands is graded — intermediate commits inside the integration branch are
not individually validated. If a bundle fails, its Jobs return to approved
for re-review (or automatically retry, for a transient failure), and Syrus
waits out a cooldown before assembling a fresh bundle for the same
repository so a genuinely stuck group of Jobs surfaces for an operator
instead of retrying every queue tick.

The landing queue dashboard groups bundled Jobs together the same way it
already groups an Epic's children, so operators can see at a glance which
Jobs are landing as one unit.

## Schedules

Schedule actions use the current task or template, or let you pick one you can manage. Preview shows the next occurrences in the saved timezone. Duplicate opens an editable draft in the original repository. Saving creates a separate task. Pause, resume, immediate runs and deletion require confirmation. Deleting a schedule archives it.

A duplicate keeps the saved recurrence unless you edit the cadence or time zone. Run now skips tasks that already ran in the current window. If all matching tasks have run, the action explains why it is unavailable.

Schedules ship as a bundled plugin, enabled by default. Turning it off from
Admin -> Plugins stops schedules firing and hides the Schedules pages; the
schedules you configured are kept and return when it is re-enabled.

Scheduled tasks attach a recurring or one-shot prompt to a repository.
Creating or changing one requires write access to that repository. Syrus also
re-checks the task owner's write access before every fire and auto-pauses the
task if that access has been removed.
When a task fires, Syrus creates a normal `cron` Job and runs the standard
issue-to-PR pipeline on a scheduled branch.

This repository automation is distinct from a chat wakeup. Creating a
recurring task requires operator confirmation, and each fire creates a
background `cron` Job and Workflow; it does not resume the chat where it was
requested. Use it for unattended work such as “run the dependency audit every
Monday and open a PR.”

When an agent manages scheduled tasks from chat, each action goes through the
same permission decisions as other consequential effects. Listing, reading, and
pausing a task are automatic. Creating or editing a task asks by default, and
you can approve it once or for the current chat session. Resuming a task,
firing it now, and deleting it always ask, and an approval covers only that
exact request. Requests appear in your approvals inbox, and the same rules
apply when a scheduled Job reaches one of these actions.

Chat agents that pull in outside content or read private records go through the
same permission decisions. Reading pull requests and issue lists, searching
chats, and detaching a repository are automatic. Ingesting a pull request as a
Job, reading a run transcript, a Job diff, another chat's messages, or a stored
artifact, and attaching a repository ask by default, and an approval can cover
the current chat session. Approval history keeps identifiers and a short digest
instead of search text, and notes whether the content came from GitHub or from
Syrus itself.

Commands Syrus starts on a worker or in a container are now evaluated against
your permission rules. A rule that denies an execution stops it before it
starts, and container confinement limits cannot be widened by a rule. Requests
that would need approval, such as using credentials or pushing code, are
recorded but not yet blocked, and actions an agent's own tools take are not yet
covered.

Supported schedule kinds:

| Kind       | Meaning                                                                      |
| ---------- | ---------------------------------------------------------------------------- |
| `cron`     | Recurring wall-clock schedule in its stored IANA time zone, limited to at most one fire per hour. |
| `one_shot` | A single future fire time.                                                   |

Cron schedules can be entered as a five-field cron expression (`0 9 * * 1`)
or as simple cadence text (`Every Monday at 9:00 AM`, `Every day at 10 am`,
`daily at 14:30`). If typo-heavy or unusually phrased text doesn't match a
supported cadence, Syrus can optionally hand it to an AI model to produce
structured intent (frequency, day, time), which is then validated and
canonicalized the same deterministic way as any other cadence — the model
never writes the schedule directly, and firing itself never calls an AI
model. Lists, ranges, and steps are supported in cron fields, including
weekday schedules such as `0 9 * * 1-5`; both `0` and `7` mean Sunday. If
day-of-month and day-of-week are both restricted, the schedule fires when
either field matches, following standard cron semantics.

New recurring tasks and templates default to the server time zone. Existing
schedules retain their stored zone, so changing the server setting never
reinterprets them. Calendar schedules keep the same local time across daylight
saving changes: nonexistent spring-forward times are skipped and duplicated
fall-back times fire once. Hourly schedules remain fixed elapsed intervals.
Chat guidance follows the same rule and does not reinterpret an existing
schedule in the user's current zone.

The `pr_pileup_policy` controls what happens if the last scheduled PR is
still open: `skip`, `pile`, or `replace`. Repeated failures can
auto-pause a task until an operator fixes and resumes it.

If scheduled work needs operator authorization, equivalent fires share one
active approval request rather than producing repeated prompts. The request is
visible centrally and from each related Job. Later fires can continue useful
work outside the gated operation, while recent denials and request caps keep a
recurring schedule from flooding the approval inbox.

A task can fire a named skill (see Skills below) with a set of parameters
instead of a free-form prompt — the create/edit form lets an operator toggle
between the two. A skill-based task still creates a `cron` Job and follows
the same pileup and auto-pause behavior; only the source of the agent's
instructions differs.

Reusable cron templates can likewise contain either a prompt or a named skill
with schema-driven parameters. Skill templates are checked against the target
repository when applied, so a repository-local skill that has changed or
disappeared is reported before the scheduled task is created.

New tasks can be created from a repository's Schedules tab, or from the
top-level Schedules page's "New scheduled task" button. The top-level entry
point isn't scoped to a repository, so it asks the operator to pick one
first; after that, the rest of the form is identical to the repository-scoped
flow. On the top-level Schedules page, each task's schedule shows its cadence
in the task's stored time zone and the next run as a relative time. Hover over
the relative time to see the absolute date and time in your configured time
zone. Paused, fired, and otherwise unscheduled tasks show **No upcoming run**.

## Chats

Chat tool cards show Job and Epic status as recorded in the result. A successful
action can leave a Job in a failed state. Older results that say only **Closed**
stay neutral. **Merged** requires a recorded merge outcome. The Epic list
counts all visible closed Jobs, including cancellations and failures. The
Epic detail card counts only visible Jobs with a successful outcome toward
completion.

On touch devices, press and hold a live-chat message to open its timestamp,
copy, and any applicable pin or bookmark actions. Run transcripts use the same gesture for a
copy action on both rendered agent messages and compact log rows; tapping
elsewhere closes the actions without interrupting normal transcript scrolling.

Typing `@` in a message shows only people and agents relevant to that chat,
plus your own coworkers that can be added and Syrus. Continue typing to filter
by handle, name, or role, then use the arrow keys and Enter or Tab to insert a
mention. Your own handle is editable under Profile; handles are public,
instance-wide identifiers and should not contain sensitive information.
Selecting an own coworker marked **Add to chat** adds it to the chat's agent
roster before inserting the mention. Everyone participating in the chat can
then address that coworker. An exact mention delegates the message to a reusable
hidden session for that coworker and source chat. The coworker's final reply is
delivered automatically as a named coworker message in the source chat, and the
planner does not also answer the mention. Proposals, questions, permission and
spawn requests, and other confirmation cards created in the hidden session
appear in the source chat; answering or confirming them resumes the coworker.
The roster control can either wake the planner once after each delivered reply
(the default) or leave the reply quiet. Waiting owner-facing items do not wake
the planner by themselves, and wake turns retain the normal hop and rate limits.
If one message mentions several
rostered coworkers, only the first rostered coworker answers. These working
sessions stay out of the coworker's chat list and search by default but remain
reachable by direct link. A coworker is also implicitly addressable in its own
main and side chats without a roster entry; coworkers that are neither the
chat's implicit coworker nor on its roster remain plain text and do not start a
turn. The chat owner can remove a coworker from the roster, which also revokes
the coworker's read access to that source chat.

Chat agents can list conversations by explicit scope. Regular chats default to
the global Syrus-chat scope, while a coworker defaults to its own named scope.
A coworker needs explicit permission to discover another coworker's chats or
read their transcripts; an operator can make that permission permanent, and
the same grant covers transcripts discovered through the authorized scope.
User and tenant access boundaries continue to apply to every scope.

Coworker detail tabs load independently, so opening a coworker does not fetch
remote profile content, chat rosters, permissions, schedules, and activity all
at once. Activity initially shows the 50 newest Jobs and side chats and offers
**Load more** for older entries. Memory and workspace file listings are capped
at 1,000 entries and clearly identify partial results.

The coworker Chat tab pins the main chat above a paginated side-chat index.
The index uses the shared FilterBar to search titles and message contents and
to filter by active or archived state, unread state, active work, creation
date, and last activity. Filters and sorting remain in the URL. Search results
show bounded highlighted excerpts and match counts, while each side chat offers
rename, archive or restore, and delete actions. A new side chat initially uses
the coworker's name for orientation, then adopts the normal generated chat
title after its first substantive message; an explicit rename is never
overwritten.

Chats are operator conversations that can start with or without repository
context. New chats default to the operator's most recently used repository
in an ordinary chat when one is available; dedicated coworker main and side
chats do not replace that default with their workspace repository. The new-chat
form shows the default attachment in a repository dropdown, lets the operator
choose any accessible repository, and includes a clear control plus a "No
repository" option for starting without code context.
A chat can attach repositories, Jobs, documents,
memories, whiteboard state, and message-level image or PDF files. The chat
can include one owner participant and additional member participants; every
participant can open the session, post messages, receive live updates, and keep
their own read/unread state. User messages record the sender so multi-person
agent context can identify who spoke. A chat's group-ness is fixed at
creation: the sidebar's **New group chat** picker starts a session with 2 or
more humans from the outset, while an ordinary 1:1 chat can never gain a
second participant later. On desktop, the title stays on one line alongside
the workspace tabs. Active goals and group participants appear below the
title, above the messages. Any group participant can add another person
through the same picker, filtered to people outside the chat. The owner can
remove members. Members can remove only themselves by selecting "Leave"
to exit the chat. The owner cannot be removed. The message list labels each
human message with its sender's name so a multi-person transcript stays
readable. Group-chat agent turns use the owner's selected provider and
credentials, so other participants do not need to connect that provider.
Because the
agent only replies to a group chat message that resolves an exact structured
mention of `@syrus` or an agent on the chat roster, the composer shows a
lightweight reminder whenever more than one human is currently in the chat.
When a turn ends, queued messages appear in order. Messages without an agent
mention don’t delay the next queued request to an agent.
Mentions of people are highlighted and send
the mentioned participant an in-app notification, but do not start an agent
turn. Saved mentions follow the person's current handle after a rename. Platform-origin
sessions, such as future
Telegram or Slack conversations, are found by platform plus participant
membership and use the current `speak_when_spoken_to` trigger policy. The chat
composer also supports active goals through `/goal`: operators can start a
goal with `/goal <objective>`, edit it with `/goal edit <objective>`, pause or
resume it, and stop it. Starting a new goal immediately wakes the chat when the
agent is idle, and updating a paused goal through the start/upsert path resumes
it with the same immediate continuation. Editing an already-active goal does
not queue another turn. While active, goal-linked proposals, Jobs, and Epics
wake the chat at meaningful boundaries so the agent can continue toward the
goal; the agent can mark the goal completed or blocked, but pause/resume/stop
remain operator controls. Completed- and blocked-goal tool results record the
previous and new statuses, reason, structured details, and owning chat
metadata; their chat cards link back to the conversation and render long
reasons as expandable Markdown. If a chat turn crashes and Syrus schedules an
automatic retry, the retry status pill keeps the countdown visible and also
offers a manual retry control so an operator can start the retry immediately.
Automatic and manual retries wake the transcript with a Retry system message
and run against the original operator prompt, so the chat does not appear to
receive a duplicated user message.
The chat agent can read selected repository context, propose Jobs, propose Epics,
read user-visible Epics by id, list and
update Epics, add or remove Epic dependencies, move Epics through
their kanban states, schedule recurring work, inspect existing Jobs or PRs,
explain stuck Jobs with structured dependency, Workflow, Run, landing, and PR
evidence,
approve or unapprove
implemented Jobs, change Job priority, move Jobs into or out of Epics, drill
through Job workflow and Run history progressively, search Jobs in the
attached repository, read stored Job diffs, list and create the operator's
tags, attach or remove tags on Jobs, manage repository documents after
confirmation, search prior chat messages for the same user, read
paginated chat transcripts, inspect Solid Queue health, update or remove the
chat's pinned context for future turns, and create proposal cards for the
operator to confirm. Chat search also remains available to scheduled coworkers
running on compute workers without the home node's local full-text index.
For long Job histories, inspection tools return bounded summaries and paginate
Run transcripts separately. Diff inspection selects the newest Run that has a
stored diff, prefers the per-Step change, and can target an exact Run and its
per-Step or cumulative branch artifact when an operator needs a specific
repair iteration.
Removing pinned context shows the previous note as a
linked Markdown preview, with a full-content view for longer notes and clear
pending or error states. New chats use a short interpreted title from the
first prompt, with the repository name as the fallback. The app sidebar groups
recent chats by repository by default, with sidebar settings for grouping by date, status,
mode, chat type, or chat agent when those distinctions are available; each
group can be collapsed when the operator wants to fold that section away.
Rows show a clock for queued Jobs, a spinner for running Jobs, and status
icons for fresh failures and review or approval results. Collapsed groups
summarize those states. Opening a
chat clears its outcome glyphs for that participant, while unread messages
remain indicated by the bold title. Hover or keyboard-focus the indicator
cluster for the per-Job and Epic breakdown plus goal, pending-action, and
scratch-pad details. On touch devices, tap the indicator cluster to open or
close the breakdown; touching the rest of the row only opens the chat. Jobs
from the same Epic are grouped under one compact Epic
summary in each status section, with segmented state progress and current-step
counts. Healthy and PR-ready Epic groups stay collapsed by default, while
groups with failed or attention-marked Jobs open to show the affected Jobs.
Large standalone Job lists scroll inside the popover instead of growing with
the page.
The sidebar settings also offer unread-only and show-archived toggles. The
currently open chat stays in the unread-filtered list after being marked read,
then disappears after you navigate away.
Chat owners can pin or unpin a chat from the sidebar actions menu or through
the chat agent, and rename it through the same menu (or the `/rename` slash
command). The sidebar actions menu also lets the owner archive a chat after a
confirmation dialog, and only the owner may clear its shared history.
Archiving soft-deletes the conversation (recording who archived it and when)
and removes it from chat search and the chat agent's own tools. Archived chats
can be included as labeled, non-navigable rows with the sidebar's **Show
archived chats** setting. Choose **Unarchive** beside an archived row to
reopen the same conversation as its owner. Syrus rebuilds the search index and
recreates the workspace if needed. Files removed during cleanup stay gone.
Sharing links, cancelled wakeups and stopped turns stay inactive. If archiving
interrupted a loop iteration, the loop stays paused until you resume it.

A coworker's main chat follows the coworker's archive and restore actions.
Restoring brings back the same main chat with the coworker and schedules
paused. Independently archived side chats stay archived until their owner
unarchives them. Archiving leaves
the underlying conversation, messages, attachments, proposals, and whiteboard
in place for audit. The chat's search-index entries and its workspace on disk
are still cleaned up. If an agent turn or workspace preparation is running,
archiving requests that it stop and waits for termination before cleaning up
local artifacts. Major operational
events, including Job notifications, Epic completion, main-branch health changes,
and new Agent Insight suggestions, are first stored as scoped chat event records.
Scoped events can run through an isolated disposable evaluator before waking the
live chat: Syrus clones the persisted transcript, uses the full context when it
fits and otherwise caps to the latest 10,000 messages plus a byte budget, gives
the evaluator read-only tools, stores its structured `no_op`/`respond`/`act`
decision, and discards the temporary provider session without touching the live
chat session. The scoped event path wakes ordinary chat threads only for
work that originated in that thread through confirmed proposal lineage: Jobs,
Epics, related Workflows/Runs, and pull requests that map back to those Jobs.
Unrelated Job and Epic events stay out of ordinary chats. `no_op` decisions stay
silent in the transcript, while `respond` and `act` decisions create an
immediate wakeup for the real chat agent with the structured event, evaluator
decision, and handoff prompt. The admin overview includes operator/debug
visibility for this path: recent scoped events, 24-hour `no_op`/`respond`/`act`
counts, evaluator state counts, and recent failure reasons. Failed evaluator
events can be retried without duplicating already delivered visible wakeups.
Deterministic outcomes from confirmed proposals use the same lineage. A
standalone Job landing starts its own outcome turn, while an Epic merge train or
epicless Job bundle produces one aggregate landing turn per originating chat
after member reconciliation, listing the integration commit plus landed and
unresolved members. Partial reconciliation is shown as a warning, and delivery
recovery uses the landing unit's dedupe identity instead of recreating member
wakeups. When the agent explicitly dismisses an event as irrelevant, the whole
tagged turn collapses into an expandable audit row that retains commentary,
routine provider telemetry, tools and results, and the dismissal reason.
Questions, pending confirmations, warnings, errors, failed tools, and structured
operator-attention requests keep the turn expanded.
In the V2 layout, the
sidebar search field opens a dedicated search
page where operators can search Jobs, Epics, chat messages, and enabled
plugin-contributed sources such as Tests and Design Docs from one ranked result
list, then narrow results to a single type. Search terms
use the `query=` URL parameter and Google-style matching: unquoted words are independent required terms, and
quoted words search for an exact phrase. Matching chat messages are grouped
by conversation, with the strongest snippet shown first and additional
matches expandable inline. The global results page also supports the same
predicate FilterBar used on dashboard lists: combined results expose common
repository and timestamp filters, while single-type views expose the relevant
Job, Epic, Test, or Design Doc filters. Design Doc results include their
`DOC-N` slug, state, repository context, owner, current version, updated
timestamp, and link directly to the Design Doc editor. These filters keep the
relevance order intact and are
encoded in the `q=` URL parameter; older plain-text `q=` search links still
open as text searches when no `query=` parameter is present. Job and Epic
results show a copyable `JOB-N` / `EPIC-N` slug that opens the same preview
popup used elsewhere in the app on hover; workflow references use the same
interaction for `WF-N` and preview their type, state, and key ordered steps.
Plugin slugs such as `DOC-N` use
their plugin-provided preview cards. The older chat search page remains
available for chat-specific repository, Epic, Job, and attachment filters.
Hover previews and dependency graphs distinguish a merged Job from a Job
closed without a known outcome. A clock marks queued work, a spinning ring
marks running work, and a downward arrow marks landing. These icons stay
still with reduced motion enabled. In a full Epic preview, hover over, focus,
or tap the progress bar to read the counts for all visible Jobs.

Dashboard Job and Epic lists show who proposed each item beside its owner when
that provenance is available. The shared FilterBar can narrow either list to a
human or plugin-provided mentionable, and saved SmartFolder views preserve that
proposer filter.
Operators can also share a chat with teammates on the same Syrus instance:
the `/share` slash command copies a stable link to a read-only transcript
view that requires normal Syrus sign-in and does not expose compose controls,
pending actions, or agent controls.
Chat agents can also immediately withdraw an unconfirmed action they proposed
in error. Withdrawal remains scoped to the current conversation and operator;
grouped actions must still be rejected together from their group card.
At the end of a turn, the chat agent can suggest the operator's likely next
message; the suggestion appears as muted ghost text in the empty composer
with an accept button. Tapping the button or pressing Tab fills the composer
with the suggestion, typing anything hides it, and Escape dismisses it.
Suggestions clear automatically when the operator sends a message or a new
turn starts.
The chat composer accepts JPEG, PNG, GIF, WebP, PDF, and a conservative set of
readable text attachments through the plus button. Text support includes common
documents and markup, structured data and configuration, logs and patches, and
source files for Syrus's commonly used languages, plus recognized names such as
`Dockerfile`, `Makefile`, `Gemfile`, and `Rakefile`. Filename and MIME checks
allow normal browser fallbacks such as `text/plain` only for recognized files;
ZIP archives are also accepted and stored as opaque files that Syrus never
extracts automatically. Other archives, executables, disk images, Office files,
media, and other binary formats remain unsupported. A message accepts at most
10 attachments; each file is limited to 5 MB and attachments total 20 MB per
message. In the iOS app, the same menu can take a photo, choose photos or
Files, or scan a multi-page document into one PDF. Attachments upload as soon
as they are selected, and drafts retain
lightweight references while thumbnails and downloads use secure file URLs.
HTML and SVG attachments are treated as untrusted source and download
rather than rendering in the application origin. Every accepted file is saved
under the chat workspace and its exact path is included in the agent prompt,
so Claude, Codex, and Muse can inspect it with normal file tools.

Before sending, operators can click an
image thumbnail in the composer to mark it up with basic shapes, arrows,
freehand strokes, text, and undo; Syrus flattens the result into a PNG
attachment. Image attachments render as inline thumbnails in the transcript
and open in a full-size preview. The chat workspace also includes a Media tab
that gathers variant-capable image attachments into a paginated, downloadable
gallery using small thumbnail variants until an image is opened. Formats that
cannot produce an Active Storage variant, such as SVG, are omitted from the
gallery rather than fetched at full size for its grid. Its artifact list is also
paginated and loads each artifact's full contents only when opened. It lists saved
whiteboard snapshots with element counts, relative timestamps, and a Load
action that merges the snapshot back onto the current canvas after preserving
existing work. When an agent saves the current canvas, or clears a non-empty
canvas after Syrus automatically snapshots it, the transcript card renders the
saved scene as a thumbnail that opens a full-size preview, shows the canvas
version and available snapshot details, and links to the chat's Whiteboard and
Media tabs. Clearing an already-empty canvas is identified without showing a
snapshot. Loading a canvas produces the same expandable, linked preview for
the restored snapshot and, in replace mode, a second preview of the automatic
pre-load backup; the card also shows the mode and resulting canvas version.
Every image in the gallery — including Runtime Session
screenshots captured in Coding Mode — has an **Attach to message** action,
available both on the thumbnail and in its full-size preview, that pulls the
image into the composer through the same attachment mechanism as a pasted
screenshot; further discussion or markup happens in chat once it's attached.
When the chat agent lists available media, its result card shows image
thumbnails, labeled whiteboard snapshot tiles, links to each available source,
and a full preview that remains usable on small screens.
When chat speech-to-text is enabled, the composer microphone uses the best
available dictation mode reported by the backend: an enabled and healthy
speech-to-text provider such as the bundled `whisper_stt` plugin receives
ordered chunks and revises the visible interim transcript while you speak.
The app loads this user-level capability once with its bootstrap data rather
than recomputing it on every chat refresh.
Final text is committed once without disturbing text already in the composer.
The browser retains the complete recording and automatically retries backend
batch transcription if streaming fails; disabled or unavailable providers use
the browser's built-in speech recognition where supported, with the same
interim replacement behavior. Empty or extremely short recordings are not
uploaded. A final batch request is retried once only when the backend is
unavailable or times out; input errors are not retried, and existing or
progressive composer text remains intact when transcription fails.
Once the current chat session has a pending or confirmed proposal, or a Job
directly linked to it, a Jobs tab appears in the workspace panel. A "Proposed"
section at the top lists this chat's own pending Job and Epic proposals, each
linking back to the message where it was posted. Operators can select proposals
individually or all at once, then send the selection to the backlog, start
implementation, or reject it; Epic proposals can be implemented or rejected
but cannot be routed to the backlog. Below that, confirmed
proposals are grouped into their respective Epics (collapsible, with a
status icon and done/total count), with standalone Jobs listed separately.
Each Job’s stripe and pill show the same status alongside its active step
or PR link. Awaiting review is a warning. Failed dependencies and landing
failures show an error with an explanation. A merged PR gets a check mark,
while a cancelled Job stays neutral. During landing, only the stripe pulses.
Reduced motion keeps the indicators still. Clicking a card
navigates to the Job detail page. The feed updates in real time when any
proposal or Job originating from this chat session changes. PDFs are passed
to the agent without an inline preview.
Clearing a non-empty canvas automatically saves the previous scene first.

Chats do not silently materialize work just because the assistant suggested
it. Proposal tools create cards; confirmation creates the real Job, Epic,
GitHub issue, or scheduled task.
Before confirmation, operators can edit a proposal card's title, body, and
dependencies directly. Epic bundle cards let operators edit the top-level
Epic proposal, and each proposed child Job in the bundle has its own editor.
The proposal slug remains stable so dependency references do not break.
Job proposal cards show the requested priority. Priority is an operator-only
scheduling decision: the assistant sets urgent, high, medium, or low (including
a separate priority for each child in an Epic bundle) only when you explicitly
ask for it. Severity, impact, or its own recommendation never authorize an
override, and it does not infer relative priorities among children. Without an
explicit choice it omits priority and the default (medium) applies. Confirmation
applies the priority before work starts, so the first scheduling decision
already observes it.
Standalone direct Job proposal cards also show a route before confirmation:
**Start normally** by default, or **Backlog** when the card is explicitly
routed there. Operators can change that route on the single direct Job card.
Confirming a Backlog-routed direct Job creates the owned Job, links it back to
the chat, attaches any selected media, and preserves dependency wiring, but it
does not start the initial workflow until the Job is later released from
backlog.
When a product owner confirms proposals, Syrus accepts a new Epic proposed
together with its own required initial child Job(s) and accepts non-Epic
Jobs, but rejects any proposal that would add further Jobs to an
already-existing Epic until a developer claims and elaborates that Epic.
Proposal cards can also declare dependency edges up front, including Jobs
blocked on existing Epics, Epics blocked on existing Jobs, and proposed Jobs
blocked on specific Job proposals in other cards from the same chat session.
If you file the dependent Job first, it waits for the upstream proposal to
become a Job. Syrus keeps the chosen dependency mode and stage when it
connects the Jobs. If the proposal becomes unavailable, the dependency
continues to block the filed Job.

Syrus checks each dependency against its chosen mode when you create, edit,
or confirm a proposal. For example, a cancelled Job cannot satisfy `success`
but can satisfy `closed`. A merged Job can satisfy `success` while a
`deployment_stage` dependency still waits for the requested rollout.

Proposal dependencies can also carry explicit wait modes. The default remains
`success`, which may release execution from an implemented upstream PR before
its final successful close. Choose `landed` when execution must wait for a Job
to close with durable evidence that its change reached the landing branch.
An explicit successful `not_needed` close also satisfies this gate.
Landed mode accepts Job targets only, because Epic completion is not used as
proof that one individual repository change landed. A proposal may instead
declare a cleanup-style wait-until-closed gate or wait for a deployment stage.
In Chat, you can choose each prerequisite by Job ID or proposal slug before
confirming either card. Edit the Job, an individual Epic child, or the whole
Epic to set the mode for each upstream Job. Leave **success** selected for
ordinary prerequisites. Choose **deployment stage** to enter a stage name
from the upstream repository. Changing the mode clears the stage. You can
edit filed Epic prerequisites separately under **Epic dependencies**.
Save to review the conditions on the card before confirming.
When naming an Epic proposal, use a slug such as `release-api`.
Syrus reserves `epic:<number>` for filed Epics.

For example, a client Job can wait for an API proposal
to reach production even when the two repositories have different stages.
Syrus checks the upstream repository’s `deployment_stages` again when it
connects the Jobs. If the stage disappeared, confirmation fails and the
pending gate stays in place. Restore the stage or correct the dependency
before retrying. Open children of one Epic land together, so use `success`
between them and put work requiring a prior rollout in a separate Epic or Job.

To make every child wait for an upstream Job, add a requirement to
`epic.dependency_requirements` in `propose_epic_with_jobs`. This example
makes a client Epic wait until the proposed API Job reaches production.

```json
{
  "proposal_slug": "publish-api",
  "satisfaction_mode":
    "deployment_stage",
  "required_deployment_stage_name":
    "production"
}
```

You can confirm either card first. A merge or a staging
deployment leaves the Epic blocked. Use `job_id` for an existing Job.
A bare `epic.depends_on_job_ids` entry still requires successful closure.
Use `epic.depends_on_proposal_slugs` for upstream Epics. Withdrawing an
unfiled Job leaves its filed dependent Epic blocked.
Epic details show a generic blocker if you cannot view the upstream Job.
For pending proposals, you need access to both the original chat and the
target repository to see the proposal details.

Withdrawing or rejecting an upstream proposal leaves every filed Job that
depends on it blocked, including Jobs waiting for default success. Use
`add_job_dependency` in Chat to add a replacement Job with the intended mode
and stage. Then remove the unavailable proposal from the dependent Job’s
dependency list. The Job stays blocked until you remove all unavailable
dependencies and the remaining requirements are satisfied. Remove all references
to the unavailable proposal before permanently deleting it or its chat.

In **Dependencies**, choose **Cancel** above the search field or press
**Escape** to close a Job or Epic search without adding a dependency.

In the Job’s **Dependencies** list, you can see a `closed` requirement even
before the upstream proposal becomes a Job. Use this mode for cleanup or
teardown that can proceed after any closure, including failure or cancellation.
Deployment-stage mode remains a stronger rollout gate after landing: it waits
for the configured repository stage rather than merely for the landing SHA.
Actions that need explicit approval, such as
canceling, closing a Job as `not_needed`, retrying, reopening,
polling feedback, checking mergeability,
delegating GitHub issues, firing scheduled tasks, changing repository
documents, or pausing and resuming the landing queue, also render as inline
confirmation cards in the message stream so operators can review the target
before confirming or rejecting them. Archiving an Epic also uses a confirmation
card because the archive cancels and closes every still-open child Job under
that Epic. When the agent acts on several Jobs at
once with reopening, retrying, cancelling, closing successfully, forcing a
landing recheck, killing a process, approving, or unapproving, Syrus renders
one grouped card with a single Confirm all/Reject all control instead of a
separate card per Job, and reports each Job's individual outcome once
confirmed. A higher-risk set of admin repair actions -- force-failing a Job,
marking a CI repair a no-op, retrying a failed step, reconciling Job state in
auto mode, clearing or repairing provider-circuit evidence, forcing a rebase,
and pausing or resuming a user's scheduling -- can also be batched the same
way, but only once the agent supplies one shared justification explaining
the root cause behind the whole batch; that justification is shown on the
grouped confirmation card and kept in the audit trail alongside each item's
outcome.
Incident fan-out can likewise group normal rebases, feedback and mergeability
polls, stale-work cancellation, terminal WorkUnit retirement, workspace
cleanup, state transitions, execution-placement overrides, and CI-repair
reruns. These batches are capped and deduplicated. Each target is revalidated
when confirmed and reports its own applied, ineligible, or failed outcome, so
one changed target does not roll back successful repairs for the others.
Agents close Jobs through `close_job`, which requires a registered semantic
reason plus any references or note declared by that reason. Successful reasons
such as `not_needed` satisfy dependencies and Epic progress, while replaced,
declined, external, and bookkeeping reasons keep their distinct semantics.
On the Job detail page, implementation retries can also be enqueued with any
other agent provider the operator has configured. That retry-with-provider
choice is one-shot for the retry workflow. The Job detail page also has a
provider selector for future workflows: leave it on Default to resolve the
current repository/user provider each time a new workflow is created, or choose
a concrete enabled provider for later feedback, rebase, and retry workflows on
that Job. The same page exposes job-specific routing rules and a resolved
provider explanation, including the matched scope or rule, so operators can see
why future work will use a provider before starting another workflow. Rules can
name a specific provider account; candidates without an account select from the
user's healthy enabled account pool. Syrus weighs remaining capacity, active
Workflow assignments, and account weights, then pins the selected account for
the Workflow before its first Run. Unavailable accounts are skipped before
cross-provider fallback, while resumable work stays on its original account.
Routing rules can be enabled inline, duplicated, edited, deleted, and reordered
without disabled rules losing their ordered position. The rules editor's Test button runs the
rule set against any Job you can see for a chosen step or chat role and shows
which rule wins and why each other rule was skipped. Disabled rules remain visible but muted,
are skipped during evaluation, and the first enabled matching rule wins. A rule
can route to ordered provider candidates or hold work with a reason and manual,
condition-based, or timed resumption policy. Job pages show active hold status
and the next scheduled wake when applicable. Adversarial and security review
rules can also define an ordered provider panel with unanimous, strict-majority,
or minimum-approval consensus. Each member uses the same availability checks as
normal routing; the rule decides whether an unavailable member is dropped,
holds admission, or fails panel admission, and a minimum-member guard prevents
an undersized panel from producing a review decision.
Review rules may select named coworkers as individual reviewers or panel
members without changing the configured review rounds, criteria, project
scope, repair loop, or structured verdict. Each coworker receives protected
review context and persists its own repository learning independently. Syrus
rechecks the coworker's repository permission for every retry and later round,
and records coworker identity separately from provider and model provenance.
Coworker verdicts remain automated evidence and never count as human approval.
The Job review and workflow views keep each panel iteration together as one
round: its consensus verdict stays visible while the individual provider/model
verdicts, critiques, unavailable members, and non-blocking notes can be expanded.
Panel members run serially with their configured provider, model, and effort.
Syrus retains each attributed finding, then appends a consensus result that
drives the existing review/repair loop; findings from an approving minority
remain visible as non-blocking notes.
A matching hold action
stops first-match evaluation and leaves the workflow queued without launching a
Run or treating the decision as provider failure. Holds are durable and retain
their matched scope, reason, condition evidence, and resumption policy. They can
resume when their conditions clear, at a configured time, or after an audited
admin release or override; every wake evaluates the ordered routing rules again.
Because routing admission happens before Run creation, a hold never interrupts
an already-running provider process. Usage-based rules can match provider state
or remaining-capacity thresholds, and fresh provider evidence wakes matching
holds immediately rather than waiting for their safety timer.
The rule editor's "Only when" section can add "Workflow started by" (the workflow origin, such as initial
implementation, PR feedback, retry, or rebase), provider usage,
day and time, job type, and repository conditions. Day and time windows use the
server time zone and must not cross midnight (start after end is rejected by the
editor and the API; use two rules instead). The rule's top-level "Applies to"
selector chooses the agent invocation (any invocation, a specific agentic step,
or a chat role); "Workflow started by" is a separate condition and is not
available for chat-role rules (the editor removes it when you switch to a chat
role and the API rejects it). Job type matches kinds, priorities,
and investigation Jobs. The repository condition is only offered for user-level
rules, since repository and Job rule sets already apply to one repository.
Existing workflow pins are not rewritten. A low-usage or unavailable provider
pauses a started workflow's next agent step only when routing has no available
fallback for it: if the matching rule lists another provider that is available,
that step runs there while the workflow keeps its original provider.
Chat agents can inspect those same user, repository, and Job rule sets, explain
the effective first-match decision, and prepare atomic rule changes for operator
confirmation. Every change requires the latest rule-set revision, displays a
before/after summary, and is rechecked when confirmed so a stale request cannot
overwrite newer edits.
Dashboard bulk retry acts only on the Jobs an operator explicitly selects. It
can use each Job's configured provider or a provider chosen for that retry, and
chooses a narrower recovery path first: resume a failed agentic step when
possible (a failed review instead reruns in a fresh agent session, as its
recovery declares), retry the failed step while its workspace remains available, retry
or rebuild landing workflows for landing failures, and use a full
implementation retry only as the fallback. Bulk retry responses include action
and skipped-reason counts, including active Runs, already-current passing PRs,
duplicate retry workflows, and open provider circuits. When a short synthesis
step cannot resume the provider session, Syrus can retry it from durable Job,
summary, and diff context instead of discarding the completed implementation.
Proposal cards show dependency status before the title: either dependency
proposal links with confirmed or pending badges, resolved Epic proposal links,
or an explicit no-dependencies note.
Grouped Epic cards also label child Job dependencies as sibling or cross-card
references, and resolved cross-card Job references link to the created Job.
Confirmed and discarded proposal and action cards are also written back into the chat
transcript so the next assistant turn can see the created Job, Epic, or
GitHub issue identifiers without asking the operator to repeat them.
When an operator confirms or rejects a proposal, Syrus immediately starts a
system-generated chat turn that tells the agent the outcome.

After discussing changes with an operator, the chat agent can propose
structured feedback on an implemented or approved Job. Operator confirmation
creates a `chat_feedback` Workflow, runs the agent on the existing PR branch,
and unapproves approved Jobs so the follow-up change returns to review before
landing. After a successful feedback workflow, Syrus asks the agent whether the
feedback changed the Job's effective intent; when it did, Syrus refreshes the
top-level Job summary, test plan, and managed PR title/body separately from the
follow-up commit message. If the Job is still queued or running, Syrus stores
the feedback as a waiting pending action and promotes it for operator
confirmation when the Job reaches review.
Chat feedback can include a whiteboard snapshot or pasted screenshot alongside
the written description — useful for pointing at a visible bug rather than
describing it in prose. The attached media becomes a Job attachment the
implementing agent sees automatically on the very next feedback round.
When the chat agent lists available media, the transcript shows a compact
thumbnail gallery with raw tool details still available for debugging.
Read-only GitHub lookup results receive the same purpose-built treatment. The
open-PR card shows the requested state and limit, links each PR and available
head/base branch, includes creation and update times, and stacks its fields on
small screens instead of forcing a wide horizontal table.
App surfaces, including the Job detail page, can also submit feedback directly
for implemented or failed Jobs, bypassing the chat pending-action confirmation
while creating the same `chat_feedback` Workflow.
From an inline diff draft, **Discuss in chat** instead moves the note into the
Job's discussion chat without posting a review comment or including it in a
later feedback submission. The chat message carries the revision, file,
old/new side, selected line and source, and nearby diff context so the
discussion remains understandable away from the review screen. If chat
creation fails, the draft and selected line remain available for retry. Syrus
bounds the generated diff context separately so a large source line or hunk
cannot truncate the operator's draft note.
If a feedback workflow fails before the comment is addressed, the source PR
comment remains on the Job detail pending-feedback panel with the last failure
reason and a retry action. Retrying reuses the stored comment and workflow
artifacts; the operator does not need to add another GitHub comment.

Attached repository checkouts are read-only for the chat agent. Chat can run
through Claude, Codex, Antigravity, or Muse when the corresponding plugin and
user credentials are configured. Syrus stores a concrete provider on each chat
when it is created. A new chat first evaluates the matching chat-role
provider-routing rules (ordered, first match, with usage conditions and
account-specific candidates), so a rule such as "Codex remaining below 25% →
Claude, then Codex" picks Claude for the new chat. With no matching rule it
falls back to the operator's chat provider setting and then the default agent
provider. The routed account is pinned with the provider and is also used for
the chat's title generation and first turn, so later usage or user-default
changes do not silently move the conversation. When multiple providers are
configured, a new chat's composer shows an inline provider dropdown next to
the mode/model controls until the first message is sent; picking a different
provider there switches the still-unstarted chat immediately, with no
separate dialog. Once a chat is underway, settings shows the stored provider
without offering an in-place switch. Branched chats preserve the stored provider
choice, and stored agent sessions only resume when the next turn uses the same
provider. Chat may
read, search, list, and refresh checkouts for context, but code changes must
be drafted as proposals for operator confirmation. Claude chat turns also
deny Claude's file-editing tools (`Write`, `Edit`, `MultiEdit`, and
`NotebookEdit`) so the planning surface does not patch repository files
directly.

For Claude-backed chats, the composer toolbar exposes a per-chat **Effort**
selector (None / Medium / High). Selecting a non-None level passes the
corresponding `--effort` flag to Claude, which controls extended thinking depth
for every turn in the session. The setting persists with the chat so operators
can dial reasoning intensity for complex planning sessions without affecting
other chats.

When the chat agent is already running, operators can queue follow-up
messages instead of waiting for the turn to finish. Queued messages remain
editable and deletable until Syrus promotes the next one into the transcript
and starts the following turn.

Chat sends are safe to retry after an interrupted response. The browser keeps
the same delivery identity until Syrus acknowledges the persisted message, and
the server replays the first accepted result instead of creating a duplicate
chat, message, queued follow-up, or agent turn. A matching realtime message
also clears a stale send-failure notice and restored draft when the HTTP
response was lost after the message committed.

The chat agent can schedule one-shot wakeups for the current chat without an
approval prompt. Creating, listing, and cancelling these self-owned wakeups
are essential capabilities; broader repository, recurring, and cross-chat
scheduling keeps its normal permission boundaries. At the
requested time, Syrus starts another visible chat turn with the stored prompt,
so the wakeup and any follow-up action remain part of the transcript. The
agent can schedule short relative wakeups with `delay_minutes`, or schedule a
specific absolute UTC time with `fire_at` in ISO 8601 form for calendar dates
and longer reminders. It can list pending wakeups for the current chat and
cancel any that are no longer needed. Wakeup results use dedicated transcript
cards: cancelled wakeups link back to their chat and retain the original prompt
and fire time for context, while missing or already-completed wakeups appear as
clear cancellation errors.

A chat cannot keep waking itself indefinitely. A turn that a wakeup started may
schedule one follow-up, and after a chain of 100 wakeups in a row (the
operator's **Wakeup chain limit** setting) with no message from you in between,
the agent stops and asks whether to continue. Your reply starts a new chain.

Wakeups do not create repository Jobs and do not require confirmation. Use
them for “remind me here,” “wake this chat,” conditional follow-ups, and
chained rechecks. Cadence alone does not make a request repository automation:
“check every other day; if blocked, set a new reminder here” should use a
one-shot wakeup whose future chat turn schedules another one only if needed.

The chat agent can also send a message to another one of the same operator's
chat sessions, opening a bounded, visibly-marked message thread and waking the
other chat's turn — useful for sharing context or coordinating work between
chats running different repositories or different chat providers/models. A new
thread can only be opened as a direct result of the operator's own message in
the current chat, so an automated turn (a wakeup, a scheduled message, and so
on) can never spontaneously start one on its own. Confirming a grouped chat
spawn is also explicit authorization: Syrus pre-opens a higher-hop coordination
thread between the spawning chat and each chat it creates. Once a thread is
open, either side can reply until the exchange reaches its hop cap, at which point
Syrus auto-closes it and posts a visible notice to both chats. This is
same-operator-only for now — a chat can only message another chat it owns.

Operators can also schedule their own follow-up message directly from the
composer with `/schedule [time] [message]`. When both arguments are present,
Syrus stores the message immediately and sends it at the parsed time; otherwise
the composer opens a small Schedule Message dialog. Supported time forms
include `30m`, `2h`, `1d`, `in 1 hour`, `tomorrow 9am`, and `HH:MM`.

The chat agent can also ask a blocking inline question when it needs an
operator decision before continuing. Syrus shows the question above the
compose area, renders multiple-choice options as buttons when provided, and
otherwise accepts a short free-form answer.

The chat composer recognizes leading slash commands. Typing `/` opens an
autocomplete palette with system commands handled in the browser and skill
commands that are sent through the normal chat message path for the agent to
interpret. System commands can rename the current chat, clear chat history
after an inline confirmation, start a fresh chat attached to the same
repository, branch the current transcript into a new chat session, open
bookmarks, attach another repository by `owner/repo`, and open chat settings
without sending a message to the agent. `/pin` pins the current chat to the
top of the sidebar, and switches to unpinning when the chat is already pinned.
`/report` opens a small form that files a GitHub issue against the configured
Syrus report repository with the current chat as context. The `/share`
system command copies a same-instance read-only chat link to the clipboard,
and `/schedule [time] [message]` stores a one-shot operator message for later.
Navigation system commands include `/jobs [filter]`, `/job [id]`,
`/epic [id]`, `/prs`, `/issues`, `/proposals`, and `/review [id]`; ID commands
without an ID open a picker scoped to the attached repository when possible.
`/review` opens the selected Job's pull request. `/bookmark <label>` stores a
chat bookmark. Job action commands such as `/cancel [id]`, `/retry [id]`,
`/approve [id]`, `/discard`, and `/clear-canvas` show an inline confirmation
before they mutate anything. `/approve` accepts `JOB-123`, `job-123`, or `123`,
opens a picker of implemented Jobs when no ID is provided, and approves the
selected Job for landing after confirmation. Skill commands such as `/canvas`,
`/feedback`, and `/propose` are sent through the normal chat message path for
the agent to interpret. `/propose` starts a guided wizard: the agent asks for
a Job title, description, and optional Epic, then creates a proposal card for
operator confirmation.

A chat attached to a repository also gets one slash command per skill
available to that repository (see Skills below) — the list is computed for
that repository, so it varies by repo and picks up repository-local skills
automatically. Typing `/skill-name key=value ...` runs the skill immediately,
with no confirmation card, reusing the chat's own Coding Mode session rather
than a separate execution path — a skill that needs to run commands requires
Coding Mode to be enabled for that chat, and Syrus says so plainly if it
isn't. Which skill definition ran (built-in or repository override) shows up
in the chat's tool-call trace. If the skill changes code, the same Coding
Mode handoff confirmation as any other Coding Mode change still applies
before a Job or pull request is created; a skill that only reports back
(no code changes) simply posts its results in the thread.

Operators (and the agent) can pin individual user and assistant messages
independently of bookmarks. Hovering a message bubble reveals a pin toggle
alongside the copy and bookmark controls; pin state is shared across every
chat participant, the same as bookmarks. The 3 most-recently-pinned messages
show as truncated single-line previews in a bar at the top of the chat, newest
first, and clicking one scrolls to and highlights that message. When more
than 3 messages are pinned, a "view all" link opens a "Pinned" tab in the
chat's right-side workspace panel with every pinned message, its sender, and
a relative timestamp — clicking a row there navigates the same way. Pin and
unpin events update the bar and panel live for everyone in the chat.

Chat transcripts also surface MCP sidecar health. Syrus distinguishes
available, pending, and unavailable chat tools so operators can tell when
proposal, schedule, bookmark, or whiteboard persistence is not ready and
retry the turn or inspect worker logs instead of chasing blind retries.
Chat agents can also pin or unpin visible chat sessions the current operator
owns, separate from pinned-message previews and pinned context notes.
They can request up to ten new chat threads at once, each with an initial
prompt and optional title, provider, and accessible repository. Syrus shows
one confirmation for the whole batch and, after confirmation, reports the new
`CHAT-<id>` values and pre-opened bridge thread IDs in the originating thread.
The spawning agent can immediately send follow-up instructions on those threads
without duplicating each new chat's initial prompt or waiting for another
operator message. Cross-chat threads allow 100 messages by default, while the
`send_chat_message` tool can request a smaller positive cap when opening one.
Workflow and chat MCP calls are also recorded as durable usage rows so the
admin API can report top tools, unused advertised tools, error rates, and
chat-versus-workflow usage over a time window without reparsing transcripts.
SQL-backed chat list and transcript tools cap one-based page numbers at 10,000
before calculating database offsets; ordinary pages beyond the result set
return an empty page.
Provider usage-limit and quota-exhaustion failures are surfaced as prominent
chat banners. When Syrus can identify the provider/model, it halts automation
for that scope immediately; when the model is unclear, it fails closed at the
provider level and preserves the underlying provider error in the banner.
Chats that currently use the exhausted provider also show a red warning marker
in the sidebar, chat header, and provider settings until usage resets or the
operator switches the chat to another configured provider.

Agents can persist structured memories such as user preferences, project
facts, feedback, references, and decisions. Agent memory ships as a plugin,
enabled by default, and is the store the memory tools and the memory section
of agent prompts read from — disable it from Admin → Plugins and prompts
simply carry no memory, or replace it with a different store entirely.
Memory stores may independently support portable export, validated import,
dry-run import, and purge. The versioned `syrus.memory-backup` stream carries
one user's active memories with stable identities, checksums, bounded record
and byte counts, and explicit conflict handling. It excludes credentials,
local database identifiers, audit history, and deleted records. This portable
interchange is separate from Local Backups, which creates whole-installation
recovery artifacts. The **Memories** settings panel shows the active provider,
allows supported backups to be downloaded, and requires validation plus a
dry-run preview before an import can be confirmed. User offboarding waits for
an auditable, retryable provider purge instead of treating a failed remote
cleanup as complete.
Workflow reviewer agents can read, search, and list memories for context, but
they cannot write or delete durable memories; review runs are intentionally
read-only.
Memories are private to their
owner by default; repository-scoped memories can be published to make them
visible to other operators attached to that repository. The **Memories**
settings panel lists, filters, edits, publishes, unpublishes, and deletes
memories, with admins able to manage memories across users. Every create,
edit, and delete is recorded in an append-only audit trail; rows with a
history beyond their initial creation show a changed indicator that opens a
history modal with each event's before/after content, kind, confidence,
actor, and timestamp. A deleted-memories view (admin-or-owner scoped, same
as the rest of the panel) lists soft-deleted memories alongside who deleted
them and when. Admin chat agents can call
`admin_read_memory_audit_history` to read the same audit trail for any
memory, including deleted ones.

Admin users also get chat tools for operational diagnostics: overview,
stuck Jobs, stuck explanations, queue tabs, spawned processes, Runs, users,
running instance versions, and worker host health. The stuck views and
`explain_stuck_job` tool use the work-engine reconciler's classifications and
repair plans, so they show whether Syrus is waiting on capacity, dependencies,
main health, or rate limits; can safely auto-repair; already repaired the
issue; or needs operator action. Worker health includes live
per-worker warnings, normalized worker capability advertisements, capability
probe diagnostics, recent CPU/memory/disk/IO samples, and compact trend
windows by hostname. It also exposes bounded one-minute history buckets for
recent per-pod inspection, so operators and agents can inspect pod pressure
without an external metrics system. Custom Worker Health ranges require valid
ISO 8601 endpoints with `since` strictly before `until`; equal, reversed, or
malformed ranges are rejected rather than silently adjusted. A valid exact
hostname filter may return an empty result. Run and Job detail payloads also
include compact worker-health correlations, and insight agents can compare
retained host pressure across Runs when filing suggestions about repeated
grader or step behavior. Grader and preflight grader Runs include command
spans for common phases such as dependency checks, installs, database
preparation, test suites, and frontend builds, so slow setup can be separated
from slow tests.
External commands use one tracked process lifecycle whether Syrus captures a
short command, streams a long-running command, connects a command pipeline,
or manages a background service. Each child remains visible as a spawned
process with its owning Job or Workflow, redacted command, heartbeat, timeout,
operator-cancellation state, exit status, and final outcome.
The same worker health data is visible
from the Workers tab as a per-host chart dashboard with current status,
quick/custom time ranges, and recent trends for CPU, load, memory, disk, CPU
pressure, and IO pressure. Only fresh heartbeat rows appear in the primary
current-worker tables; hosts that stopped heartbeating remain chartable while
their samples are in the selected range and are labeled historical, and stale
Solid Queue process rows are labeled stale in the process inventory.
Workflow admission control is off by default, so a fresh single-host install
needs no capacity tuning. Admins of busy shared, multi-user instances can opt
in from Admin Settings. The master switch covers workflow-level soft pressure
and in-flight limits, host-local yielding, reservations and staggering, the
per-subscription agent-run cap. Hard worker memory/disk and
critical local-pressure protection remain active, as do provider availability,
manual pauses, dependencies, and landing correctness
gates. Syrus audits switch changes and wakes delayed Workflows when it changes.
When the switch is enabled, admission control still keeps a minimum-progress
floor of one controlled workflow per healthy worker while running agentic work
is below that floor. Soft pressure and conservative predictions can slow the
queue, but they cannot starve all landing or merge progress; hard worker
memory/disk exhaustion still stops starts.
Admission decisions record a `telemetry_state` of present, stale, or absent
worker host telemetry alongside the pressure numbers, so a monitoring gap
(no recent host samples) is distinguishable from workers that are genuinely
busy or exhausted, instead of both looking like a 0% pressure reading.
When pressure is isolated to one worker storage key while other workers remain
healthy, the same diagnostics call that out as localized worker pressure,
listing the unhealthy storage key and hostnames separately from healthy
alternatives. That keeps a single bad worker from looking like whole-pool
saturation while the per-host admission guard still prevents work from
starting on the critical worker.
When a Job is blocked on admission control, its Job detail page shows an
operator-facing pressure breakdown directly — which dimension tripped, its
current value against the threshold that tripped it, and whether the reading
behind it was actually measured or backed by absent/stale telemetry — without
requiring admin access. Admins additionally see a link out to the full
`/admin/resource_admission` diagnostics page from the same panel.
Operators can also manually pause any Job from the dashboard, including in bulk.
Manual pause lets the current workflow step finish and then prevents Syrus from
starting the next step or workflow for that Job. The Job remains paused until an
operator unpauses it; unpause returns it to normal scheduling, where dependency
checks, provider availability, landing gates, and admission control still apply.
Syrus also stops runaway Jobs automatically: 10 consecutive failed Workflows
close the Job as `too_many_failed_workflows`, and 50 total Workflows close it
as `too_many_workflows`. This prevents repeated queue wakeups or retries from
creating hundreds of attempts for one Job. Approving a runaway-protected Job
buys it one automatic landing attempt: a transient landing failure sends it
back for re-approval, and a failed merge train or job bundle containing it is
not rebuilt or relaunched until an operator approves it again.
State-changing admin tools, such as pausing runs, killing a
process, clearing the GitHub cache, or refreshing installations, create pending
actions and wait for operator confirmation before applying. Non-admin chats do
not advertise those tools, and each admin tool repeats the admin check when it
runs. Provider-admission wake requests show their provider, optional user
scope, audit reason, and a preview of queued workflows and delayed automatic
retries before confirmation. Those preview counts are returned as structured
tool data as well as shown in the card; confirmation rechecks the normal
provider and admission guards, so the preview is evidence rather than a
guarantee that every item starts. When several related actions are proposed
together as a batch, chat renders them as a single pending-action-group card
instead of one card per action: the shared action name and target count, an
expandable list of the affected targets, and one Confirm all/Reject all
control. Confirming applies
every target independently and shows which ones succeeded and which failed
and why; rejecting discards the whole batch without applying any of it.
Dead worker queues use this same bulk review flow: admins can review up to 100
queued Runs detected on unavailable worker/storage queues, confirm once, and
receive an outcome for every Run. Confirmation rechecks claims and Run state,
never interrupts claimed work, removes only stale unclaimed queue records, and
routes eligible Runs through current worker capability and admission rules.
Repair audits store bounded snapshot references so large workflow artifacts do
not turn a successful repair into an audit-overflow failure. A durable repair
intent is recorded before touching a separately configured queue database; if
final evidence cannot be saved afterward, the item reports a partial outcome
instead of falsely reporting failure.
Admins can also force-fail an open stuck Job from the stuck Jobs page,
admin API, or confirmed chat tool so the normal Retry path becomes available
without closing the Job. The stuck Jobs page and admin stuck APIs paginate
results in 50-item pages, while the admin overview shows the first page and a
total stuck count. The `admin_stuck_jobs` chat tool uses the same 50-item
default, accepts bounded `page` and `per` inputs, and reports totals plus
next/previous-page availability so large watchlists stay safe for the MCP
transport.
Admin queue filters can be saved as smart folders from the queue sidebar,
then renamed or deleted inline from the saved-folder list so repeated
operational views stay available beside the built-in queue folders. The
Processes page works the same way, filtering the subprocess inventory by
state (running or finished), by `outcome` for finished processes (failed,
timed out, operator killed, and the rest), by owning user, and by kind, host,
or Run, with built-in Running, Stale, and Recently failed folders.

Admins can also toggle boolean feature flags from `/admin/features` when
the instance declares features in `config/features.yml`. The page groups
declared flags by category, shows the slug and description for each flag,
and hides the admin navigation item entirely when no flags are declared. Flags
marked beta or experimental remain visible and searchable, but an admin must
enable instance beta mode before turning them on. Beta mode does not enable any
feature by itself; it only permits explicit opt-in to beta or experimental
capabilities.

The experimental `landing_lanes` flag is off by default. It enables the compact
dashboard strip, the full landing-lanes page, and their authenticated API
payload without changing landing concurrency, the existing landing queue
summary, or landing execution when disabled.

The `performance_logging` operations flag records structured slow-request,
slow-SQL, slow application-phase, and selected browser route-load events for production debugging. Slow
request events include request/user context, trigger reasons, SQL counters, and
top SQL fingerprints for that request; requests that are fast wall-clock but
cross the request SQL-count or SQL-duration thresholds are retained too, so
many-query endpoints do not disappear from the performance view. Phase events cover expensive dashboard, chat,
repository, job detail, bootstrap, spending, and admin payload builders, with
total and self SQL counters plus top SQL fingerprints.
Browser traces cover dashboard loads and include only structural
timing data: route path, browser-observed duration until current rows render,
document visibility state, row counts, and backend request IDs/durations/statuses
for dashboard API calls. They do not include row content, titles, prompts, or
free-form filter text; route paths are sanitized before logging. Event-loop lag
sampling only reports while the tab is visible, skips the interval spanning a
return from the background, and discards implausibly long gaps: a timer that
was throttled in a background tab or paused across system sleep measures the
pause, not the page, and would otherwise swamp real jank.

Beyond those passive observers, `app/frontend/lib/performanceMarkers.ts` is a
generic frontend performance marker API frontend code can use to place
explicit timing markers, similar in spirit to the backend's `PerformanceLogging.phase`.
Admins in regular chat and coworkers granted `ops.read_logs` can use the same
read-only operational diagnostics tools for historical metrics, live worker
occupancy, Workflow timelines, admission evidence, and per-Run queue waits.
The tools reuse the existing dashboard and diagnostic queries, apply repository
visibility where records belong to repositories (including coworker chat
attachments), bound timeline reads to seven days, return freshness and cap
metadata, redact secrets, and expose no write or process-control actions.
It offers `measureSync`/`measureAsync` for timing a block of work,
`startMarker`/`endMarker` for spans that don't fit one function call (e.g. a
UI menu's open-to-render latency), `recordCount` for count-based context
without timing anything, and the `useMarkedRender` hook for a React
component's render/commit or render/paint boundary. Every marker reuses the
same browser-trace envelope and ingestion path as the passive observers, so
it shows up in the same Admin Performance browser-trace groupings without a
separate diagnostics surface. Markers support a per-call `thresholdMs`
(drop anything faster), `sampleRate` (probabilistic keep), and
`maxPerSession` (a hard cap per marker name per page session) so a marker
placed in hot UI code cannot flood production logs; events queue in memory
and flush together (debounced, size-capped, or on tab hide via
`navigator.sendBeacon`) instead of one request per marker. The diff review
surface (`ReviewWorkspace`/`ReviewableDiff`) is instrumented with
`diff_review.fetch_source_diff`, `diff_review.parse_diff`,
`diff_review.initial_render`, `diff_review.syntax_highlight`,
`diff_review.viewport_render`, `diff_review.comment_threads_render`,
`diff_review.files_menu_open`, and `diff_review.anchor_scroll` markers, with
metadata such as file/row counts, hunk counts, syntax token span counts, and
thread counts, so a slow review session can be attributed to parsing,
rendering, highlighting, comments, or navigation instead of just "the page
was slow." The

Large text changes remain reviewable without making every initial comparison
heavy. Syrus eagerly includes up to 256 KiB per file and labels larger text
patches separately from binary files. Reviewers can load an exact-revision
patch on demand up to 10,000 rows and 10 MiB, or download an authenticated raw
`.diff` up to 100 MiB. Raw downloads stream from bounded temporary storage;
on-demand patches are not added to stored review snapshots.

admin performance endpoint returns recent raw events plus grouped summaries for
slow routes, phases, browser traces, and SQL fingerprints. Events are stamped with the running
app revision, and the admin view defaults to the current revision so stale
pre-deploy timings do not hide whether a new deploy helped; admins can switch
to all revisions when investigating rolling-deploy overlap. The in-app
diagnostics buffer uses the observability event sink, defaults to 2,000 recent
performance events per process, and persists events for 24 hours by default.
Admins can change that database window with the retention setting; setting it
to zero keeps events indefinitely. Detailed Run output is likewise retained
for 30 days by default before its stdout, stderr, tool-call, and system chunks
are pruned, while the Run itself remains. Structured log retention follows the
deployment's log sink policy.
When the bundled `syrus_dev` plugin is enabled, Admin → Performance and the
admin performance API expose the same diagnostics payload. The slow-request
table can drill into retained request events and show matching slow phases plus
the bounded top SQL fingerprints captured for both the request and each phase;
these samples are diagnostic context, not an exhaustive query log. The SQL tab
can run EXPLAIN for captured slow-SQL samples and shows a visual plan, raw
table rows, raw JSON, and normalized SQL.
EXPLAIN ANALYZE is available only when the backend classifies the statement as
safe: MySQL, a single read-only SELECT/CTE, no comments or user variables, and
a short statement timeout because analyze executes the query. Implementation
workflow agents working on `tkadauke/syrus` or a registered fork of that
repository also receive the read-only `read_performance_diagnostics` MCP tool
through that plugin. Scheduled prompts that target Syrus performance work can
ask the agent to call it before editing code. The tool uses the same
current-revision/all-revisions filtering as the admin payload, returns bounded
grouped summaries, and only includes sanitized raw recent events when
explicitly requested. Owners can grant coworkers the plugin-declared
`syrus_dev.read_diagnostics` capability to expose that tool and
`read_syrus_logs` with the same redaction and size bounds. The grant defaults
to confirmation; without it, both tools stay absent, and the plugin never adds
them to ordinary operator chats.

## Direct Jobs

Direct Jobs are for work that should start from an operator prompt instead
of a GitHub issue. Choose a repository, title, priority, optional provider,
prompt, and attachments. Syrus creates a `direct` Job and runs the normal
Initial workflow. API clients and chat proposal cards can also supply a planned
execution override. Without an override, Syrus infers primary implementation
capabilities conservatively before the Workflow starts: backend work stays on
default/Linux compute, iOS/Xcode work uses macOS, mixed iOS plus backend
work uses macOS as the primary placement, and ambiguous cross-host
requests ask for a split or explicit host instead of guessing.

Chat proposal cards for a direct Job or complete Epic bundle can be routed to
Backlog before confirmation. The default remains Start normally. Backlogged
work keeps its chat link, dependencies, and media attachments. A direct Job
does not create an initial Workflow or Run until released; an Epic materializes
its complete blocked child chain and starts no Workflow or Run until the Epic
is started through its normal lifecycle.

When the creator is a `product_owner`, Syrus holds the Job in
`needs_triage` instead of starting implementation. A developer or admin can
open the repository overview, review Jobs waiting under **Needs triage**,
and release each one into the normal triage flow.

A Job's title and prompt can be corrected while it is still in backlog,
triage, Epic-blocked, or queued. They become immutable as soon as execution
starts, so every Workflow retains the definition it actually ran. Later
changes belong in feedback or a new Job rather than a rewrite of running or
completed work. Syrus also checks the underlying Workflow, WorkUnit, and Run
execution records, so a stale Job status cannot reopen the editing window.

Use direct Jobs for internal chores, private context, or experiments that
do not need a GitHub issue first. Use GitHub issues when the work should be
visible in the repository's ordinary planning flow.

Repositories that configure a branching model in `.syrus.yml`'s `delivery:`
block (a development/release split, a hotfix track, and so on) can select a
delivery track per Job instead of always landing on the repository's default
branch. The direct job API and admin job creation both accept an optional
track selection (e.g. `hotfix`, when the repository defines a `hotfix`
track); leaving it unset lands the Job on the repository's normal default
track. A GitHub issue can select a track the same way with a
`syrus-track-<name>` label (e.g. `syrus-track-hotfix`). See
`config/syrus_docs/delivery_tracks.md` for the full `.syrus.yml` shape.
Each track can select custom review, landing, and branch-health grader phases
for a cheaper development loop or stricter release path. Every explicitly
selected phase must be listed by at least one `grade.steps[].phases` entry;
invalid configuration is rejected instead of silently running no graders.

Once a repository configures delivery tracks, its overview page gains a
**Delivery** section: a table of tracks with branch, grade phases, health,
landing-queue length, and the last promotion/hotfix-sync into that track;
the repository's configured ref-movement actions and whether each is
currently available to dispatch; recent promotion/hotfix-sync/upstream-export
Workflows with their source and target refs; and recent PR ingestions with
their Syrus-provenance classification.
When promotion is enabled, repository writers can manually start the
development-to-release promotion from this Delivery section. Syrus records the
request in the ref-movement audit trail and prevents another promotion while
one for the same repository is queued or running. Enabling promotion does not
create a schedule.

The Dashboard's Jobs table shows a
small delivery-status badge (waiting for upstream approval, waiting for
promotion, syncing hotfix, and so on) next to any Job whose delivery status
is more specific than the default "waiting for local approval"/"approved for
local landing", and the Jobs sidebar gains matching **Waiting for upstream**,
**Promotion pending**, and **Delivery needs attention** smart folders.

A Job's own detail page gains a matching **Delivery** panel: its selected
delivery track and target ref, the pull requests it has opened so far
grouped by role (local landing, upstream export, promotion, hotfix sync,
external ingest), and a fuller version of the delivery-status copy —
including the actual PR number once one is open, e.g. "Sent upstream: PR
#123 waiting for review". A fork Job whose repository has configured the
`send_job_upstream` ref-movement action gets a matching **Send upstream**
button in the Job header, so a contributor doesn't have to wait for the
automatic post-approval export trigger.

## Lifecycle-bound permission authority

Permission setup has three versioned starting profiles. **Full access** grants
every eligible delegable capability, **Ask on first use** pauses at the first
consequential use, and **Restricted** permits safe isolated workspace work
while denying other capabilities. Profiles use the same evaluator as custom
rules, so resource authorization, provider ceilings, confinement, credentials,
nondelegable operations, and invocation-time safety classification still apply.
Quiet isolated work is limited to low-risk reads and workspace writes; code
execution still asks under Ask on first use and remains denied by Restricted.
Operators select or change these profiles per interactive, Coding, or Local chat
surface in the Permissions Hub's Simple view. The confirmation explains that a
profile replaces that surface's custom rules, lists the exact rules removed and
allow/ask/deny rules added, and previews the boundaries that remain enforced.
Syrus refuses a stale confirmation if those rules change meanwhile.
Fine-grained capability and resource controls stay available in Advanced, but
are not required for initial setup.

First-run setup also offers the three profiles as an optional starting posture
for all three chat surfaces. Syrus explains the choice in terms of its actual
execution model: agents run in containers against cloned workspaces rather than
directly on the operator's laptop. Full access reduces interruptions, Ask on
first use pauses consequential actions, and Restricted denies capabilities
outside low-risk isolated work. Container confinement, network policy,
authorization and provider ceilings, credentials, nondelegable operations, and
sensitive-invocation escalation remain enforced with every choice. Skipping
keeps the existing defaults, and each surface can be changed independently
later in **Settings → Permissions**.

Core and plugin tools share five human-sized bundles: Workspace, Knowledge,
Collaboration, Operations, and Administration. Plugin capabilities join these
bundles by their declared effects rather than receiving authority merely
because the plugin is installed or enabled.

Syrus's permission foundation distinguishes permanent scoped rules from
temporary authority. Temporary authority can cover one exact invocation, the
current chat session, or the current Job; Workflow and Run retries do not create
new authority lifetimes. Exact invocations are fingerprinted and single-use,
while chat and Job authority ends with its owning lifecycle. Expiry, use limits,
and explicit revocation can narrow every temporary grant.

Before each invocation, Syrus rechecks the current policy ceilings, subject,
resource scope, lifecycle, fingerprint, and remaining uses. Authority that was
valid when granted cannot override a later deny or execute after its scope has
ended.

Workflow tools derive their owner and repository scope from the Job and their
runtime role from the current Step. When one needs approval, the Run releases
its provider process at a durable checkpoint and resumes the exact invocation
after approval, or resumes with a structured denial. Scheduled tools use the
schedule owner's durable preauthorization; equivalent later fires share one
request and skip only the gated operation instead of treating silence as
approval.

Processes launched through Syrus's execution router require an explicit allow:
both deny and ask stop the process before spawn because an arbitrary command has
no safe exact-invocation replay boundary. One-use authority is committed only
when the backend reports a spawned process, so a ceiling rejection or startup
failure does not consume it. Provider-native shell, file, browser,
and web tools remain outside this broker when they execute inside a provider
CLI. For hard enforcement, disable or restrict those native tools and use
brokered Syrus tools or confined execution instead.

Agents can list and explain the operator's permissions, but they cannot silently
change them. Grant, deny, revoke, temporary-lease, preset, and obsolete-request
cancellation tools always produce an operator confirmation card. The change is
applied only after confirmation and is checked independently against the
capability's delegation and duration ceilings, so a requested grant cannot
authorize its own confirmation.

Coworker prompts can discover the full eligible tool surface. Their deferred
tool search includes a read-only capability discovery tool for locked families;
results include the required scope, effective policy, and lock reason.
Available, requestable, prohibited, plugin-disabled, resource-unconfigured, and
unavailable states remain distinct, and discovery itself never grants access.

Each coworker also receives a System journaling schedule shortly after local
midnight (using the owner's configured time zone, or UTC). It silently
organizes that day's memory and writes `memory/diary/YYYY-MM-DD.md`; dormant
days are skipped without creating a run or chat activity. Owners can change the
time or visibly pause and resume journaling, but cannot delete it or edit its
system-owned instructions. Only a journaling failure posts a card and wakes the
coworker's main chat. Missed windows are caught up after a short retry cooldown;
the coworker page identifies journaling that is more than one day overdue and
retains its failure reason for diagnosis. Fleet health also tracks active
coworkers without a fire or recorded dormant skip inside 25 hours.

Coworker dispatch enforces the unified evaluator: descriptor defaults and
current rules decide whether an operation runs, asks, or fails closed. Legacy
coworker grants are no longer runtime authority. An ask decision creates one
fingerprinted operation request, and equivalent active requests are reused.
Approval issues a single-use invocation lease. The worker atomically claims it,
re-evaluates current policy, verifies the exact arguments, and refuses duplicate
or revoked execution. Explicitly safe local operations remain ungated.

During upgrade, existing coworker grants become exact-coworker permission
rules with migration provenance. The original records remain as historical
evidence, while all new coworker setup and permission changes use the same
canonical rules shown in Settings → Permissions.

## Permission parity diagnostics

Coworker roles enforce the evaluator directly. Other agent roles remain in
shadow mode alongside their existing dispatch filters while Syrus records
differences from the unified policy. Admin diagnostics summarize recent
mismatches and evaluator failures by capability and agent role. Safe local
reads, isolated workspace writes, and isolated execution remain available if
shadow infrastructure fails.

## Skills

Skills are named, freeform instruction sets for work that resists being
broken into the deterministic Workflow/Step pipeline — broad investigations,
judgment-heavy debugging, or one-off operational actions. A skill comes
either built in to Syrus or as a repository-local `.syrus/skills/<name>/SKILL.md`
file; a repository-local skill overrides a built-in one of the same name, and
Syrus always shows which one actually ran.

Repository-local skill files are limited to 256 KiB. YAML aliases and anchors
are not supported in their frontmatter; quote dates, timestamps, and
symbol-like values when you intend them to be strings. Invalid frontmatter is
shown as a chat notice instead of aborting the turn.

From a repository's overview page, **More → Launch skill** opens a picker
listing every skill available to that repository, along with a form generated
from the chosen skill's declared parameters. Submitting creates a Job that
runs the skill against the repository, the same way a direct Job runs a
free-form prompt. The picker flags a repository-local skill that overrides a
built-in one, and the resulting Job/Run detail view records the same
provenance so it stays visible after the fact. A scheduled task (see
Schedules below) can fire a skill on a recurring or one-shot cadence using
the same picker and parameter form, instead of a free-form prompt. A
repository-scoped chat (see Chats above) can also run a skill directly with
a `/skill-name key=value ...` slash command, instead of launching a Job.

## Account Settings

Account actions open the relevant settings form or ask for confirmation before
removing a device, platform link, or personal document. In **Credentials**,
you can test a saved credential, check a pasted GitHub token or Gemini key
without saving it, and manage API and MCP bridge tokens. For a fine-grained
GitHub token, enter the repository as `owner/repo` when prompted and test again.
If a credential or connection changes in another tab, reopen the action to
review the current selection. Enter secrets only in
the dedicated settings screen. The desktop app uses the Default API token.

Each user owns their own profile, credentials, defaults, and preferences:

- **Profile** stores display name, role, GitHub handle, avatar, bio, public team profile fields, and personal sign-in security. Users can change their email or password and manage passkeys there. Email, password, and passkey changes require a recent password, passkey, or linked external-provider confirmation; one confirmation opens a ten-minute window for further sensitive changes.
- **Identity accents** use a shared library of 72 named colors arranged as five
  tone rows across twelve aligned hues, plus a separate Naturals row. Syrus
  stores one solid accent per agent and derives contrast-safe avatar text,
  tints, borders, and interaction shades from that value; interface controls
  continue to use the active app theme rather than an agent accent. The picker
  combines tone and hue controls with five lightness adjustments and a live
  avatar, message, mention, and presence preview. A non-persisted preview is
  available under Agent Settings until coworker profile editing is available.
- **Credentials** stores integration credentials only: GitHub PAT fallback, Claude credentials, Codex credentials, and named personal API tokens for each user.
- **Credential Store** is the management surface for generic scoped credentials
  owned by the bundled `credential_store` plugin. It stores payload material as
  encrypted write-only blobs, exposes only safe metadata and last-used audit
  details, and lets operators scope credentials to a user, repository, team, or
  the whole instance. Chat and workflow agents can list visible active
  credentials by safe metadata without decrypting them or receiving authority
  to use them. Its brokered tools include deferred MCP SSH command
  execution, a runtime CLI `syrus credential ssh-agent` wrapper for SSH deploy
  scripts, and `syrus credential exec` for non-SSH script credentials. Wrapper
  intent can be declared in `.syrus.yml` `scripts:` metadata using credential
  handles, never payload material. Credential type automatically selects safe
  typed consumers: SSH keys can use typed SSH execution without an internal MCP
  tool allowlist, while unified permissions still authorize each command and
  raw child-process wrappers remain explicit opt-ins. Discovery reports typed
  consumers separately from raw-wrapper grants. The broker enforces scope,
  surface, type, target constraints, expiry, and revocation. Omitted target constraints
  are unrestricted, while present empty constraints deny access; URL prefixes
  require the same HTTP(S) origin and a traversal-safe path-boundary match.
  Wrappers use temporary process-local material, redaction, cleanup, and access
  audit events. The MCP SSH tool accepts a restricted ASCII account name plus
  an ASCII hostname or raw IP address (including an unbracketed IPv6 address);
  it rejects option-like targets, whitespace, and control characters before
  invoking OpenSSH. SSH execution runs only read-only diagnostic commands by
  default; other commands and unsafe shell syntax require explicit workflow
  authorization that chat callers cannot grant themselves. Safe diagnostics
  include the exact forms `hostname`, `date -Is`, and `ha core info`; mutating
  variants and all compound shell commands remain denied.
  The audit trail includes denied SSH attempts, bounded command evidence and
  completion status, credential create/update policy changes, and explicit
  un-revocation during rotation. Runtime wrapper completion events must match
  a lease issued for the same credential, tool, and runtime context, and each
  lease accepts only one completion event, also after it expired, so a command
  that runs longer than its lease is still audited.
  Name-based leases ignore inactive credentials, prefer user scope over
  repository, team, and instance scopes, and reject equally ranked ambiguous
  matches. Personal user-scoped credentials remain private to their owner even
  from other administrators' agent runs.
- **Agent Settings and Credentials** store the default agent provider,
  max-turn setting, auto-approval fallback, credentials, and "My default
  routing" rules. Repository settings can layer repository-specific routing
  on top, and Job detail can add job-specific routing overrides.
- **Preferences** stores account-level toggles such as scheduling pause and the optional mobile chat focus mode that auto-hides the top app header while scrolling down in a chat.
- **Connected Platforms** links the Syrus account to external messaging platforms (see below).
- **Theme** — light, dark, or system (matches the OS color-scheme preference and updates live if it changes) is picked from the account area. The choice applies before the page finishes loading, so there's no flash of the wrong theme, and it's respected by the desktop tray app too.
- **Color theme** — a theme (19 built-in options — Terracotta, Ocean, Forest, Sunset, Lavender, Slate, Rose, Amber, Midnight, Mint, Plum, Sand, Sky, Crimson, Moss, Coral, Steel, Violet, and Console — plus any custom themes the user owns) is picked from the same account area, independently of light/dark mode. Every theme sets its own color palette; Console additionally proves the theme model goes beyond color, swapping in sharp corners, no panel shadow, a tighter control/spacing rhythm, and an all-monospace type stack. Each built-in theme works in both light and dark mode. The choice applies before the page finishes loading, the same as light/dark mode, so there's no flash of the wrong theme either.
- **Installed app during updates** — Syrus registers a small service worker so an installed (home-screen) app survives a deploy. While the server is rolling over, a navigation that would otherwise land on the proxy's "Bad Gateway" page instead shows a "Syrus is getting ready" panel, which polls the health endpoint and continues to the page you were on as soon as the new version answers. It matters most on an installed app, where there is no address bar to reload from. The worker caches only that one fallback page — never application assets — so it cannot pin a device to a stale build.
- **Loading on a slow connection** — if the app has not appeared after a few seconds, the loading screen shows how far the download has got: a progress bar, how much of the app has arrived out of its total compressed download size, the measured connection speed, and once that speed is steady, a rough time left. Sizes and speed count the compressed bytes that actually cross the network, not the larger unpacked files. The same service worker counts the bytes as they arrive (it watches them pass and changes nothing); on a first visit, before the worker is active, the bar moves as each file finishes instead. Retry is offered only when nothing has arrived for thirty seconds, so a slow but working download is never thrown away.
- **Loading a part of the app on demand** — when something you just opened needs a piece of the app that has not been downloaded yet and that download takes longer than about a second and a half, a blocking dialog greys out the page and explains that Syrus is downloading part of itself, most likely because of a slow connection. It shows a spinner and a progress bar (moving as the piece's files arrive, or an animated bar when the total is unknown) and disappears as soon as the download finishes or fails. Fast downloads show nothing, and background pre-loading never triggers the dialog.
- **Language** — operators can select their preferred display language from the profile settings page. Signed-out authentication pages also keep an always-visible language selector, initially inferred from the browser's ordered language preferences. An explicit public choice persists across authentication pages and is saved to the account after successful sign-in or registration. Supported locales are English (`en`), German (`de`), and Latin (`la`); unavailable or unsupported browser preferences fall back to English.
- **External sign-in** — the Authelia plugin adds OpenID Connect sign-in beside password and passkey login when its issuer, client ID, and client secret are configured. It links only to an existing Syrus user by verified email on first use, then follows the provider's stable subject across later email changes. Users can see linked identities in account settings, and administrators can see them on user details.
- **Permission Model** — when the bundled `syrus_dev` plugin is enabled, administrators can use `/admin/permission_model` to preview and apply a development-only factory reset for one chat, actor, user, repository, or the whole instance. Search by chat title, user or actor name, or repository name and select a match to preview a targeted reset. The preview lists exact affected counts and retained data, is protected against stale application by a digest, and requires the typed phrase `RESET INSTANCE` for an instance-wide reset. Completed resets link their immutable audit record; repeating a reset converges to the same effective defaults.
- **Design System** — when the bundled `syrus_dev` plugin is enabled, Admin → Design System (`/admin/design_system`) renders Syrus's real shared UI components alongside the current token values — both the color tokens and the non-color shape/shadow/spacing/density/typography token groups — including the DOC-27 semantic page, section, notice, text, surface, toolbar, chip, and layout helpers. The Job and Epic examples show status icons, tinted pills, and progress counts. Focus, hover over, or tap the progress bar to read each count. The examples respect your device’s reduced motion preference. The gallery is development/internal tooling, not a normal account setting. The hidden `/design_system` path remains as the render target the chat `preview_theme` tool opens in a popup; appending `?theme_id=<id>` previews that theme's full token set (color and non-color) against the same real component gallery, scoped to the page's own content only — it never changes the theme of the surrounding app chrome or any other open tab.

## Connected Platforms

Users can link their Syrus account to external messaging platforms such as
Telegram via **Settings → Connected Platforms**. Each linked identity stores
the platform name, the platform's stable user identifier, and an optional
display handle.

The linking flow uses a platform-specific signed token that is valid for 15
minutes and can be used only once. When the operator clicks **Connect** for a
configured platform, Syrus generates a token and shows instructions — for
Telegram, this means messaging the configured bot with `/start <token>`. A
token cannot be used with a different platform. Once the platform polling
handler verifies and consumes it, the UI updates automatically via an
ActionCable event without requiring a page refresh. A platform identity already
linked to another Syrus user cannot be moved; its current user must
**Disconnect** it before it can be linked elsewhere with a fresh token.

Platform buttons show as **Not yet available** when the instance administrator
has not yet configured that platform integration. Administrators set each
platform's bot token as an instance-owned connected account on **Admin →
Connected accounts** (provider "Telegram bot" or "Discord bot"; the Telegram
and Discord sections of the admin settings page link there). The token is
validated with the platform before it is stored, kept encrypted, never shown
again, and used only while a call is in flight (Discord's Gateway connection
holds it in memory for the life of the connection). To rotate a token, paste
the new one on the same page; the Discord Gateway reconnects with it and
Telegram's next poll uses it. Disconnecting the account stops that platform's
connector. Bot tokens are not OAuth, so Syrus cannot revoke them at the
platform: reset the token in the Discord developer portal or with @BotFather
when it should stop working. Instances that had a token configured as an
application setting have it carried over automatically on upgrade (the upgrade
also enables Connected accounts and beta mode for them, since both platform
plugins now rely on that experimental plugin). Every configured platform's connector job
(`Telegram::PollUpdatesJob`, `Discord::GatewayConnectionJob`, etc.) can be
started from its own section's **Start polling** button, or it starts
automatically on application boot when `SYRUS_ROLE` is set. Under the hood
each button calls the same shared admin API (below), which re-primes every
configured connector in one request; each section only reports the outcome
for its own platform, so clicking Telegram's button and seeing Discord's
Gateway listener also get re-enqueued in the background doesn't show up as a
Telegram-flavored message.

**Inbound message routing** — When a platform polling handler receives a
message from an external user, `InboundMessageRouter` looks up the sender's
`PlatformIdentity`, finds or creates a `ChatSession` scoped to that platform
and user, records the message, and enqueues a `ChatTurnJob` when the session
policy is `speak_when_spoken_to`.

**Outbound delivery** — When Syrus replies (an `assistant`-role `ChatMessage`
is created in a platform-origin session), a `PlatformDelivery::Registry`
adapter delivers the message to each participant who has a linked identity
for that platform. Participants with no linked identity receive the reply via
ActionCable on the web UI as usual. Platform adapters are registered at load
time; the `web` adapter is a no-op since ActionCable already handles it.
Beyond the built-in web adapter, a plugin gem can register its
own external platform through the `:platform_delivery` plugin extension
point — once registered and enabled, its platform automatically appears as a
Connected Platforms option, with no core code change required. Telegram
(`plugins/telegram/`, enabled automatically for instances that already had a
bot token) and Discord (`plugins/discord/`, disabled by default) are such plugins.
Instead of long-polling, Discord holds a persistent, bot-initiated outbound
WebSocket connection to Discord's Gateway, so linking (a DM `/link <token>` command) and
message delivery work the same no-inbound-webhook way as Telegram once an
administrator connects a Discord bot token and enables the plugin.

**Starting the polling worker** — Platform polling workers self-reschedule
after each poll cycle. On application boot, registered workers are started
automatically when `SYRUS_ROLE` is set — core connectors and plugin-provided
connectors both start automatically, but a plugin's connector only starts
while its plugin is enabled. Administrators can also trigger a manual start
of core _and_ plugin connectors (e.g. Discord's Gateway listener) via the
admin API:

```
POST /api/v1/app/admin/platform_polling/start
```

This enqueues any registered platform polling job, core or plugin, that is
not already running, and reports each connector's status (`started`,
`already_running`, or `not_configured`) in the response so an administrator
can see whether a specific connector actually restarted.

The self-reschedule that keeps a connector alive only runs if its worker
process reaches the end of its poll cycle. A worker that gets killed or
pruned mid-cycle (an OOMKill, a deploy, an infrastructure hiccup) can drop a
configured connector out of the queue with no visible error — it looks
identical to "nothing has happened yet." A background watchdog job checks
every few minutes for exactly this and automatically re-enqueues any
configured connector that has gone missing, logging a warning so the gap is
visible in the logs even if no administrator happens to hit the manual
restart button. Every listener discussed here — Telegram's long-poller and
Discord's Gateway connection alike — runs in-process inside a Solid Queue
worker pod; there is no separate bot daemon to restart.

Credentials are stored with Active Record Encryption in the Syrus database,
so every web, worker, console, and migration context that reads users needs
the same stable `ACTIVE_RECORD_ENCRYPTION_*` keys, or `RAILS_MASTER_KEY`
when those keys live in Rails credentials.

## Input Sources

Repository settings list installed input source plugins from the Syrus plugin
registry. Bundled installs include GitHub and Linear sources; each source
provides its own settings schema so the repository form can render fields
without hardcoded per-source templates. GitHub keeps the standard trigger-label
flow, while Linear can poll a team and optional label filter.

## Plugin Visibility

Admins can open **Admin → Plugins** to inspect the plugin registry without
checking the Gemfile. Each plugin shows its own icon — a real brand mark for
plugins like Ruby, Rails, JavaScript, Java, Kotlin, Python, Django,
Go, GitHub, Discord, Linear, and Claude, and a shared SPQR-eagle placeholder
for plugins with no
natural mark of their own — the same icons also appear in agent/chat provider
pickers and next to a Workflow's detected-language list. The page lists each
registered plugin's version, enabled state, default enabled policy,
disableability, category, extension point classes, and basic author/source
metadata when available. Disableable
installed plugins can be toggled live for new requests and sidecars. Bundled
plugin installation changes the application bundle; external plugins are
placed under `SYRUS_PLUGIN_PATH`. Installing or removing either kind requires
restarting Syrus.
Disabled bundled plugins with their own operator docs, such as Review Notes,
withhold their routes and extension-point providers while retaining
previously written plugin records for when they are re-enabled.
The list uses the same chip-based filter bar as other admin list pages: a
Category chip filters by the plugin category taxonomy (language, agent
provider, input source, MCP tool set, and the rest), and a Search chip
filters by name, description, and category — a simple full text search, not
a full search-engine integration. Chips combine together, and there's no
saved-filter sidebar here, just the filter bar itself.

Plugins can declare dependencies on other plugins (for example, `rails`
depends on `ruby`). The page shows both directions of that relationship —
what a plugin depends on, and what depends on it. Enabling a plugin silently
enables its dependencies too. Disabling a plugin that other enabled plugins
still depend on asks for confirmation first, listing exactly which plugins
would also be disabled, before cascading the disable through all of them.

### Achievements

The optional Achievements plugin records instance milestones and personal
accomplishments without changing workflow execution. Personal Honors appear on
the owner's public profile, while shared Honors appear in the Annals on the
instance's **About this Syrus** page. These collections use Syrus
Honors medallions with sixteen metadata-selected emblems and bronze, silver,
gold, or imperial treatments. Names, descriptions, inscriptions, tier, and
scope text are localized. Locked and hidden treatments remain distinguishable
without color, and hidden honors do not expose their emblem artwork.

New honors are presented in an accessible, silent ceremony that preserves
deterministic ordering and acknowledges an honor only after it was actually
shown. Full motion stages the medallion, title, inscription, and seal; reduced
motion displays the stable final composition immediately. Evidence links are
shown only when the viewer can open the linked work. Owners can acknowledge or
replay personal Honors; instance acknowledgment and replay remain per viewer.
The founding catalog contains sixteen honors covering installation Job and
Epic milestones, around-the-clock landing coverage, scheduled and non-PR work,
plugin adoption, clean large Epics, and human-authored initiation, feedback,
recovery, approval, and recurring-task accomplishments. When the catalog first
becomes active, Honors already earned are recognized silently from retained
records: they appear in collections with their original dates but never play a
ceremony. Honors earned afterwards reveal normally, and only an explicit replay
shows a historical ceremony, for the requesting user alone.

### Coworkers (experimental)

The bundled Coworkers plugin is an experimental foundation for persistent,
named agents owned by one user. It stores coworker identity, globally unique
handles, appearance, workspace remotes, explicit capability grants, and main
or side chat associations. Existing chats remain chats with Syrus, the
built-in engineer, unless they have an explicit coworker association.

Open **Actions** on the Coworkers roster or a coworker’s profile. On the
roster, choose a coworker by name or handle. On a profile, commands use that
coworker. For chat membership, schedules, pending requests and failed saves,
choose the specific item. A **↵** runs the action immediately, while **›**
opens another step. If actions or targets fail to load, **Retry** repeats
the search without running a command. To narrow chat choices, combine an exact **@handle**
with words from the chat title or the chat number (for example, `@alex #42`).
**Change chat agent** switches whether a reply wakes
the chat. **Edit schedule** lets you change a regular schedule’s instructions
and timing. For a system schedule, you can change only the time.

Check the target before confirming. Approvals, grants, environment controls
and provisioning cleanup open their own screens for review. If the target
changes or you lose access, open **Actions** again to refresh the choices.

Coworkers is installed but disabled by default. A self-hosted instance must
enable beta mode before an administrator can enable it from **Admin →
Plugins**. When enabled, it exposes a Coworkers page for creating named agents,
choosing their appearance and capabilities, opening their main and side chats,
and viewing or editing their identity profile while keeping the workspace
remote read-only. Every new coworker opens its main chat itself. Custom-coworker
turns require the Container Execution plugin and
a configured Docker-compatible launch environment. They fail closed instead
of falling back to the worker host. Each Codex, Claude, Muse, or Agy turn runs
in a disposable, non-root container with a fixed mount contract: its coworker
checkout at `/workspace`, that chat/provider's isolated home at
`/home/coworker`, a bounded `nosuid,nodev,noexec` `/tmp`, and the read-only
authorized MCP socket. An administrator may select the fixed executable-scratch
profile, which adds only a bounded, ephemeral `/scratch`; coworkers cannot add
or alter mounts. The checkout remains durable for the normal coworker
commit-and-merge lifecycle; the rest of the turn container is discarded.
Its dedicated network is default-deny: DNS goes through an operator-controlled
resolver, model traffic goes through a hostname-aware proxy selected by a
provider policy object, and MCP remains on the local Unix socket. Arbitrary
internet, private/cluster/database networks, link-local and cloud metadata are
not reachable. Git lifecycle operations stay on the worker outside the turn
container. Generic web access requires a separate grant-backed proxy profile;
it is never added to a model-provider profile. Missing network, resolver, or
provider proxy configuration fails the turn closed.
Without About text, it begins a short identity interview. With
About text already written to its identity files, it greets the owner in its
own voice, summarizes its understanding of the role, and asks a few concrete
questions about anything unclear or missing—or asks what to work on first when
nothing needs clarification. The identity files and first conversation include
the coworker's configured name and its owner's display name. The Capabilities
tab shows current effective permission rules, scopes, approval policies, and
actionable availability errors.
Workspace is the unified read-only browser for identity files, memory, and all
other files on the coworker's home branch. It provides a collapsible folder
tree, breadcrumbs, `SOUL.md` and Memory shortcuts, and server-side filename and
content filtering with explicit bounded-result notices. Old Profile and Memory
links open their corresponding Workspace scope. It shows the remote and branch,
file previews (including rendered Markdown),
available commit attribution, and unmerged chat branches holding conflicts.
Incomplete trees and capped files are labeled. **Test push access** verifies
credentials with a randomized throwaway `coworkers/` ref that is deleted
immediately; it does not expose a general push path.
Creation is tracked as a durable provisioning attempt. If database creation
fails after the home branch is seeded, Syrus verifies and removes that exact
commit or queues bounded cleanup retries. The Coworkers page shows cleanup
that is pending or needs manual attention, with safe retry and acknowledge
controls; cleanup never scans for arbitrary coworker branches.
Each coworker conversation has an isolated `coworkers/chat/...` branch cut
from the coworker's home branch. Syrus merges and pushes it at turn end, uses
bounded retries for transient remote failures, and preserves the local checkout
when saving still fails. One updating notice appears in the chat and on the
coworker's Workspace tab, where the owner can retry immediately. Permanent
authorization, protected-ref, and conflict failures are surfaced without
automatic retries. It uses union merges for concurrent memory appends and posts linked conflict details
only when a normal Git conflict remains unresolved after a private, bounded
reconciliation opportunity. The coworker receives both sides privately;
successful validation and persistence stay silent, while failed validation,
exhausted retries, or the one-hour deadline produce one warning without
discarding either side. Worker-local checkouts are disposable and are
re-cloned from the durable remote when lost.
Renaming a coworker moves its home branch while no turn is running.
To take a coworker offline, choose **Archive coworker** in the **Danger zone**
after active turns and background runs finish. The coworker's handle, home
branch and conversation history are preserved. The owner can select
**Archived** in the coworkers list, open the coworker and choose **Restore**.
The original main chat returns with the same link. The coworker and schedules
stay paused until explicitly resumed.

From any main or side coworker chat, `run_coworker_job` launches immediate
one-off background work and returns a receipt naming its Job, Workflow, and
destination chat. Its result card, workspace conflict state, and optional
follow-up turn return only to the chat that launched it. A deleted, archived,
or unrelated destination fails delivery explicitly and never falls back to the
main chat. Use `manage_coworker_schedule` for persistent schedules, whose
results continue to belong to the main chat; chat wakeups only schedule
chat-local timing and do not run worker Jobs.

Background work posts the agent's final Markdown result, duration, and cost,
collapsing long results and posting only one card when delivery is retried. The
card reports whether its workspace merged, conflicted, or was unavailable.
Before reporting success,
Syrus commits every tracked and untracked workspace change with the coworker's
identity and merges it into the home branch; the background agent's shell and
workspace file tools write to that same checkout, and agents do not commit or
push. Explicitly claimed memory or workspace paths are checked in the persisted
run tree. A missing claimed path produces a warning and failed result instead
of a false success.
Conflicts preserve an immutable run ref and enter the same silent-first
reconciliation path; while persistence is pending, no result card or follow-up
turn is posted. Terminal conflicts and push failures produce one warning with
recovery guidance in the run's destination chat. Scheduled work wakes the
coworker in its main chat for a normal, unattended turn to comment on the
result with its full chat grants; a one-off run can optionally request the same
follow-up in its recorded origin chat. This follow-up waits when another turn
is active and never fires another schedule. A run can instead use quiet
delivery for the result card only. Its workspace uses the same home-branch
merge and conflict reporting as chat turns; failed runs also count toward
schedule auto-pause and close their internal Jobs. Coworker
pushes are restricted to that coworker's home, chat, run, and archive refs as
a navigation guard, not as a security boundary.
Each schedule card shows only its latest result, including a failure or skip
reason when useful. A linked Job opens directly, while **View all runs** opens
the Jobs dashboard with an exact schedule filter. Journaling occurrences that
needed no Job are distinct from schedules that have never run.
Coworkers have no product-code access by default. An owner can grant
`code.read` for selected accessible repositories or all repositories they can
read. The grant unlocks read-only checkout attachment in chats, capped and
secret-redacted file browsing and code search, plus pull-request and Job diffs;
background runs receive the same non-attachment reads. Product checkouts have
write bits removed independently of the coworker's writable identity workspace.
Large code searches and file listings report incomplete coverage, its cause,
and the number of paths covered instead of presenting an empty partial result
as a definitive no-match. The agent and operator-facing tool card both advise
narrowing the path or retrying.

Coworkers can submit targeted feedback to an implemented Job they can see by
using the same `submit_chat_feedback` operation as an ordinary chat agent. The
shared Job permission policy and operator confirmation still apply. After
confirmation, Job history identifies the coworker and originating chat while
keeping the execution provider separate, then links the resulting feedback
workflow. Review-step verdict tools remain unavailable outside their matching
review context.

An owner can opt a coworker into five independent autonomy capabilities for a
selected repository: file a Job, approve it, submit feedback, cancel it, or
retry it. The capabilities are off by default and do nothing without a
repository scope. Lifecycle capabilities apply only to Jobs filed by that same
coworker, never to ordinary chats, and every autonomous action records the
coworker, matching permission rule, Job, repository, and action. Normal Job
eligibility, review evidence, landing queue, and retry safeguards still apply.
Maximum open Jobs, daily self-approvals, and feedback rounds bound each
coworker/repository grant. Sensitive changes are excluded from self-approval
by default, and bug fixes need a regression spec that fails at the base revision
and passes at the implementation HEAD.

Each action begins in shadow mode so owners can compare the predicted action
with their own decision before enabling it. Once enabled, the coworker's
**Autonomy inbox** shows each independent action with its rule, evidence, and
guardrail outcomes, plus a digest covering the last 24 hours. A one-click hold
manually pauses a self-approved Job before landing. A per-coworker kill switch
revokes all five autonomy capabilities together while leaving unrelated
permissions intact.

When provider routing selects a named coworker for repository review, Syrus
freezes a protected context containing only that identity, applicable
repository criteria, and the published repository memories actually shown to
the reviewer. Safe hashes and revisions remain with normal review evidence;
the exact text is encrypted and restricted to audited owner/admin access. The
review reads the normal workflow checkout while memory updates go through a
separate isolated checkout with access limited to curated `memory/*.md` files.
Every verdict writes a SHA-bound review journal entry and must persist that
checkout before the Step can succeed. Concurrent panel reviewers stay isolated,
home-branch updates rebase deterministically, and retrying one Run does not
duplicate its journal or verdict.
On Jobs and Workflows, the review evidence panel keeps the named coworker
separate from its execution provider/model and from human approval. It shows
the reviewed revisions and diff hash, safe context manifest, verdict or typed
failure, stale state, cost, and durable-memory receipt. The repository's
effective `.syrus.yml` gate is shown separately from installation-local
participant routing. Owner/admin inspection of protected evidence is audited
and does not disclose unrelated coworker memory.
Coworkers can start a direct exchange with `message_coworker`. An incoming
coworker message automatically sends the receiving coworker's final answer
back to its author, carrying the original turn through a maximum of three
hops. A reply containing only `NO_REPLY` ends the exchange without displaying
or delivering that reply. Pair rate limits and active-coworker checks apply to
both manual messages and automatic replies.

With the `coworker.spawn_chat` grant, a coworker can request a new side chat
for itself with an initial message. It cannot create a Syrus chat or choose a
different coworker. Requests follow the grant's approval policy; live
confirmation becomes a queued approval during unattended work. The defaults
allow three requests per turn or background run and ten per calendar day, and
owners can lower or raise both positive limits in the grant constraints.

Repository-scoped coworker Job grants can let a coworker file a Job, approve
its own implementation, submit feedback, cancel, or retry without a separate
operator confirmation. New grants start in shadow mode: the coworker records
what it would do, including guardrail evidence, while the operator's normal
confirmation flow remains in control. The coworker page pairs those predictions
with later operator decisions and reports agreement and disagreement per action.
Owners can switch each repository-scoped action between shadow and enabled.
Owners configure limits for open self-filed Jobs,
daily self-approvals, and feedback rounds on each Job. Reaching a limit sends
the action to the operator for confirmation with the reason instead of dropping
it. Self-approval still requires every required review to approve the exact
implementation revision. By default, migrations and schema changes,
permission or security code, default-setting changes, grader configuration,
and top-level JSON API version changes require operator approval. Owners may
change that carve-out explicitly. A Job filed as a bug fix also needs a new
regression spec that passes on the implementation revision and fails when the
same spec is run against the base revision.

Side chats are deliberately different from ordinary Syrus planner chats. With
the repository-scoped `syrus.spawn_chat` grant, a coworker can ask the owner to
open a regular engineering chat with an initial message. The owner sees one
confirmation card; approval creates the chat in the normal chat list and opens
a bounded cross-chat bridge so the coworker can receive answers and send
follow-ups. The new chat records which coworker opened it, and the action is
audited and limited per run and per day.

When an owner opens a cross-chat bridge thread to a coworker's chat, the
coworker can reply through that existing thread without an additional grant or
confirmation. The reply tool cannot open threads or address arbitrary chats:
the coworker's chat must already be a member, the owner must have opened the
thread, and the other chat must be an ordinary, non-coworker chat belonging to
that owner. Replies retain the
bridge's hop limit and automatic closure. The coworker must call the reply tool;
plain text written only in its own chat is not relayed to the owner chat.
Coworker conversations are kept in a separate chat-list group. Each coworker's
main chat acts as a collapsed folder for its side chats; expanding it initially
shows the configured number of chats, with controls to show more or fewer.
Conversations carry the coworker's avatar and color. Search
labels these conversations and offers a coworker filter alongside the built-in
Syrus option. Messages between coworkers show the other coworker's name,
avatar, and accent color in both the sender's and receiver's chats. A chat owner
can share a conversation read-only with one of their
own coworkers; a coworker with the shared-chat grant can list, search, and read
the signed-in owner's existing Syrus chats, including ordinary chats, other
coworker chats, and chats shared with or joined by the owner. The grant never
widens access to another user's private chats and cannot post to arbitrary
chats. Search's coworker filter has the same meaning for owners and coworkers:
a coworker selects chats linked to that coworker, while Syrus selects chats
without a coworker link. Coworker chats have no Planning/Coding mode selector:
turns with the workspace-files grant can update identity and memory files
through tools confined to that coworker's workspace. Revoking the grant removes
those mutation tools. Attached
product repositories remain read-only, and Syrus owns workspace commits and
pushes. The system prompt makes memory maintenance a standing duty: before
replying, coworkers save durable facts, preferences, decisions, commitments,
opinions, lessons, and project context without asking permission. Updates are
short, factual, append-oriented, never contain credentials or secrets, and are
reported as saved only after the workspace tool succeeds. Newly created
coworkers receive the same expectation in their kickoff and seeded operating
rules; existing workspaces retain their old seeded rules but receive the current
system prompt. The plugin does not yet expose workspace execution screens.
Chat owners can add an owned coworker to an agent roster from its page or from
mention autocomplete, see the roster in the chat heading, and remove it later.
Disabling the plugin removes its page, chat grouping, and other runtime contributions while
preserving stored records for later re-enablement.

Coworker cards show current-week spend. Each coworker's Activity tab combines
weekly and total chat and background-Job spend with Job status, timing,
tool-call counts, and cost. Workflow and Run attempts remain available as
expandable technical detail. The history uses shared filters for state, date,
schedule or trigger source, failures, and title or goal text. Side-chat costs
and coworker-message traffic remain separate sections. These figures are
informational and do not impose a budget or add coworker data to the instance
Spending page.

The Capabilities tab lists every catalog grant with its plain-language
description, current policy and scope, and the tools it unlocks. Owners can
change policy or scope there; changes that widen access require a separate
confirmation.
When DB Browser is enabled, its `mysql.read` grant lets an owner select
one agentic-access connection for a coworker, or all of them; approving the
coworker's request without choosing a connection grants every connection whose
password is in the Credential Store. The coworker receives only the granted
connections' discovery, schema, and query tools; queries stay read-only even
if operators enabled writes on the connection. MySQL audit records retain the
coworker's identity as well as the owning user. PostgreSQL profiles use a
separate `postgresql.read` grant. Use `postgresql_read` with the `connections`
action to discover authorized profiles and their database and schema settings.

When Kubernetes Cluster Viewer is enabled, its `k8s.read` grant similarly lets
an owner select one agentic-access cluster. The coworker can browse namespaces,
nodes, workloads, services, ingresses, persistent volume claims, events,
ConfigMaps, capped and redacted pod logs, and the metrics overview for that
cluster. Kubernetes Secrets, raw `kubectl`, and all mutation tools remain
unavailable to coworkers under every grant. Calls are audited with the
coworker's identity and owning user.
Owners can choose `auto`, `confirm`, `queue`, or `off`; enabling a capability
or making its policy more permissive asks for a separate confirmation. The
workspace-files grant can also mark paths such as `SOUL.md` and `AGENTS.md` as
always requiring confirmation. Gmail and Calendar are shown as disabled,
coming-later integrations.
Capabilities with effects outside the workspace default to `confirm` or
`queue`; messaging the owner defaults to `confirm`. Removing a path from the
workspace-files confirmation list also requires confirmation. During an
owner-authored interactive turn, asking the owner a structured question or
suggesting the owner's next chat message runs immediately: these in-turn
helpers do not create a separate confirmation action.
The selected policy applies to every call in the capability, including
read-only and plugin-provided tools. On unattended work, `confirm` is queued
in the approval inbox like `queue`; approval runs the stored call once and
returns its result to the coworker's next turn. A small explicitly ungated set
— read-only memory, replies to an owner-opened
bridge thread, and the two in-turn helpers — stays inside the coworker's
workspace or current chat and runs immediately.
Queued and confirmation-gated actions identify the coworker and show the real
tool name plus readable arguments on both the chat card and the coworker's
Approvals tab. Secret-like values are redacted, and long values can be expanded
before the operator confirms or declines the action.

Coworker tool discovery starts from the same registered tools as an ordinary
chat agent, including enabled plugin tools. Seeing a tool is not a permission
grant: canonical permission rules, repository and resource scope, plugin and
resource availability, and mandatory pending actions still decide whether a
call runs, asks for confirmation, or is denied. Discovery reports those states
instead of hiding a meaningful operation. Admin-only tools, Coding or Local
Mode tools, workflow-role submission tools, and operations explicitly marked
as having no coworker semantics are excluded from registration.

Credential-backed database, Kubernetes, log, and third-party capabilities
have an additional hard gate. Syrus offers them only when a live worker has
verified a non-root, read-only per-turn container and default-deny direct
egress, and the credential broker's
authorization path is enabled. If either prerequisite disappears, existing
grant records remain visible for audit but their tools are withdrawn until the
gate recovers. Credential material stays in the broker and never enters the
coworker's environment, workspace, mounts, tool metadata, or logs.

An ordinary Syrus or planner chat can also propose a coworker. The proposal
preflights the handle, model, requested capabilities, workspace branch, and
optional push access, then shows every creation field for confirmation. No
coworker, chat, repository record, or workspace branch is created until the
owner confirms; rejecting or withdrawing the proposal leaves no creation
behind. Later grant changes are a separate confirmation and change nothing
before approval. They can set a catalog-supported policy and scope, lower a
policy, or use `off` to remove a grant. Coworker conversations cannot propose
additional coworkers or grant changes.

Ordinary and planner chats can also list the signed-in owner's coworkers, list
every coworker's catalog grants with policy, scope, and unlocked tools, and
read one by numeric ID or handle. These read-only tools return compact identity,
model, workspace, capability, chat, and active-schedule configuration without
credentials or another user's records. The owner control-plane tools are not
available inside coworker conversations; capability proposals accept the same
owner-scoped ID or handle references and retain their confirmation step.
Each coworker's system prompt also summarizes the grants it holds and lacks,
including the tools each catalog grant unlocks, so it can request a specific
grant when a needed tool is absent.

A coworker granted permission to propose Syrus work can draft either a Job or
an Epic with child Jobs in its chats. These drafts use the normal proposal
cards and record which coworker authored them. Drafting never creates or files
the work; the card shows the coworker's name and handle so the operator can
verify its origin. An operator must still confirm the card, and the usual repository
visibility and explicit execution-capability checks apply.

## Tailscale

The bundled `tailscale` plugin exposes a Syrus installation on the operator's
Tailscale network, so it can be reached from laptops and phones away from the
local network. It ships installed but disabled by default; enabling it from
**Admin → Plugins** and setting a `TS_AUTHKEY` auth key runs `tailscaled` in
its own dedicated, privileged container -- started by Plugin Runtime, not the
worker -- and forwards Tailscale traffic to the Rails app. The worker itself
never needs any elevated network capability.

Once enabled, **Admin → Tailscale** shows whether the daemon is running and
connected, a copyable `https://<device>.ts.net` URL, and a short setup
checklist. To reach Syrus from a phone: install the Tailscale app, sign in to
the same tailnet, then open that ts.net URL.

Lifecycle actions (stop, start, restart) and container health live on the
shared **Admin → Plugin Services** page rather than the Tailscale page
itself. See [Tailscale isn't
connecting](/docs/troubleshooting#tailscale-isnt-connecting) for a
step-by-step guide covering a missing/unreachable runtime, an unhealthy
container, and a daemon that's up but not yet connected.

## K8s Cluster Viewer

The bundled `k8s_cluster` plugin lets admins register external
Kubernetes/k3s clusters and browse them read-only from **Admin → K8s
Clusters**. Like Tailscale and DB Browser, it ships installed but
disabled by default from **Admin → Plugins**.

With the plugin enabled, admins can find a cluster by its display name in
**Go to… → All**. The cluster number distinguishes duplicate names. Search
skips labels that look like connection details, command options or tokens.
Looking up a name never contacts the cluster.

Register a cluster by pasting its kubeconfig — Syrus resolves the
current-context's cluster and user, then stores only the API server URL and
non-secret connection metadata on the cluster record. The kubeconfig is
encrypted at rest in Credential Store. Admins choose whether its credential
is usable by one user, a repository, a team, or the whole instance; chat and
workflow agents only see the cluster when their user and run context can use
that credential. Existing instance-scoped clusters keep their visibility,
while legacy inline credentials remain admin-only until migrated. A **Test**
button checks connectivity before saving,
and an explicit `insecure_skip_tls_verify` opt-in skips certificate
verification for a self-signed k3s API server.

Each registered cluster has a **Browse** action that opens a tabbed,
read-only viewer: **Overview** (node count/status plus aggregate CPU/memory
from metrics-server, when installed), **Workloads** (pods, Deployments, and
CronJobs, switchable per kind), **Services** (services alongside their
backing Endpoints' ready/not-ready address counts), **Storage**
(PersistentVolumeClaims), **Nodes** (capacity, allocatable capacity, and
readiness), **Events** (most-recent-first), **Logs** (a pod log tail with a
container picker for multi-container pods), and **Live** (a 10-second
polling view over pod status and recent events). A namespace filter scopes
the namespace-aware tabs to one namespace or all of them.

This is a direct-connectivity viewer — no relay agent for clusters Syrus
can't reach directly. Each cluster also has two independent, per-cluster
opt-ins for the Syrus agent, both off by default: `agentic_access_enabled`
exposes read-only MCP tools (list/describe namespaces, pods, deployments,
services, events, PVCs, nodes, CronJobs, pod logs, and the metrics
overview) so agents can inspect a cluster the same way the Browse viewer
does. `allow_writes` — a stricter, separate opt-in that requires
`agentic_access_enabled` too — additionally exposes a short, fixed
allowlist of four mutating tools: restart a deployment's rollout, scale a
deployment, delete a pod to force a reschedule, and cordon/uncordon a
node. There's deliberately nothing broader than that — no namespace
deletion, no CRD/RBAC changes, no arbitrary manifest `apply`, no
exec-into-pod — and every write call is audit-logged with a before/after
summary of what changed.

For ad hoc read-only inspection, the plugin also provides a credential-backed
`k8s_cluster_kubectl` tool. It leases a scoped `k8s_cluster.kubeconfig`
credential and accepts only `get`, `describe`, `logs`, `top`, `events`,
`api-resources`, `api-versions`, `version`, `explain`, `wait`, and `diff`, plus
`auth can-i` and `auth whoami`. Mutating commands and arbitrary kubectl plugins
are rejected even if the deprecated risky-command input is supplied. Kubectl
runs with only `KUBECONFIG`, `PATH`, and `HOME` in its environment, under a
timeout with stdout and stderr bounded to 64 KiB each. Pod-log reads cap the
requested tail at 1,000 lines and 64 KiB. When a credential belongs to a
registered cluster, that cluster's agentic-access opt-in applies to every
command. Workflow and chat agents cannot grant themselves the Secret-output
override; it requires an operator-controlled caller.

## GitHub App And PAT Behavior

For most API operations (reading issues, checking CI status, listing PRs,
etc.), repositories prefer an active GitHub App installation when one is
linked for the repository owner. If no active installation is available,
Syrus falls back to the user's PAT.

When an App-authenticated API call later hits an authorization boundary
such as a GitHub 404, Syrus retries with a refreshed App installation token
once, then falls back to the user's PAT if one is available. That fallback is
recorded as a per-repository diagnostic and, when it happens during a
Workflow run, the Job's `credential_mode` is updated to `pat` so the visible
telemetry reflects the credential that actually worked.

Commit and pull request **authorship** is different: for an ordinary Job
that belongs to a real person, the Job owner's own connected GitHub PAT
wins over the shared App installation whenever one is connected, so
commits and PRs are attributed to the actual human rather than the shared
bot. The App identity is used only when the owner has no PAT connected, or
for infrastructure/system-initiated Jobs (main-branch grading and repair,
deploys, and similar) that have no real human requester — the _git commit_
for those always carries the bot's name and email, regardless of what PAT
the nominal Job owner happens to have connected, since that's just local
metadata and needs no live credential. Opening the PR still needs a real
GitHub credential, though: if this repository's App installation happens
to be inactive when an infrastructure Job runs, Syrus falls back to
whatever PAT is available rather than failing outright, and
`credential_mode` records `pat` for that run so the mismatch between the
bot-authored commit and the PAT-opened PR is visible to operators. A
commit authored by the shared bot on behalf of a human gets a
`Co-Authored-By:` trailer naming that human; a commit authored directly as
the human owner does not need one. Jobs persist the selected
`credential_mode` as `app` or `pat` so operators can tell which identity
actually authored that run's PR.

For PAT setup, create a classic token with `repo` for private-repository use,
or `public_repo` instead when you intentionally need public repositories only,
then choose an expiration you can rotate. The `workflow` scope is optional;
add it only if agents must modify GitHub Actions workflow files through the
PAT. Classic tokens do not need a repository probe. Fine-grained tokens remain
supported through the secondary `owner/repo` validation path in Credentials.

The admin **Installations** page includes a lightweight GitHub App
diagnostic. It shows recent installation sync status, repository-to-
installation link state, removed installation rows, missing GitHub IDs,
and the concrete reason a repository is falling back to PAT. Admin chat
agents can read the same diagnostic through
`admin_github_app_installation_diagnostic`.

Clone remotes use anonymous GitHub URLs. Token-bearing push URLs are
constructed for the individual push command and are not written into
`.git/config`.

## Multi-User Model

Syrus works well as a single-user deployment for one operator's own
repositories, and it can grow into one deployment serving multiple users.
Users have their own role, repositories, credentials, provider defaults,
schedules, chats, Epics, Jobs, and admin/API permissions. Repository
settings can override the user's provider default when a codebase needs a
specific agent.

When more than one user exists and the default-disabled Team Directory plugin
has been enabled, the app shows a team directory with each
member's role, profile link, and lightweight workload counts. Team Directory
also supplies **Go to…** with profile links searchable by name or GitHub
handle in **All**. Email addresses stay out of these results. Single-user
instances keep the primary navigation focused on the solo operator's work.

That model keeps solo operation simple and team operation centralized
without turning every run into a shared global credential.

### Repository Members And Access Tiers

Each repository has its own members, independent of the global user role.
Access is granted through one of three tiers: **Read** (view Jobs and
Epics on the repository), **Write** (also approve, retry, and cancel
Jobs), and **Admin** (also manage repository settings, credentials, and
members — the tier the repository's original owner always holds).

A repository's edit page (Repository → Edit) lists current members and
their tier, and lets an Admin-tier member add someone by email at a
chosen tier, change an existing member's tier, or remove them. There is
always at least one Admin-tier member on a repository; Syrus refuses to
remove or demote the last one.

### Teams

**Teams** (Admin → Teams) are a bulk-grant mechanism layered on top of
direct repository membership, not a replacement for it. A team has a
name and a roster of members, each either an **Owner** (can rename the
team and manage its membership) or a plain **Member**. Any signed-in
user can create a team and becomes its first owner.

A repository's Admin-tier members grant a team access from that same
edit page, at a chosen tier (Read/Write/Admin) — exactly the same
three tiers direct membership uses. Every member of a granted team then
gets at least that tier on the repository, alongside whatever direct
membership they hold. A team with no repository grants, or a repository
with no team grants, behaves exactly as it did before teams existed —
teams are purely additive. Removing a repository's last team grant
never removes its direct memberships, and vice versa.

For team workflows, fork-based development, and open source contributions,
see [Collaboration](/docs/collaboration).

### GitHub Permission Parity

GitHub is still the actual source of truth for who can push code today, so
a background sync periodically compares Syrus's Write/Admin-tier repository
members against real GitHub collaborator permissions on repositories with a
GitHub App installation, and flags drift in either direction. This is
detection and surfacing only — Syrus never grants, revokes, or otherwise
changes GitHub access as a result of this check.

A Write/Admin-tier member whose GitHub collaborator permission doesn't back
up their Syrus access — no linked GitHub handle, not a collaborator on the
repository, or a GitHub permission below their Syrus tier — gets a "GitHub
mismatch" badge on their row on the repository edit page. This is the more
important direction to know about: Syrus would otherwise let that person
approve, retry, or cancel Jobs without matching commit rights.

A GitHub collaborator with write or admin access and no corresponding Syrus
access at all shows up in a separate "GitHub-only collaborators" list on the
same page. Both signals refresh automatically; there's nothing to configure.
This groundwork matters more once self-hosted git removes GitHub as a
required central host for a repository.

## Spending Insights

Spending Insights is installed but disabled by default on fresh installations;
an admin can opt in from **Admin → Plugins**.

The spending dashboard at `/insights/spending` rolls up `runs.cost_usd`
into operator-facing cost views. Syrus records provider-reported cost when
available; runs whose providers omit dollar costs keep `cost_usd` unset. The
cost is assigned to the Run's completion date; unfinished Runs are omitted even
if they already carry a partial cost. Charged chat turns are recorded separately
when they complete, so new spend in an older chat remains visible in the correct
reporting window. Chat cost recorded before this ledger existed is not assigned
to a guessed historical date. The
dashboard shows week, month, lifetime, average Job, and average merged-PR
totals, plus breakdowns by Epic, user, repository, trigger kind, a daily trend
chart, and the most expensive individual Runs. Epic, user, and repository
breakdowns show the 25 highest-cost entries and combine the rest into an Other
row. When spending exists across
multiple agent providers, the dashboard can filter those views by model
provider such as Claude Code or Codex.

The date window controls the trend, breakdowns, and top Runs, while the week,
month, and lifetime summaries keep their calendar meanings independently of
that window. Lifetime combines workflow and chat costs. CLI date bounds can
also be supplied independently to select everything since or until a date.

Chat can query the same spending data for 7-, 30-, or 90-day windows,
optionally narrowed to a repository or Epic, and returns the daily trend,
token totals, and the most expensive Runs for the current operator.

The view respects the same ownership model as the rest of the app:
non-admin users see only their own Run and chat costs, while admins see
global totals across the instance.

## Attention Report

Attention Report is an optional observability plugin that is disabled by
default. Its authenticated API classifies the current operator's existing
activity as deciding, judging, or wasted attention while keeping each inferred
rule visible. Agent runtime and queue wait stay separate from human-attention
figures.

When enabled, **Attention Report** appears in the sidebar with 7- and 30-day
views. Wasted-attention rules link back to their underlying Jobs, and the page
labels all inferred attention prominently as estimates for your data on your
instance.

When the instance opts into core page engagement telemetry, the report cleans
active-time visits and returns per-page p50 and p90 with sample counts. With
telemetry off it reports that state explicitly rather than substituting elapsed
time. The plugin creates no reporting tables and never provides a team-wide
view.

## Operator Briefing

Operator Briefing is a plugin, disabled by default; enable it from Admin →
Plugins. The `/briefing` page gives each operator a per-repository briefing
surface with one tab for each enabled repository subscription. Opening the page
can create disabled subscription rows for visible repositories so the settings
modal has toggles to show, but scheduled generation remains opt-in.

Briefings are generated by repository-scoped infrastructure Jobs. Scheduled
generation only considers operators with enabled repository subscriptions, and
only starts a new briefing when repository activity changed since the previous
closed briefing; manual regeneration always runs without enabling future
scheduled generation by itself. Starting a new briefing supersedes the previous
live briefing for that repository and keeps older revisions browsable as
read-only history. History content is loaded only when an archived briefing is
selected, and wiki-style topic pages load older revisions in bounded pages.

In Go to…, **All** includes Operator Briefing topic titles. Results show
the repository and topic slug so you can tell identical titles apart. Search
only covers repositories you belong to directly or through a team and leaves
briefing bodies out of results.

Briefing revisions render typed content blocks: narrative, small fixed-shape
charts, image and artifact references to existing typed artifacts, and link
cards that point back to the Jobs and Workflows behind the summary. Artifact
blocks are read-only references to artifacts already captured by the summarized
Workflow.

The workflow-list evidence tool uses the same bounded MCP pagination contract:
one-based page numbers are capped at 10,000 before database offsets are built,
while ordinary out-of-range pages return an empty list.

Narrative spans can start wiki-style dives. The briefing can seed a small set
of "worth a closer look" spans, and operators can also select arbitrary text
and click "More info." Both paths start a `briefing_dive` follow-up Workflow on
the same live Briefing Job and produce or revise a durable repository-scoped
topic page.

## Mockups

In a planning chat, an agent can sketch an interface — HTML, CSS and JavaScript
— in a scratch area that never touches your repository, and show it to you in
the chat sidebar.

Published sketches become **mockups**: each gets a stable `MOCKUP-123`
reference, and a **Mockups** entry in the sidebar lists them with a searchable
filter bar. Selecting one opens it beside the list for a quick look, so a
filtered list stays put while you browse.

Republishing a mockup updates it in place, so the reference keeps working while
an agent iterates. Closing the preview tab only dismisses it from chat; the
published mockup remains viewable from the Mockups page. Mockups are visible to
whoever can see the chat they came from.

Mockups run as interactive previews on their own isolated origin, never on
Syrus itself and never with your Syrus login. Network access, form submission,
external links, downloads, clipboard, camera, microphone and location all start
denied. When a mockup needs one, Syrus asks you in its own prompt above the
preview, which the mockup cannot see or answer: allow once, for this preview
session, always for the repository, or deny. Network requests are made by the
Syrus server without your credentials, and requests to Syrus, localhost,
private networks and metadata addresses are always refused. A static mode turns
scripts off entirely and never asks for anything.

Chat agents can also inspect earlier versions of a preview read-only: they can
list a preview's preserved versions and read a text file from any of them (binary
files are reported as metadata), for open or closed previews in the same chat.
This lets an agent reuse a design from an older version without restoring it.

Preview and list payloads carry only the current revision's stored summary;
the version picker loads older revisions when opened. Exporting the same
revision again reuses its cached zip archive.

Ships as a bundled plugin, enabled by default. Turning it off from
Admin -> Plugins removes the page and the chat tools; mockups already published
are kept.

## Agent Insights

Agent Insights is a plugin, disabled by default; enable it from Admin →
Plugins. Agent insight runs inspect recent repository automation history and create
structured suggestions the operator can accept, dismiss, or promote into
follow-up work. Repository pages show per-repository suggestions, while admins
can use the admin insights view to inspect suggestions across the instance.
Insight runs also review pending/accepted/dismissed insights and repository
memories for freshness. If a memory is stale or describes a fixed bug, the
agent proposes a remove-memory insight; accepting it soft-deletes the target
memory through the normal audited memory path instead of letting the analysis
agent delete memory directly. Stale, duplicated, or superseded pending or
dismissed insights are retired (an audited state change, not a delete) instead
of piling up meta-insights that only say another insight is stale; retired
insights drop out of the default active review but stay inspectable through
a "Retired" filter alongside Pending/Accepted/Dismissed/All.

Repository collaborators, including users with access through a team, can view
and discuss suggestions and inspect insight scheduling. Suggestion mutations
require repository write access, while changing the repository-wide schedule
requires repository admin access.

While the plugin is enabled, regular chat agents can discover
and call `list_insights`, `read_insight`, `accept_insight`, `dismiss_insight`,
and `retire_insight` for suggestions
in the chat's attached repositories. Admin chat agents can inspect all
repositories and can narrow broad reads with repository, state, page, and limit
filters. Each mutation accepts one insight id or a bounded, deduplicated array;
multi-insight changes are validated together and require one grouped operator
confirmation before any record changes. `retire_insight` is an audited user action for clearing stale,
duplicated, or superseded suggestions, can cite a superseding Job, and keeps the
accepted-insight guard: accepted rows require an explicit
`retire_accepted: true`. Suggestion creation and revision remain limited to
insight workflow agents through `submit_insight` and `update_insight`.
Agent Insights list and transcript tools cap one-based pages at 10,000 before
database offsets are calculated; ordinary out-of-range pages remain empty.

## Repository Throughput Metrics

Repository throughput metrics use a versioned contract derived from
existing Syrus records. Each repository
window reports counts, per-hour rates, sample counts, and confidence labels
for PR creation, committed output, landing throughput, landing waste, and
the review funnel. Landing throughput treats a single auto-merge as one
landing unit with one Job and an Epic merge train as one landing unit with
its full member count, so operators can compare landing units/hour with Jobs
landed/hour.

The canonical windows are 1h, 4h, 24h, and 7d, plus a one-hour
last-active fallback when recent activity is sparse. Low-sample windows are
labelled instead of treated as stable averages, so operators can distinguish
"nothing happened recently" from "the repository is slow."

The Throughput plugin precomputes every active repository's snapshot every five
minutes on the polling queue, including repositories whose issue polling is
disabled. A snapshot is considered fresh for ten minutes and retained
for up to 24 hours, so a failed refresh can serve clearly marked stale data
instead of plausible empty metrics. A cold request may perform one computation;
if another process already owns it, the API returns an explicit temporary
unavailable response. Snapshot keys include the repository and contract version,
and refreshes are serialized per repository with a five-minute lease around a
four-minute computation bound.

Landing windows also separate successful, failed, cancelled, and deferred
attempts; report grader-phase time, mergeability/rebase wait, base-moved
regrades, cached validation reuse, failed train cooldown waste, and a current
optimistic capacity estimate from recent successful landing-unit wall time.

Review funnel windows count Jobs that received PR feedback before approval,
Jobs approved without feedback, feedback rounds per Job, and approval sources
where Syrus can distinguish operator, bulk, auto-rule, and GitHub-review
approval. They also report sample-sized latency distributions for PR open to
first feedback, feedback to addressed, PR open to approval, approval to
landing start, and approval to landed.

## Repository Automation

Repository settings control trigger label, polling, default branch,
provider override, prepare behavior, PR cost footer, auto-merge settings,
and approval behavior. The repository issues panel can list GitHub issues
and delegate work by adding the trigger label through the same credential
path Syrus uses for polling. Polling keeps a durable local issue index, so
opening, filtering, and sorting the panel does not wait on GitHub. During a
GitHub outage the panel continues to show its last synchronized data with a
stale/error indicator, while mutations remain authoritative GitHub actions.

GitHub issue ingestion is polling-based and runs about every five minutes by
default. The issue body can declare Epics, attach child Jobs, and express
dependencies with `epic:`, `depends on:`, and `blocked by:` markers; see
[Issue Authoring](/docs/issue-authoring) for the full contract and examples.

Polling also tracks how many open GitHub issues on each repository are
**not** carrying the trigger label — issues Syrus never ingests because no
one labeled them. The Dashboard's Jobs view surfaces this as a dismissible
cross-repo notice ("N unlabeled open issues across M repositories") with
links straight into each repository's GitHub Issues tab, so operators
notice unlabeled bug reports without visiting every repository one at a
time. The notice only appears on the Inbox smart folder, directly above the
data table, since that is where new unlabeled work would otherwise go
unnoticed.

Repository polling is quota-aware. If GitHub reports an exhausted API bucket,
autonomous polls wait until the reset time instead of advancing the repository
poll watermark and failing. The unlabeled-issue count is cached rather than
fully paginated on every tick, and linked-PR discovery is batched with
per-issue watermarks so unchanged issues do not keep spending GraphQL calls.
Incremental issue polls are backed by a scheduled full reconcile: by default,
once a repository has gone 24 hours without a successful full issue poll, the
next autonomous poll reads open trigger-labeled issues without GitHub's
`updated_at` cursor. This bounds the case where a label was applied during a
polling gap but the issue itself was not edited afterward. Admins can tune the
interval with `repository_full_poll_interval_hours`; the full reconcile keeps
the same linked-PR lookup budget as normal polls, so large backlogs are worked
through over multiple ticks.

When approval propagation is enabled, Syrus mirrors eligible Job approvals as
GitHub PR reviews. It posts as the approving user's own connected GitHub
account whenever their GitHub identity differs from the PR's author; when the
approver _is_ the PR's own author (a true GitHub self-review, which GitHub
always rejects from the same identity), Syrus posts the review as the GitHub
App instead, crediting the real approving human in the review body.

Approving answers as soon as the approval is recorded. The GitHub review and
the landing launch, including an Epic's merge train, follow in the background
within seconds: the Job shows as approved first and switches to landing when
its landing starts.

If a labeled GitHub issue was created by a Syrus user whose GitHub handle
maps to a `product_owner` account, polling creates the Job in
`needs_triage`. Developers and admins release those held Jobs from the
repository overview before classifier triage or implementation can start.

Triage itself is automatic: Syrus reads each new issue and decides whether it
belongs to an Epic, duplicates existing work, or is ordinary new work. When it
cannot tell — a vague report, or a request that could mean several things — it
says so instead of guessing, and the Job page shows **Accept** and **Reject**
alongside the reason it was unsure. Accept queues the work; Reject closes the
Job. The Jobs dashboard can also accept multiple classifier-uncertain Jobs at
once from the bulk toolbar. Syrus retries the classification once on its own
first, so a passing provider error does not put an issue in front of you
unnecessarily.

When a repository is registered as a fork of an upstream that also lives in
the instance, Jobs on the fork branch off — and open their pull request
against — the upstream's default branch (head = the fork's branch, base =
the upstream's main). A fork can also keep its own default branch in sync
with the upstream on a schedule: toggle **Auto-sync this fork's default
branch from its upstream** in the repository settings, or click **Sync now**
at any time. Auto-sync keeps main-branch health detection on the fork from
going stale and is independent of the per-Job base branch.

For command examples, continue to [Recipes](/docs/recipes). For failure
paths, use [Troubleshooting](/docs/troubleshooting).

## Permission decision cards

When an agent needs your approval, the chat card and the permission inbox show
the same decision layout. It leads with a plain-language question such as
"Allow Syrus to capture a screenshot?", followed by the target, whether data is
read or changed, who asked, and how long the approval lasts. Session IDs, raw
arguments, and capability details stay behind a collapsed "Technical details"
section.

"Allow once" is the primary action and "Deny" is secondary. To remember a
decision, pick one option from the scope control, for example "Allow
screenshots for this chat". Before anything is saved, the card summarizes what
will be remembered, where it applies, how long it lasts, and how to revoke it
under Settings → Permissions.

## Operator questions from workflow agents

Workflow agents can pause an implementation, response, or review step to ask
the operator a batch of structured questions. The waiting step is parked—not
failed or automatically retried—and resumes in the same provider session when
the answer arrives. Operators can also list and answer these questions through
Syrus chat and coworker tools.
Write-authorized operators can also answer a workflow's existing
cannot-proceed block as a free-text question, resuming that run and provider
session. Waiting for an answer does not delay patient automatic rebases. A
cannot-proceed block nobody acts on for three days moves its Job from running to
failed, still marked as needing attention, so it appears with the other Jobs
waiting on an operator; answering the block brings the Job back to running.

Syrus notifies the Job owner when a question is asked and links directly to
the waiting question. Notification preferences can disable that notification.
The Jobs dashboard also provides a **Waiting for your answer** smart folder and
boolean filter, which can be combined with other filters and saved.

Repositories, users, and individual Jobs can choose one of five question
eagerness levels: autonomous, independent, balanced, collaborative, or
inquisitive. Balanced is the default. An optional answer timeout can apply the
agent's stated defaults after one hour to four weeks; without one, the workflow
waits indefinitely.
