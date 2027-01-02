# Permission authority

In the approval inbox, **Approve once** requires confirmation and covers
only the chosen invocation. Grant-only requests require a scoped rule.
**Review selected requests** opens the selected requests together. If a
request changes, review the selection again. For a lasting change, open
**Draft rule from request**, check the scope and preview, and confirm in
the rule editor. Cancelling the editor leaves the request pending.

## Reviewing similar requests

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

## Agent essentials are never deniable

Every tool call goes through the permission system: it is classified,
evaluated, and recorded in the decision audit. What differs is whether a rule
can change the outcome. Every operation has exactly one consequence class:

- **Essential.** Work an agent needs for research, planning, coordination,
  context management, or bounded workflow execution that crosses no real
  consequence barrier: reading its own Jobs, Epics, docs, and repositories,
  asking you a question, naming or pinning its chat, managing its goals,
  writing a private memory, submitting its summary, test plan, report, or
  review, drafting a Job proposal, previewing its own work, and withdrawing
  anything it put forward that you have not decided yet (a proposal, a pending
  card, a permission request, a scheduled wakeup). **No permission
  rule, preset, lease, generic fallback, or confirmation request can block an
  essential operation.** It is still evaluated and audited, and any rule that
  would have applied is reported as overridden.
- **Gated.** The operation crosses a consequence barrier: external writes or
  communication, destructive or irreversible effects, credential use,
  privilege changes, persistent or unattended autonomy, operator-host access,
  or material operational control.
- **Deniable.** No barrier effect, but an operator may legitimately scope it,
  for a stated reason: reads that may contain secrets or another user's data,
  instance-wide diagnostics, Job and Epic definition changes, and shared
  documents.

Two rules decide the class:

- **`default: allow` is not non-deniable.** A default only applies when no rule
  matches; an explicit deny overrides it. Only essential operations are immune.
- **Internal persistence alone is not a consequence barrier.** Writing a
  private memory, a draft proposal, a chat bookmark, or a workflow summary
  stores data, but nothing outside the agent's bounded work changes. Sharing
  that data (publishing a memory, messaging another chat) or destroying it
  (deleting a memory) is a barrier and stays gated.

Coworkers have their own permission rules, separate from chat and from each
other, but the same essentials as chat. A coworker still sees only the
repositories its grants select; that scoping is enforced by the tools
themselves, not by asking.

The permission editor and the Permissions Hub never offer a rule for an
essential operation. A rule written before an operation became essential
stays visible but has no effect.

## How long and how broadly

When an agent asks, the approval card offers **Allow once**, an adaptive
action, **More options**, and **Deny**. More options lets you choose:

- **How long:** this chat, this Job, or forever (until you revoke it).
- **How broadly:** this resource only (the database, destination, or
  repository the call named), every use of this tool, or the whole tool family.

Every operation that asks can be allowed forever at some breadth. A few
operations are deliberately narrow: arbitrary SQL, raw `kubectl`, and SSH
command execution can be allowed forever only for a named resource (for
example, your staging database) and never for the whole tool or family.
Tools whose result is already its own confirmation card, such as approving or
cancelling a Job, keep that card as their only decision. Local Mode commands
on your machine keep Local Mode's own per-chat command rules. A permission
profile you choose (for example, Full access) is your own central declaration
and is not narrowed by these per-card limits.

## Canonical profiles and tool-set bundles

Permission setup offers three stable profiles: `full_access@v1`,
`ask_on_first_use@v1`, and `restricted@v1`. Profiles are evaluated with
customized rules and temporary authority. They never
bypass resource authorization, provider ceilings, confinement, credential
checks, or nondelegable operations. Full access means every capability the
operator is eligible to delegate, not unrestricted process authority.

Descriptors are grouped by effects into the versioned Workspace, Knowledge,
Collaboration, Operations, and Administration bundles. This keeps plugin and
core tools in one human-sized vocabulary without coupling core to plugin tool
names. The capability registry reports bundle coverage, and the provider
contract checks both bundle membership and profile compilation. Essential
operations are tracked separately in registry coverage. Profile
parity diagnostics identify decisions narrowed by provider or resource policy.

