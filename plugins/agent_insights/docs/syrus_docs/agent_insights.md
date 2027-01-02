# Agent Insights

Agent insight jobs are infrastructure-flavored analysis runs that inspect a repository's recent workflow history and surface improvement suggestions to the operator. They are read-only: no code changes are committed and no pull request is opened.

## Finding an insight

In **Go to…**, search **All** by title across repositories you can access.
Results include dismissed and retired suggestions. Opening an `INSIGHT-123`
bookmark takes you to the suggestion’s current page in the repository’s
Insights tab. Opening a suggestion leaves its review state unchanged.

## Enabling

Agent insights ship as the `agent_insights` plugin, disabled by default. The
plugin is its own feature flag: enable or disable it from Admin → Plugins (or
`PluginRecord.find_by(name: "agent_insights").update!(enabled: true)`). While
it is disabled:

- The `agent_insight` Job kind, `agent_insight` trigger kind, `agent_insight_run`
  step kind, and the `agent_insight` WorkDefinition are all absent from their
  registries, so an insight Job cannot be created or dispatched at all.
- The plugin's MCP tools (`submit_insight`, `update_insight`, `retire_insight`,
  `list_insights`, `read_insight`, `list_recent_workflows`) are not advertised
  to workflow or chat sidecars.
- The repository Insights tab, the `/admin/insights` page, and the plugin's API
  endpoints are not mounted.

Existing suggestion rows are left untouched by disabling; `bin/rails
plugin:purge[agent_insights]` is the separate, explicit step that removes them.

## Job kind

`agent_insight` is a Job kind the plugin contributes through `:workflow_kinds`,
alongside core's `issue`, `cron`, `direct`, `main_grader`, `external_pr`, and
`deploy`. It shares the same state machine and operator-facing affordances, but
is declared `issueless` and `infrastructure`, which means:

- `issue_number` must be blank.
- Insight Jobs are filtered out of the operator's user-facing Job lists.
- The job auto-closes on both workflow success and failure.

## Workflow chain

```
prepare → agent_insight_run → auto_close
```

**`prepare`** — installs repository dependencies as usual (respects `.syrus.yml` and all standard skip conditions).

**`agent_insight_run`** — agentic step. Invokes the insight prompt against the workspace (read-only). The agent discovers recent completed Workflows with `list_recent_workflows`, reads paginated Run JobLog transcripts with `read_run_transcript`, inspects host pressure with `read_run_worker_health` when relevant, searches operational logs with `read_syrus_logs` when that tool is available, checks memory/insight context, then calls `submit_insight` for each finding.

**`auto_close`** — non-agentic core step. Closes the anchor Job with the Job's own kind as the closure reason (`agent_insight`), so it does not accumulate in the operator dashboard.

## Queue

Insight workflows run on the `runs` queue because their agentic steps are still `RunJob` executions. Create insight jobs with `priority: "low"` so implementation work stays ahead of periodic analysis.

## Suggestion records

Each `submit_insight` call creates one `AgentInsights::Suggestion` row (table `agent_insight_suggestions`):

| Field             | Type    | Description                                                        |
|-------------------|---------|--------------------------------------------------------------------|
| `job`             | FK      | The anchor insight Job.                                           |
| `repository`      | FK      | The analysed repository.                                          |
| `title`           | string  | Concise finding title (≤ 200 chars).                             |
| `category`        | string  | e.g. `repeated_failure`, `inefficiency`, `configuration`, etc.   |
| `severity`        | string  | `low`, `medium`, or `high`.                                       |
| `confidence`      | float   | Agent's confidence (0.0–1.0).                                     |
| `evidence`        | json    | Array of `{job_id, run_id, kind}` objects.                        |
| `proposal_type`   | string  | `create_job`, `save_memory`, `remove_memory`, or `informational`. Legacy `revise_existing_insight` rows may still exist but new insight runs should not create them. |
| `suggested_prompt`| text    | Optional prompt for a follow-up Job or ScheduledTask.            |
| `memory_suggestion`| text   | Optional text to store as a memory.                               |
| `target_memory`   | FK      | Memory proposed for audited removal on `remove_memory` suggestions. |
| `stale_memory_text` | text  | Snapshot of stale/wrong memory text.                              |
| `stale_memory_evidence` | text | Explanation of why the memory no longer matches current reality. |
| `target_insight`  | FK      | Legacy revision reference retained for old rows.                 |
| `state`           | string  | `pending` → `accepted` or `dismissed`; dismissed suggestions can return to `pending`. Any of `pending`/`dismissed` (and, with an explicit override, `accepted`) can transition to `retired`, a terminal audited state. |
| `retired_at`      | datetime| Set when the insight is retired.                                  |
| `retired_reason`  | text    | Required explanation recorded on retirement.                      |
| `superseded_by_insight` | FK | Optional insight that supersedes this retired one.            |
| `superseded_by_job` | FK   | Optional Job that resolved or replaced this retired finding.      |
| `created_job`     | FK      | Populated when the operator promotes the suggestion into a Job.  |