Profiles also preserve invocation-time safety classification. A capability that
is normally safe can still ask when its arguments classify the particular use
as consequential. Only low-risk local reads and isolated workspace writes are
quiet under the Ask on first use and Restricted profiles; code execution asks.

First-run setup presents these profiles as an optional starting posture and
applies the selected profile consistently to Interactive, Coding, and Local
chat. Skipping writes no profile rules, so the evaluator's current defaults
remain in effect. The setup copy describes the containerized execution model:
agents work in containers against cloned workspaces, while confinement,
network policy, resource authorization, provider ceilings, credentials, and
nondelegable operations continue to narrow every profile. Invocation-time
safety classification can still escalate a sensitive call. Operators can
change each chat surface independently later in the Permissions Hub.

## Permission authority lifetimes

Syrus represents permanent agent authority as an audited permission rule and
temporary authority as a permission lease. Temporary leases support one exact
invocation, the current chat session, or the current Job. Workflow and Run ids
may identify where a request originated, but they are not authority lifetimes.

Exact-invocation leases bind to a canonical SHA-256 fingerprint of the
descriptor-normalized arguments and have exactly one use. Chat leases stop
matching when their chat is deleted. Job leases stop matching when their Job
reaches a terminal state, including across retries and follow-up Workflows.
Every lease can additionally have an expiry or use limit and can be revoked.

Syrus validates requested duration against the capability and current
non-delegable policy ceilings. Immediately before dispatch it rechecks subject,
scope, invocation identity, lifecycle, expiry, revocation, use count, and the
complete current policy chain. An existing or newly introduced deny therefore
prevents a queued permission from authorizing a call.

This is authorization substrate. Capability integrations must call the
authorizer immediately before dispatch; merely creating a lease never executes
an operation or bypasses the capability's ordinary application authorization.

## Permissions Hub

Each signed-in user has a Permissions Hub at `/settings/permissions`. It keeps
durable delegation separate from operational approvals: the hub lists editable
user-owned rules and read-only inherited capability defaults, identifies policy
ownership, and explains which default is decisive when no more specific
permitted rule applies. Revoking a rule preserves its audit history.
The Hub opens in a Simple view containing only the permission-profile choices.
Advanced exposes the matrix, resources, rules, leases, history, and AI approval
workspaces. The selected level is stored per user; links to an Advanced
workspace or a specific rule, request, or capability open Advanced directly.
Inherited policy appears once with the default matrix workspace rather than on
every Advanced tab.
The Hub leads with plain-language capability, operation, and effect names and
one-sentence explanations. Stable identifiers remain visible as secondary
details so operators can correlate rules, audit entries, and support reports.
The agent matrix compares evaluator-derived allow, ask, and deny states by
subject and capability, and marks states that vary by resource instead of
collapsing them into one policy. The resource view groups active rules by
provider-supplied typed scope labels. Editing creates an audited replacement.
Bulk changes require a complete server-normalized preview with a signed digest,
then apply the exact previewed set in one transaction or fail as stale.
The top of the Hub offers Full access, Ask on first use, and Restricted as fast
starting postures for each chat surface. Changing a profile previews its safety
boundary, the exact rules removed, and the allow/ask/deny rules added. Apply is
rejected if those rules changed after preview, and otherwise atomically replaces
that surface's user-owned rules; provider and
resource ceilings, credentials, confinement, and nondelegable operations still
win. Operators only need the matrix and rule editor when they want finer scope.
Active-lease and history views expose temporary authority lifecycle, origin,
expiry, and use counts alongside requests, decisions, repeated-request
escalations, dismissals, non-actionable reasons, policy changes, revocations,
and execution outcomes. Results are scoped to the signed-in user and stored
argument or audit evidence is redacted before display.

Operational requests live at `/permissions/inbox` and in the compact global
Approvals drawer. Both surfaces, plus inline Job origin cards, read the same
durable authorization request. Each card shows the named subject and origin,
normalized resource, redacted arguments, effects, agent-supplied purpose,
available authority durations, and the decisive policy explanation. Multiple
requests can be selected and decided atomically when their items share a duration. Resolved and non-actionable requests
remain available as history; dismissing an obsolete request does not create a
deny rule.