### Retirement

`retire_insight` is an audited state transition, not a physical delete: retired
rows keep their full history and stay inspectable via `list_insights(state:
"retired")`/`state: "all"` and `read_insight`. Pending and dismissed insights
retire directly. Accepted insights are refused by default — accepted insights
are operator history, so the normal path is filing a new standalone insight
that supersedes the accepted one — unless the caller explicitly passes
`retire_accepted: true`, a distinct override reserved for accepted insights
that are themselves confirmed obsolete. Every retirement records a
`retired` `AgentInsights::AuditEvent` with the previous/new state and
retirement fields, the actor (run/user/system), and the reason.

Repository insight suggestions are identified in the UI as stable
`INSIGHT-<id>` slugs. Each repository insight card renders the slug as a
one-click copy control, while accepted cards continue to link to the Job they
created when applicable.

The repository insight view uses the shared smart-folder and filter controls
instead of bespoke state tabs. Built-in folders cover Pending, Accepted,
Dismissed, Retired, and All, and the folder/filter URL preserves refresh,
back/forward navigation, and copied links. Operators can add filters for
created date/range, state, severity, proposal type, category, confidence, and
created-job presence. Repository and admin insight list views default to the
pending review surface, so retired insights are excluded from the default
active-review surface without any extra filtering. Both views accept an
explicit retired state/folder (or All, which includes retired rows) to inspect
retired insights.

List responses keep long prompt, memory, stale-memory, retirement, and evidence
content out of each row. Expanding a suggestion loads those fields from
`GET /api/v1/app/insight_suggestions/:id`; compact rows expose presence flags
and an evidence count so collapsed UI remains informative. Listing suggestions
is read-only. The periodic insight sweep resolves remove-memory suggestions
whose target memory has already disappeared.

Repository owners, direct repository members, and members of teams granted
access can view insights, discuss them, and view the repository's insight
schedule. Accepting, dismissing, restoring, or saving a suggested memory
requires repository write access. Updating the repository-wide insight schedule
requires repository admin access.

A one-off cleanup path retires the pre-existing stale backlog — pending or
dismissed legacy `revise_existing_insight` rows and pending or dismissed
`informational` rows titled `Superseded by #...` — without manual DB work:

```
bin/rails syrus:retire_stale_insight_backlog        # retire
DRY_RUN=true bin/rails syrus:retire_stale_insight_backlog  # preview only
```

This runs `AgentInsights::StaleBacklogRetirement`, which retires each
matching row through the normal `AgentInsights::Suggestion#retire!` audit path
with a `system` actor.

## MCP tools

### Agent insight runs

The insight agent receives:

- `read_live_state` — inspect the current run/workflow/job/queue state.
- `list_recent_workflows` — list completed Workflows for the current repository after the previous insight cutoff (or an explicit ISO8601 `since`).
- `read_run_transcript` — read paginated JobLog transcript chunks plus agent summary/diff for a Run in the current repository, with secret-shaped values redacted.
- `read_run_worker_health` — inspect worker host health correlated with a Run in the current repository.
- `read_syrus_logs` — search recent indexed Rails application logs for repeated exceptions, recurring warnings, slow behavior, retry storms, queue/worker anomalies, failed background jobs, and noisy code paths. This tool is provided by the `syrus_dev` plugin and returns data only when `operational_log_indexing` is enabled and the current repository is `tkadauke/syrus` or a registered fork/upstream. Operational log ingestion uses the shared observability sink: request/job hot paths append to per-process memory plus a local JSONL spool, and each process has a lazy background flusher that persists rows to `operational_log_events` and the FTS index in batches. The searchable retention window is 6 hours.
- `read_memory`, `search_memories`, `list_memories` — read repository-scoped memories.
- `write_memory` — store durable facts discovered during analysis. Before
  creating a row, the tool checks recent active memories for the same user,
  scope, scope id, and kind. If normalized text has a matching first ~80
  characters or high trigram/Jaccard overlap, the write is rejected with an
  error that names the existing `AgentMemory::Entry` id so the agent can read, update,
  or delete the existing memory instead of creating a duplicate. During rebase
  retry storms, workflow agents may not write prescriptive memories that tell
  future agents to skip diagnosis or abort a conflict based on an unverified
  run-level conclusion; keep abort rationale in the run summary and store only
  verified file-level facts.