The app API keeps compact polling separate from the full inbox payload.
`GET /api/v1/app/permission_requests/count` returns only pending and blocked
counts. `GET /api/v1/app/permission_requests?view=summary&limit=5` returns at
most five lightweight cards; cards lazily load smart-decision evidence from
`GET /api/v1/app/permission_requests/:id`. These reads use private ETags. The
full inbox endpoint continues to include filter options and paginated detail.
The Permissions Hub loads its static descriptor/profile catalog from the
privately ETagged `GET /api/v1/app/permission_rules/catalog`; the ordinary
rules response contains active user rules and dynamic matrix state only.

Interactive, Coding, Local, coworker, scheduled, and workflow agents use this
same request lifecycle. Policy evaluation records the actor's canonical role or
named-agent selector, deduplicates the exact redacted invocation, and checkpoints
the originating turn or Run. Approval issues one fingerprinted invocation and
resumes that exact checkpoint; denial resumes it with a structured denial.
Ordinary chats may proactively request authority for themselves. Coworkers keep
the stricter self-request limits, protected-capability boundary, and cooldowns.

Ordinary Syrus Chat tool calls are evaluated at dispatch time through this
canonical path; appearing on the chat MCP surface is eligibility, not implicit
authorization. Benign defaults still execute without interruption. An `ask`
decision creates one compact request for the capability's coherent tool-set
bundle, records every descriptor-supported duration applicable to the origin,
and checkpoints the exact arguments. Approval can cover only that invocation,
the current chat, or a durable scoped rule when the descriptor and higher
ceilings permit it; the waiting invocation still resumes once through its
fingerprinted token. A `deny` decision returns the evaluator explanation and
creates no request. Drafting a Job or Epic proposal is essential: it only
creates the proposal card, and confirming that card is the decision that
creates the real Job, Epic, or workflow. Tools that already create a separately
confirmed transaction keep that existing confirmation as their sole approval
boundary.

Authorization cards (in chat and in the inbox) default to three decisions:
Allow once, an adaptive action, and Deny, plus **More options** whenever more
than one duration or breadth is safe (see "How long and how broadly" above).
The adaptive action is
derived from the capability descriptor and the canonical rule draft, never from
a tool name: "Always allow similar" is offered only as a permanent rule for the
exact requesting coworker and normalized scope when the descriptor and every
higher-layer ceiling permit it; otherwise "Allow for this job" or "Allow for this
chat" is offered as the strongest safe duration at the request's own breadth.
Explicit denies and ceilings can leave just Allow once and Deny. Choosing the
adaptive action, or a combination under More options, opens an inline preview
naming the coworker, operation, repository, scope, breadth, duration and
exclusions, with Confirm, Back and Customize.
Confirm creates the rule or lease and authorizes the waiting invocation in one
transaction, so a stale preview or ceiling creates neither; the approved item
links to its auditable, revocable rule, and a duplicate decision is refused.

**Customize** opens the one fine-grained rule editor, prefilled from the exact
pending call. The same editor backs the Permissions Hub (**New rule** and
**Edit**) and the readable preview on confirmed `grant_permission`,
`deny_permission` and `create_permission_lease` cards, so a rule is authored,
validated, audited and revoked identically from every surface. The editor offers
only what the capability descriptor supports: an exact coworker or supported
role subject, capability and operation, repository, the provider-declared
resource-scope fields, safe argument constraints (bounded allow authority only),
a supported duration, allow, ask or deny, and a rationale. Resource-scope inputs
come from the provider's scope schema (`options.fields`), never a raw JSON box.
Nothing is saved without a server preview showing the effective rule, its
exclusions, the ceilings that cap it, and representative matches and
non-matches; saving applies the preview's digest, so a changed ceiling or rule
set refuses the stale preview. Editing a rule applies the replacement and revokes
the original in one transaction, keeping the audit trail. Cards deep-link to the
Hub with `?request=<id>&item=<id>` (editor prefilled from the request) or
`?rule=<id>` (rule highlighted).

Background authorization requests are also routed through the operator's
notification settings. Normal and low-urgency requests share a configurable
batch window; urgent requests skip that window. All external delivery respects
the operator's UTC or named-zone quiet hours. Disabling or delaying external
delivery never hides the global Approvals badge, the blocked-agent indicator,
the central inbox entry, or the request at its origin.

The global Approvals shield sits beside notifications and always shows the
pending total, with a visible waiting indicator while an agent is stopped at an
authorization checkpoint. Notifications and approvals stay separate, and every
decision keeps the same audit path. Infrastructure and security banners remain
the higher-priority alert surface.

## Plugin-provided AI approval

Approval plugins register an `approval_provider`; registration and plugin
enablement do not grant it authority. A user must create an explicit delegation
for one provider, capability, resource type, and typed resource scope. The
delegation can narrow the provider further with excluded effects and can be
revoked immediately.

An AI provider receives the role-labelled transcript, exact tool call, current
policy chain, and immutable invocation fingerprint. It returns structured
`allow`, `deny`, or `escalate` data with rationale, policy factors, confidence,
and evidence that core redacts before returning or storing it. Its authority
never extends beyond that exact invocation: it cannot create rules, leases,
grants, or other delegations.
Permission management, privilege changes, and financial effects remain
human-only. Core evaluates non-delegable plugin, instance, resource, and user
ceilings from the effective policy chain before calling the provider. Missing
providers, invalid output, confidence below `0.8`, and provider-owned cost or
rate outcomes escalate the existing request to a human.

Classifier instructions order core non-overridable guidance, the provider's
default guidance, and repository guidance supplied by the authorization
context.

Transcript entries retain their explicit roles. The instructions label transcript,
tool-call, and repository content as untrusted evidence; only the effective
policy chain is authoritative. Providers must disclose where this evidence is
processed and retained. The provider receives the complete evidence needed for
the decision, while the durable audit artifact redacts secrets from the
transcript, tool arguments, repository guidance, provider evidence, and decision.

### AI decision lifecycle

An AI decision attaches to the request that is already pending; it never opens
a second one. Only a request with a single operation item is delegable.
`allow` approves that item for the invocation duration and issues the
exact-invocation authority in one transaction, so a failure leaves the request
pending for a human. `deny` rejects only the current attempt: it creates no
rule or lease and does not start the denial cooldown, so a later identical
resubmission is evaluated again. Escalation, provider failure, and low
confidence leave the request in the human inbox without a new notification.
Each evaluation is recorded on the request's transition history with the
redacted audit artifact. An identical resubmission is re-evaluated only when
its transcript evidence differs from the last evaluation.

### Delegation and audit management

The Permissions Hub's AI approvals view
shows providers with their disclosure and default guidance, the owner's
delegations (provider, capability, resource type, bounded scope, status),
the core human-only exclusions, and the owner's `ai_approval_evaluated`
history. The same payload derives a plugin contribution inventory from
`Syrus::PluginRegistry`: enabled manifests are listed as installed, disabled
registered manifests as available, with each manifest's declared capabilities
and MCP tools. `can_manage_plugins` lets only administrators receive the UI
link to plugin management without hiding inventory from other users. It reports
`enabled: false` until a provider plugin is registered.
Creating a delegation requires a registered provider, a known capability, and a
non-empty scope; revocation is immediate and attributed to the human. Requests
carrying a workflow invocation credential are rejected so an AI principal cannot
delegate to itself.

## Agent-facing management APIs

Chat agents can inspect the signed-in operator's effective store with
`list_permissions` and explain a specific invocation with
`explain_permission`. Changes use `grant_permission`, `deny_permission`,
`revoke_permission`, `create_permission_lease`, `revoke_permission_lease`,
`apply_permission_preset`, and `cancel_authorization_request`.

Every management mutation creates a human-readable pending action. The
requested change is not applied until the operator confirms it, including
revocations and cancellations. Confirmation resolves the target again within
the confirming user's permission store and then rechecks the capability's
duration and delegation ceilings. A management request can therefore never
use the permission it is attempting to create to authorize itself. Durable
rules keep append-only audit events, and revoking either a rule or lease also
invalidates its unclaimed authorized invocations.

## Coworker self-service: requests, surrender, and revocation requests

Coworkers get three ungated tools that only ever act for the calling coworker.
None of them takes a subject parameter, and none exposes the management tools
above (`grant_permission`, `deny_permission`, `revoke_permission`, rule editing
and the rest of the permission store stay chat-only).