- `submit_insight` — record a new finding, including structured memory-removal proposals.
- `update_insight` — revise a pending or dismissed existing insight in place with an audit event. Accepted insights are rejected and should be handled by filing a new standalone insight that cites the accepted prior insight as context.
- `accept_insight` — accept one pending insight immediately or pass `insight_ids` to stage a bounded, deduplicated batch for one operator confirmation. The full batch is authorized and validated before mutation; create-job and save-memory proposals retain their side effects and run transactionally.
- `dismiss_insight` — dismiss one pending insight immediately or pass `insight_ids` for one grouped confirmation. A shared audit `reason` is required; dismissal never creates Jobs or memories.
- `retire_insight` — retire one pending or dismissed insight that is stale, duplicated, or superseded, or pass `insight_ids` for one grouped confirmation. The singular `target_insight_id` interface remains supported. A shared `reason` is required, and per-item superseding references can be supplied as maps keyed by insight id. Accepted insights are rejected unless `retire_accepted: true` is passed explicitly. Records a `retired` audit event; rows stay inspectable, never deleted.

The SQL-backed `list_insights`, `list_recent_workflows`, and
`read_run_transcript` tools accept one-based pages capped at 10,000. Ordinary
out-of-range pages return empty results, while larger values are reduced to the
cap before an SQL offset is calculated. Their per-page limits remain unchanged.

**Scope enforcement:** workflow evidence tools are constrained to the current insight run's repository. `submit_insight` also validates that `evidence.job_id` values belong to repositories accessible to the running user. Non-admin users cannot reference jobs from repositories they do not own. Admin users may reference any job.

Operational log matches should be treated as investigative evidence, not as
standalone proof. Insight findings should include log evidence plus workflow or
run context when possible: affected Job/Run ids, transcript excerpts, correlated
worker health, code paths, or repeated occurrences across the log window. Avoid
filing insights from one-off benign log lines or isolated noise.

Insight runs must review pending, accepted, and dismissed insights for freshness
before filing new ones. When an unaccepted insight's details need correcting but
the finding is still active, call `update_insight` to revise it in place. When
an unaccepted insight is stale, duplicated, folded into another insight, or no
longer worth any operator review, call `retire_insight` instead of filing a new
informational "Superseded by #N" card. When an accepted insight is changed by a
novel realization, create a new insight rather than updating or retiring the
accepted row (unless the accepted insight itself is confirmed obsolete, in which
case `retire_insight(..., retire_accepted: true)` applies). They
should call `list_memories` / `read_memory` for
repository-relevant memories and compare them with current code, docs, recent
jobs, and accepted implementation state. If a memory is stale or wrong, the
agent files a `remove_memory` insight with `target_memory_id`,
`stale_memory_text`, and `stale_memory_evidence`; it must not call
`delete_memory` directly during analysis. Operators accept removal proposals
through the application, which soft-deletes the memory via
`AgentMemory::Entry#soft_delete_by!` and records the normal audit event.

### Regular chat agents

While the plugin is enabled, regular chat agents can discover and call
`list_insights`, `read_insight`, and `retire_insight` from the deferred chat
sidecar. Non-admin chat agents are limited to the current chat's attached
repositories. Admin chat agents can list/read suggestions across repositories,
and should use the `repository_id`, `state`, `limit`, and `page` filters to keep
broad reads deliberate. Chat retirements are audited user actions scoped to an
accessible insight's repository, can cite a superseding Job, and keep the same
accepted-insight safety guard: accepted rows are refused unless
`retire_accepted: true` is passed deliberately.

`submit_insight` and `update_insight` stay limited to `agent_insight_run`
workflows. They create or revise suggestions on the current anchor insight Job
and update workflow artifacts, so chat-originated insight creation or revision
is not a supported product behavior.

## Insight actions

Confirm **Run analysis** for an accessible active repository. An analysis
already in progress blocks another run. **Edit analysis schedule** opens
the selected repository’s schedule for administrators. Toggle automatic
analysis, adjust the minimum and maximum coding Job counts, then save
or cancel. Reopen the editor if someone else changed the schedule.

**Preview suggestion** shows the summary. **Discuss suggestion** opens a
chat. Writers can use **Review suggestion** to open a pending or dismissed
suggestion in its repository. **Promote to memory** lets an administrator
review and confirm the proposed memory when Agent Memory is the selected
store and the suggestion includes memory text.