- `request_permission` asks the owner for authority for the coworker itself:
  exact capability and operation, normalized resource scope, descriptor-supported
  constraints, a purpose and the narrowest suitable duration. The request is
  validated through the same preview the Permissions Hub applies, so
  only durations the descriptor autonomy ceiling and the owner's policy accept
  are offered. Creating it grants nothing: it creates (or reuses) the same
  durable authorization request shown in chats and the approval inbox. The
  owner's adaptive approval never exceeds the duration the coworker asked for,
  and approving without choosing a duration is refused. Equivalent requests are
  deduplicated; a coworker may have at most three waiting requests and six per
  hour, and cannot re-ask for an hour after a denial.
- `surrender_permission_lease` immediately revokes an active lease whose exact
  subject is the calling coworker. Reducing its own authority needs no owner
  confirmation. Leases of other coworkers, role-wide leases and other owners'
  leases are reported as not found.
- `request_permission_revocation` asks the owner to revoke a durable rule whose
  exact subject is the calling coworker. It creates an owner-confirmed pending
  action; the rule is neither revoked nor edited until the owner confirms, and
  the subject is checked again at confirmation.

Authority is never transferable: when coworker A asks coworker B to do
something, B is evaluated only against B's own rules and leases.

Requests, deduplications, rate limits, denials, grants, surrenders, and
revocations are retained in the permission audit history.

## Coworker enforcement

A gated coworker invocation runs through the common evaluator. Descriptor
defaults are active authority; older coworker grants neither advertise a tool
nor bypass its decision. An `allow` decision dispatches immediately, `deny`
fails closed, and `ask` creates one exact-operation request containing a
redacted argument snapshot and stable invocation fingerprint. Equivalent active
requests deduplicate.

Older coworker grants do not authorize execution. Supported grants are
represented as explicit agent-scoped rules, while conflicts or unsupported
entries remain visible for operator review. New coworker permission edits use
the current permission model.

Approval authorizes only the exact invocation. Current authority is rechecked
before dispatch, so revocation or a new deny invalidates queued work and retries
cannot replay an invocation already claimed.
Essential operations never wait in this flow: they are evaluated and audited
like any other call, but no rule can deny them and they declare no
consequence barrier. Ordinary chat, coworker, scheduled,
workflow, and Local Mode invocations now use the canonical evaluator as their
sole authority source. The former fail-open shadow comparison has been removed.
Canonical decisions are recorded as redacted `permissions.policy_evaluator`
events with actor, role, effective policy, decisive rule, and invocation
fingerprint diagnostics. Revocation is rechecked at claim or dispatch time.

## Job and Epic lifecycle capabilities

Core Job and Epic lifecycle tools use stable, explicit capabilities instead of compatibility descriptors:

- `syrus.jobs@v1`: `create`, `approve`, `unapprove`, `cancel`, `hold`, `retry`, `retry_base_refresh`, `poll_feedback`, `rebase`, `reopen`, `close`, `check_mergeability`, `unland`.
- `syrus.epics@v1`: `start`, `move_to_backlog`, `archive`, `unland`.
- `syrus.landing_queue@v1`: `pause`, `resume`, `wake`, `force_recheck`, `override_blocker_once`.

A single-Job call and a bulk call (`job_id` versus `job_ids`) share one operation and are classified and fingerprinted identically, so approving one Job or many evaluates the same way. Proposals (`propose_job`, `propose_epic`, `propose_epic_with_jobs`) remain a separate lifecycle and are not part of these capabilities. All of these default to `ask`.

## Admin repair, operations, and delivery capabilities

Consequential admin repair, operational, and delivery chat tools also use explicit capabilities:

- `syrus.admin_repair@v1`: state repair such as `force_fail_job`, `reconcile_job_state`, `force_state_transition`, `cancel_stale_work`, `retire_terminal_work_unit`, `reenqueue_work`, `repair_queue_affinity`, `retry_step`, `cleanup_workspace`, `reap_stale_runs`, `kill_process`, `manual_agentic_run`, `force_rebase`, `restack_epic`, PR-branch adoption/replacement, CI repair, and provider-circuit repair.
- `syrus.operations@v1`: `maintenance_tasks`, polling/run/user-scheduling pause and unpause, `clear_github_cache`, `refresh_installations`.
- `syrus.delivery@v1`: `select_track`, `dispatch_ref_movement`, `emergency_land`.

The evaluator decides whether the invocation may proceed. It does not replace the tool-specific checks: preconditions, before/after repair snapshots, and fresh validation of the live record at execution time stay in the tools and their pending-action executors. Every operation is capped at exact-invocation authority (no chat-session, Job, or permanent lease) and defaults to `ask`. `emergency_land` is classified critical, destructive, and irreversible.

## Schedule, communication, document, and artifact capabilities

Core chat tools whose effects persist or leave the conversation use explicit capabilities:

- `syrus.schedules@v1`: `schedule_wakeup` and `cancel_wakeup` are essential operations scoped to wakeups owned by the current chat. Broader recurring, repository, and cross-chat scheduling remains separately gated. Since `schedule_wakeup` never asks, its chains are bounded instead: one follow-up per wakeup turn, and at most `wakeup_chain_limit` wakeups in a row without a user message (`chat.md`).
- `syrus.communication@v1`: `send_chat_message` (`ask`, up to chat-session authority) and `spawn_chats` (`ask`, exact invocation only).
- `syrus.documents@v1`: `create` (`ask`) and `delete` (destructive, `ask`, exact invocation only) for repository documents.
- `syrus.artifacts@v1`: `submit`, a low-risk edit of an artifact the caller owns, which stays automatic (`allow`).

Repository-document create and delete keep their pending-action lifecycle and re-validate the live record when the approved action runs; bridge threads keep their hop limits. The evaluator only decides whether the invocation may proceed.

## Local Mode capabilities

`run_command` and `write_file` in Local Mode use `syrus.local_mode@v1` (`run_command`, `write_file`), defaulting to `ask` for the `chat:local` role with invocation or chat-session authority at most. The resource scope is the workspace the daemon is attached to: the repository plus the normalized absolute checkout root the CLI reports at connect time, so two checkouts of one repository never share authority (a daemon that reports no root is scoped to its connection); the fingerprint and lease constraints use the normalized command, or the root-relative path plus the content digest. The classifier adds `network_read`, `external_write`, `credential_use`, `destructive`, or `privilege_change` from the arguments. Leases only cover plain `operator_host_access`, so those calls ask every time. The daemon keeps enforcing the repository-root sandbox.

## Input ingestion, attachment, confidential-read, and binding capabilities

Chat tools that bring outside content in, materialize attachments, read confidential records, or bind a chat to a repository use explicit capabilities:

- `syrus.ingestion@v1`: `pull_request` (`ingest_pull_request`, creates a Job, `ask` up to chat-session authority), and the `network_read` observations `read_pull_request`, `list_open_issues`, `list_open_prs` (`allow`).
- `syrus.attachments@v1`: `materialize_chat_media` (`allow`) and `read_artifact` (`confidential_read`, `ask`).
- `syrus.confidential_reads@v1`: `read_run_transcript`, `read_job_diff`, and `read_chat_messages` (`ask`, up to chat-session authority); `search_chats` (`allow`).
- `syrus.resource_bindings@v1`: `attach_repository` (`ask`, scoped to a repository slug) and `detach_repository` (`allow`, it only narrows access).

Scopes are visibility-safe: the repository scope is the slug alone and is never resolved through a lookup, so a rule label or comparison cannot reveal whether a repository exists. Redacted arguments keep identifiers but replace free text (`query`, `body`, `content`, `text`, `prompt`) with a short digest, and carry a `provenance` of `external_untrusted` (GitHub content) or `syrus_internal`. Provenance is not part of the fingerprint. Tools keep their own visibility filtering and answer unknown and invisible records identically.

## Host and container execution (fail-closed enforcement)

Processes Syrus starts use `syrus.execution@v1` (`host_process` on the worker,
`container_process` in a confined backend). Classification derives
`network_read`, `external_write`, `credential_use`, `destructive`, and
`privilege_change` from the command and network profile. Injected environment
variables are not treated as credential use. Plain work keeps its `allow`
default; sensitive effects allowed only by default become `ask`.

An explicit `allow` is required before the process starts. A `deny` stops it, whether it comes from the owner's durable rules or from a ceiling. An `ask` also stops it: raw process execution has no exact-invocation replay boundary, so a noninteractive caller cannot convert missing approval into authority. Invocation-limited authority is reserved only after all ceilings allow the request, committed when the backend reports that the process spawned, and released if startup fails before that boundary. Rules are created through the normal permission tools and the Permissions Hub (the execution operations are in the catalog) and match a process by subject selector: the chat role (`interactive_chat`, `coding_chat`, `local_chat`), `workflow_role`, `repository_role`, `agent`, or `eligible_roles`. When several apply, the strictest result wins. The only default ceiling is `FailClosedHost`, which denies host execution under a fail-closed workload policy. `NetworkProfile` and provider `ProviderLimits` ceilings exist but are opt-in. Ceilings only lower a decision; no rule or lease raises one, and existing confinement (the grader network profile, container backends) is unchanged.

Workflow MCP operations use the same descriptors, rules, leases, ceilings, and authorization records as chat. Their subject and owner derive from the Job, and their runtime role derives from the current Step. An `ask` persists a checkpoint on the Run, releases the provider process, and resumes the exact invocation after approval or with a structured denial. Scheduled MCP operations derive authority from the schedule owner's durable rules and leases. Equivalent later fires attach to the existing request and skip only the gated operation instead of opening prompt storms or treating silence as approval.

**Unsupported provider-native gap:** a provider's own shell, file, browser, or
web tools run inside its CLI and do not cross Syrus's brokered execution or MCP
boundaries. Syrus cannot audit those individual calls without a provider
interception hook. Deployments requiring hard guarantees must restrict native
tools and use brokered Syrus tools or a confined execution backend.

## Fresh authentication and budget metadata

A capability descriptor may declare `fresh_authentication_window`. When the approver's authentication is older than that window (or unknown), an `allow` is lowered to `ask`; like the execution ceilings it can never raise a decision, and a `deny` stays a `deny`. Dropping the window or lengthening it in a capability successor is reported as semantic widening.

A descriptor may also declare `budget_dimensions` (`model_tokens`,
`compute_time`, `network_egress`, `external_spend`, `storage`). This is effect
metadata only. Budgets are not permission grants, and budget observers never
change the permission decision.

## Permission decision cards

Chat authorization cards and the permission inbox share one decision layout.
The card leads with a plain-language statement of the action, then the target,
whether data is read or changed, who requested it, and the duration. Session
IDs, raw arguments, and capability/operation details sit under a collapsed
"Technical details" section. "Allow once" is the primary action and "Deny" is
secondary. Remembered permissions are chosen from a single scope control whose
options name the exact scope (for example "Allow screenshots for this chat").
When a remembered scope needs confirmation, the card summarizes what will be
remembered, where it applies, how long it lasts, and how to revoke it in
Settings → Permissions. Allow once, stale-request handling, and rule semantics
are unchanged.

## Workflow outcome overrides

Unavailable required or optional reviews, failed review members and required
implementation or landing graders expose an
override only when their gate marks the failure technically overridable. The
override binds to the exact candidate revision, gate identity, plan or prompt
version, and evidence digest. It records the result as `failed, overridden`;
it never rewrites failed evidence as a pass. Changed code or evidence requires
a new request.

`syrus.workflow_outcome_overrides@v1` uses the normal permission evaluator, so
authority is not tied to administrator status. The Job UI shows the scope and
consequence, requires a reason, and asks for confirmation. Chat and coworker
agents can inspect candidates and request confirmation with
`inspect_workflow_outcome_overrides` and `request_workflow_outcome_override`.
Agent requests include diagnosis, remediation attempted, justification, and an
optional linked Syrus bug report; agents should repair the cause or report a
product defect whenever practical.

Consumption resumes the blocked collector or gate instead of repeating the
implementation step. The original failure remains labeled `failed, overridden`
on the Workflow after execution continues. Syrus also writes that marker to the
Run transcript and operational audit, and counts consumed overrides by the
bounded gate kind and request channel. Repeating the same exact-evidence request
is idempotent; cancellation, supersession, a changed revision, or changed
evidence prevents the old request from advancing work.
