# Workflow Steps

Each Syrus workflow is a chain of agentic or non-agentic steps. The sections
below describe behavior that repository agents and operators can configure or
observe. Internal placement, failure-reporting, recovery, and audit mechanics
are documented in the [workflow-step architecture reference](../../docs/engineering/architecture/workflow-steps.md).

## Review actions

On a Job with a pull request, copy the PR link, edit diff preferences, poll
for feedback or check mergeability. Recheck pending or failing checks on the
current head. Rebase may cancel active work. Retry ingestion for a blocked
external PR. With browser support enabled and visual review configured, run a
visual review or compare existing screenshots.

After a failure, review the named graders and source revision before rerunning
them. Push commits includes unfinished edits. If the remote branch diverged,
choose whether to replace it or discard the workflow output. A one-time
landing override requires a reason and cannot replace missing approval.

## Feedback actions

Select a pending comment to apply its instructions, replace them with edited
instructions, or ignore it. Retry a failed attempt to reuse its previous
instructions, including any replacement. Applying, replacing or retrying
feedback starts work and can consume additional compute.

## Run actions

Select a specific Run in the Job’s Workflows tab to copy its identifier or
transcript, download available diffs, or inspect recorded failure information.
Stop and diagnose apply to active work. Resume and retry depend on the
session, workspace and current failed Step. A retry can consume additional
compute. Review the named recovery before confirming. If the target changes,
select it again.

## Setup steps

### prepare

Non-agentic. Runs the commands from `.syrus.yml` `prepare:` (or auto-detected from lockfiles) in the cloned workspace. Explicit commands hard-fail on error; auto-detected commands soft-fail with a warning so a wrong guess doesn't block the first run. Per-timeout: 10 minutes per command.

A command that **fails** gets one retry before it counts; a command that **times
out** does not (it is genuinely too slow, and a second attempt would spend the
full timeout again). Setup commands are idempotent, and install failures are
frequently ordering or network noise rather than a broken manifest: `bundle
install --jobs 4` can start building a gem's native extension before the gem
that extension needs *at build time* has finished installing, and the identical
command then succeeds because the first attempt left the missing gem behind.
A genuinely broken manifest still fails, one attempt later. The recorded
`prepare_failure` is always the final attempt.

A `prepare` failure inside a **landing** workflow is also treated as transient
by `LandingFailureHandler`: the workflow never reached a grader, so nothing
about the change was rejected — the environment failed to build. The Job keeps
its approval and the landing queue retries, rather than reverting to
`implemented` and making an operator re-approve work that was never judged.

Present in: `initial`, `pr_comment`, `chat_feedback`, `ci_failure`, `retry`, `auto_merge`, `landing_validation`, `merge_train_validation`, `external_pr_merge`, `merge_train`, `coding_handoff`, `skill`, `main_branch_repair`.

**Empty/uninitialized remotes.** `WorkflowWorkspace#clone_and_checkout` (called at the start of `prepare`) auto-recovers when a freshly-created GitHub repository has zero branches — for example, when GitHub hasn't finished async-provisioning its auto-init commit yet, or auto-init was disabled. When the branch-scoped clone fails, Syrus checks whether the remote genuinely has no branches at all (`git ls-remote --heads`); if so, it clones the empty repository, creates the configured default branch locally with a minimal initial commit, and pushes it before continuing. A log line in the Run transcript notes when this happened. Any other clone failure — most commonly a `default_branch` that doesn't match what's actually on GitHub — still fails the step as before.

**Plugin detection.** Right alongside `RepoPrepPlan.for`, `prepare` also runs `RepoPluginDetector.for(workspace.path)` against the freshly-cloned workspace and records the result as the `detected_plugins` Workflow artifact (`workflow.set_artifact!("detected_plugins", [...])`, readable back via `workflow.detected_plugins`) — the union of enabled Ecosystem language-support declarations and `:preview_provider` matches, e.g. `["ruby", "syrus-rails", "javascript"]`. Computed fresh every Run rather than cached on `Repository`, so a repo's language mix never goes stale. Any later Step in the same Run can read `workflow.detected_plugins` instead of re-deriving file-existence checks. The Job/Workflow detail page renders it as a "Detected: …" line on the workflow card. See `docs/engineering/conventions/plugins/authoring.md` for the capability contract.

## Agentic implementation steps

Each Workflow stores a concrete `agent_provider` when Syrus creates it.
Retries normally keep that provider. If an agent hits a usage, rate, turn,
or context limit, Syrus can retry the failed Step once on a healthy alternate
allowed by its routing rules. For a transient provider failure, Syrus first
tries to resume an available session, then tries a fresh session before
switching. A switch starts a fresh session in the same Workflow, leaves the
Workflow's provider setting intact and never increases the turn budget.

For a recognized Syrus code defect, automatic recovery waits until the
running revision differs from the failed Run's revision. Missing revisions
and development builds cannot establish a change. Syrus retries once.
If the same defect recurs, another deployment does not grant another retry.
Unclassified application errors require operator review.

Each Job also has a future-workflow provider setting: `default` or any enabled
plugin-registered agent provider such as `claude`, `codex`, `muse`, or `agy`.
`default` resolves the current repository/user default at workflow creation
time; explicit values pin newly-created workflows for that Job to the selected
provider.
Operators can also manage ordered routing rules from the app surfaces that own
each scope: Agent Settings shows "My default routing", repository settings show
"My routing for this repository" with inherited user rules, and Job detail shows
"Routing for this job" with inherited repository/user rules plus the resolver
explanation for the provider that would be chosen for future work. Each surface
keeps disabled rules visible in their stable position, supports inline enablement
and complete-list reordering, and offers route-to-provider or hold-work actions.
Disabled rules are skipped and the first enabled matching rule wins. Hold actions
show their reason and manual, condition-based, or timed resumption policy; Job
detail also shows active holds and their next wake where applicable.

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

Operator-triggered retry-with-provider actions are one-shot overrides. They
create that retry or follow-up Workflow with the requested provider, but they do
not rewrite the Job's future-workflow provider setting or any existing Workflow
pin.

### implement

Agentic. The primary coding step: the agent reads the issue, explores the repo, writes code, and commits. Used in initial and retry workflows.

In `initial` and `retry` (and `respond` in the feedback workflows), the agent step is always a bare top-level step — it runs exactly once, unconditionally, regardless of whether adversarial review, visual review, or a grade loop are configured for the repository. The `adversarial_review`, `visual_review`, and grader retry loops that follow only decide whether (and how) that work gets revised; see the `adversarial_review` step and the `format`/`generate` section below.

The agent environment snapshot lists compiled TargetGraph prepare targets under
"Target prepare options". An implementation agent that discovers it needs a
project-specific environment can call the workflow MCP tool
`run_target_prepare(label:, reason:)` for one of those targets. This is an
explicit, audited request path only; it does not make Syrus infer
implementation scope up front, and root `prepare` remains the only automatic
pre-implementation setup step. Requests are recorded on
`Workflow#artifacts["target_prepare_requests"]`.

**No-change outcome:** When the agent runs successfully but produces no diff
(it correctly determined the requested work was already done), the step raises
`Steps::Base::NoChangesProduced`. The workflow fails as normal for audit
accuracy, but `propagate_fail_to_job!` detects this error class and closes the
Job with `closure_reason: "not_needed"` instead of marking it failed.
`not_needed` is a successful terminal outcome and satisfies downstream Job
dependencies automatically. The failed Run records
`agent_outcome: "no_changes_produced"` so the provider's own successful exit
does not read as a successful effect-producing step.

If the no-diff run instead matches the background-wait failure pattern — the
agent backgrounded or scheduled work, then ended the turn expecting a later
notification or `ScheduleWakeup` continuation — Syrus raises
`Steps::Base::AgentGaveUpWaiting` instead. That failure is classified as
`agent_gave_up_waiting` and retryable, and it does not close the Job as
`not_needed`; it means the agent misunderstood Step Run execution rather than
proving the requested work was already unnecessary.

**Cannot-proceed outcome:** When an agent verifies a concrete blocker that
cannot be fixed inside the current workflow step, it calls the workflow MCP
tool `report_cannot_proceed(reason:, details:, suggested_prompt:)`. Typical
examples are a required binary missing from the worker image, or task
instructions that require a service-side capability the workflow surface does
not expose.

Timeouts, read/connect/network/proxy failures, worker resource exhaustion,
dependency preparation failures caused by those conditions, and graders that
are merely slow or report no failing example are not permanent blockers. Syrus
classifies those reports with the existing run-failure classifier and resolves
the Step and Workflow as retryable failures, preserving the warning evidence
while allowing normal retry and backoff.

Retryable failures share one budget per step and error: a step whose rerun
fails with exactly the same error as the run before it is not rerun in place
again (a fresh workflow attempt follows), and after the same step has failed
with the same error four times on a Job, automatic retries stop and the Job
waits for an operator. Lost workers, rate and usage limits, and lost
workspaces are exempt, and so are outages of GitHub, the agent provider, or a
package registry: those are retried on a widening backoff (5, 10, then 20
minutes) for up to 90 minutes after the outage began.

For a verified permanent blocker, the tool records
`Workflow#artifacts["cannot_proceed"]`, creates a
high-severity `WorkflowWarning` with `kind: "agent_cannot_proceed"` and a
pre-filled "File a fix Job" prompt, and sets the parent Job's
`needs_attention_reason` to `agent_cannot_proceed`.

After the agent turn returns, Syrus marks the Run, Step, and Workflow
`blocked` rather than `failed`. Blocked Workflows are terminal for cleanup and
dashboard grouping, but they do not trigger the failed-workflow auto-retry
path. The Job remains open and attention-marked so an operator can review the
warning, answer the generated free-text question to resume the same run, file
follow-up work from it, or dismiss it. If nobody acts for three days and
nothing else is running on the Job, the Job moves from running to failed (still
marked `agent_cannot_proceed`), so it is listed with other Jobs that need an
operator instead of claiming to run; answering the question brings it back to
running, and Retry starts a fresh attempt. This preserves the
surface-then-promote discipline used by `workflow_warnings`: workflow agents
can surface the blocker and suggested fix, but they do not directly create
Jobs or GitHub issues.

**Timeout after commit:** If the agent subprocess times out after it already
created a commit, Syrus does a conservative partial-result check before failing
the step. A clean worktree, an intact branch history, a non-empty diff against
the step's starting SHA, and a non-empty diff against the workflow base are all
required. When those checks pass, the Run records `agent_diff`, `step_agent_diff`,
`head_sha`, and `base_sha`, marks the Step details with
`captured_after_agent_timeout`, publishes the normal Run checkpoint, and lets
downstream graders validate the committed result. Dirty worktrees, no-op commits,
or broken branch history still fail as normal.

**Provider usage-limit outcome:** If the provider reports exhausted usage, quota, credits, billing balance, or a daily/weekly/monthly/model limit, the run records `agent_outcome=provider_usage_limit` and failure classification `provider_usage_limit`. The provider circuit breaker opens immediately for the affected provider/model when known; if the model cannot be determined, Syrus fails closed at provider scope and shows that reason to the operator. When the provider reports a reset time, Syrus schedules the failed Run's auto-retry for five minutes after that reset; Codex structured usage reset windows are preferred over parsing log text, while provider text such as `resets 7am (America/New_York)` is parsed from the failure time. If no reset is known, Syrus uses the conservative provider-circuit backoff. The app projects current-user provider availability into chat and Job payloads: chats using the exhausted effective chat provider and Jobs using an unavailable agent provider show a warning with provider label, state, reason, retry/reset timing, evidence source, and observed time where available until the window expires/restores or the operator switches that chat/Job to another configured provider. Saving or clearing a changed agent credential refreshes availability for only the providers that consume it and wakes their blocked work immediately. Transient provider circuits use the non-red provider-unavailability treatment.

**Provider availability pause:** Before the first Run and between Steps,
`StepDispatcher` calls `ProviderAvailabilityPause`, which checks the Workflow's
pinned `agent_provider` against the current user's per-agent pause threshold.
Agent Settings stores these thresholds on the user; each provider defaults to
10%, and 0 disables the *proactive* remaining-usage-percent pause for that
provider. That threshold check is the only opt-in part: an actively broken
provider -- usage-exhausted, rate-limited, in an auth-error state, or with an
open circuit -- is always paused on, regardless of the threshold setting, so
setting a provider's threshold to 0 only stops Syrus from pausing early on low
remaining usage, not from pausing when the provider is already provably down.
When any of those conditions hold, Syrus records `pause_reason:
provider_availability` and schedules a recheck instead of creating the next
Run. Running steps finish first. Once a Workflow has started, the pause holds
only Steps that call the agent: deterministic Steps such as graders, the grader
collect, publishing, and landing keep running on a paused provider, and the
Workflow pauses when it reaches its next agentic Step -- but only if that Step
would really use the paused provider. When the owner's routing rules for the
Step (default rules included) name a fallback that is available, for example
"Claude first while Codex is under 25%", the Step runs on that fallback and the
Workflow keeps its own provider. The pause holds the Step only when routing has
nowhere else to send it: a single-provider route, every candidate unavailable,
an explicit provider choice for the Workflow, or a routing hold. Codex and
Claude rechecks refresh the usage snapshot when stale so Workflows resume
automatically once usage is above threshold. A Run that failed on a usage limit
holds its provider only until newer evidence for the same account (a usage probe
or a successful Run) shows it available again, not for the whole usage window.
A held Workflow that routing deliberately sent to another provider is not
relaunched while it waits: relaunching would route it the same way again.
Providers without a usage probe,
including Muse, still participate in credential/configuration checks and in
circuits opened by invocation failures. Operators can force a recheck or
"Resume anyway" from Agent Settings or the usage banner; the override is
per-user/per-provider and only suppresses pauses until newer provider evidence
arrives.

**Provider routing and availability failover:** `ProviderRouting::Resolver`
chooses ordered provider/model/effort candidates for a Workflow from explicit
Job pins, job-scoped routing rules, repository routing rules, user routing
rules, the user's own default provider (`User#agent_provider`), and the
hardcoded fallback, in that order. Routing rules are the only way to choose a
provider per repository; the old single-value repository/membership provider
settings were converted to default routing rules and removed. Within a rule
scope it evaluates rules by ascending `position` and stops
at the first match. Rule triggers are actual invocation kinds: chat roles and
agentic `Step::Kind` values, including plugin-provided step kinds. Workflow
trigger kind is evaluated as a condition only when workflow context is present.
A repository with no repository rules follows the user's rules. Workflow creation records the chosen
candidate in `agent_provider_routing_decision`, including a
`routing_resolution` payload with the matched rule, source scope, condition
results, and final action.
After choosing a provider, Syrus selects from that user's enabled accounts for
the provider. Disabled, uncredentialed, authentication-failed, rate-limited,
exhausted, and below-threshold accounts are skipped. Selection balances active
Workflows, remaining capacity, and optional account weights; when usage is
unknown it rotates fairly by weighted assignment history. The selected account
is pinned before the first Run and is retained by retries and resumable
sessions. An advanced rule candidate may set `account_id` to pin one account;
otherwise the candidate represents the whole provider pool. Account-specific
proactive thresholds override the provider default, and zero disables only
proactive pausing, not hard-unavailability checks.
When that action is a hold, Syrus also creates a durable
`ProviderRoutingHold` before workflow admission. The record captures the
matched rule and scope, condition evidence, operator-facing reason, resumption
mode, and next reevaluation time. `when_conditions_clear` holds are reconsidered
after provider evidence changes and on a bounded timer, `until_time` holds wake
at their configured time, and `manual` holds wait for an admin release. A wake
reruns the ordered rules from the most specific scope; the released hold rule
is treated as satisfied for that workflow so later rules can route it. Admin
releases and exceptional overrides require a reason and retain the actor, time,
and release kind. Holds apply only at admission and never interrupt an existing
Run or provider process.
Usage conditions read the selected provider unless `usage.provider` names a
provider explicitly. They may match `usage.states` and numeric
`remaining_percent_less_than`, `remaining_percent_less_than_or_equal_to`,
`remaining_percent_greater_than`, or
`remaining_percent_greater_than_or_equal_to` predicates. The recorded condition
evidence includes the provider, state, remaining percentage, observation time,
and individual predicate results. Provider-availability change events bypass a
hold's timer dedupe entry so recovered usage is reconsidered immediately.
Job detail serializes the same resolver explanation so operators can see which
scope or rule selected the currently resolved provider without opening a run
artifact.
Before the first Run starts, `ProviderRouting::AvailabilitySelector` walks
that ordered candidate list and chooses the first one that is not exhausted,
rate-limited, in an auth-error state, or manually overridden -- this basic
"is it actually broken right now" check always applies, independent of any
per-provider setting. The proactive remaining-usage-percent threshold (the
`provider_availability_pause_thresholds` percentage described above) is the
one part of this that stays opt-in per provider: a candidate under that
threshold is skipped only when `provider_availability_pause_enabled?` is
true for it. A user who sets a provider's threshold to 0 disables the
proactive pause for that provider but does not lose the hard-unavailability
check. Automatic candidate changes record
`provider_failover_decision` on the Workflow artifacts, and app payloads project
that as `provider_failover` on Job detail, dashboard rows, repository Job rows,
compact Job payloads, and Workflow cards. The payload includes original and
selected provider labels, automatic vs operator mode, reason, decision time, and
an unavailable-provider evidence summary when available. Explicit Job provider
pins remain the most specific resolver input, so they are not overridden by
user/repository routing rules. Chat providers are not switched by workflow
routing or by `SwitchChatProviderJob`.

Operators edit default routing rules from the credentials/account settings
surfaces and repository-specific rules from the Automation section of repository
settings. Account rules apply to Jobs that use the user's defaults; repository
rules override matching account rules for that repository and are gated by the
same repository-admin permissions as other repository automation settings.

Agent Settings also manages multiple subscriptions for one provider. Each
subscription has an optional label, independent credentials and health, an
enabled state, an exhaustion threshold, and a routing weight. Disabling an
account prevents new assignments without removing its history. Routing rules
may leave account selection automatic or pin an enabled account by its opaque
identifier; active resumable sessions and Workflows prevent account removal.
Job detail surfaces can also edit Job-scoped overrides, gated by the same write
permission used for Job mutation actions. The app API exposes scoped
collections at
`/api/v1/app/credentials/provider_routing_rules`,
`/api/v1/app/repositories/:repository_id/provider_routing_rules`, and
`/api/v1/app/jobs/:job_id/provider_routing_rules`; each collection supports
CRUD plus a `PATCH .../reorder` action that updates every position in that
one scope atomically. Repository and Job payloads include inherited rule
context so an editor can show the account defaults, and for Jobs the
repository overrides, that would apply underneath the current scope.

Chat agents use `read_provider_routing_rules` for the same ordered scoped
state, inherited rules, registry choices, active holds, and a revision
fingerprint. `explain_provider_routing` traces Job, repository, and user scope
precedence with disabled skips and condition evidence, and calls out an
explicit Job provider pin before reporting the winning route or hold.
`mutate_provider_routing_rules` accepts create, update, enable/disable, delete,
and reorder operations as one batch. It previews and validates the complete
state against the supplied revision, then creates a human-readable pending
action; the batch is checked again and applied transactionally only after the
operator confirms it. User scope always means the current chat user, so these
tools never accept an arbitrary user id.

Rules are owned by a user even when they are scoped to a repository or a Job.
Within each user, repository, or Job scope they have an explicit `position`;
the resolver walks rules in order and uses the first matching rule, with
Job-scoped rules before repository-scoped rules and repository-scoped rules
before user-scoped rules. Disabled rules keep their position and remain visible
through the API, but the resolver skips them; reorder requests must still name
every enabled and disabled rule in the scope exactly once. Existing `task_key` rows continue to work through a
legacy trigger shape, but new rules store a structured `trigger` for actual
agent invocations: agentic `Step::Kind` values or chat
`AgentRole::CHAT_ROLES`. The workflow-started-by (`workflow_trigger_kind`) condition, usage and budget predicates,
day/time windows, repository predicates, and Job metadata predicates live in
the structured `conditions` payload. Provider selection lives in the
structured `action` payload. Route actions use `type: route` with ordered
fallback provider triples (legacy actions that omit `type` remain route actions)
and reserve a weighted strategy for future load balancing. Review steps whose
`Step::Kind` entry declares `panel_capable` may instead use a panel action:

```json
{
  "type": "route",
  "strategy": "panel",
  "candidates": [
    { "provider": "claude", "model": "claude-sonnet-4-6" },
    { "provider": "codex", "effort_level": "high" }
  ],
  "consensus": "majority",
  "on_unavailable": "drop",
  "min_members": 1
}
```

Panels require at least two distinct members and apply to
`adversarial_review`, `security_review`, and `coworker_review`. Consensus may be `unanimous`,
`majority` (strictly more than half of non-skipped votes), or
`{"at_least": N}`. Unavailable members are evaluated with the normal provider
credential, availability, and circuit evidence. `drop` removes them and
recomputes count-based quorum, subject to `min_members`; `hold` defers admission
through the provider-routing hold path; and `fail` reports the panel as unable
to proceed. If fewer than `min_members` non-skipped verdicts remain, consensus
is `skipped`. The same policy is applied when a member becomes unavailable
during execution. An explicit provider policy refusal, unsupported model, or
equivalent permanent provider failure is recorded as member unavailability;
Syrus does not spend retries asking the same provider again.

An authorized outcome override may make one submitted negative member verdict
or unavailable-member result non-blocking. The override must match the exact
reviewed commit, panel member identity, and evidence digest. The original
verdict, critique, and provider failure remain in the panel artifact; the
collector records the override separately and uses its effective approval only
for consensus and gate advancement.

Required review gates share one immutable implementation-HEAD barrier. Panel
fanout completion only records that members were created; downstream mutation,
formatting, grading, summarization, PR publication, and later review steps wait
for every required panel's aggregate result on the same HEAD. If a required
review could not run, submit its result or capture evidence, an authorized
operator can use **Failed review overrides** beside retry on the failed Job.
The exception records a reason and skips only that review for that commit.
A request for changes does not qualify as an unavailable review.
If any review requests a repair, Syrus supersedes and cancels the old HEAD's
member and aggregate work, then rematerializes every required review gate for
the repaired HEAD while review budget remains. If the final permitted opinion
requests work, its successful repair still supersedes the old evidence, but
Syrus records a pending operator warning that the exact repaired HEAD was not
re-reviewed and continues through the remaining gates and pipeline. That
explicit per-gate, per-HEAD exhaustion record satisfies the barrier; the stale
verdict does not. Optional review gates remain outside this join and cannot
retroactively stop downstream work after it starts.

Review-panel members may optionally identify an authorized coworker target in
addition to their execution provider/model. This allows ordered named reviewers
and named panels without inferring identity from prompts or titles. A dedicated
`coworker_review` routing outcome requires every member to have a valid coworker
target and has no unnamed-provider fallback. Missing, paused, revoked,
unauthorized, or plugin-unavailable targets fail deterministically before the
reviewer is invoked.

`coworker_review` is a registered agentic Step with a dedicated verdict tool
and audit artifact. It cannot use a Job pin, default provider, hold, or unnamed
fallback; every candidate must resolve to an authorized coworker.

Panel resolutions are deliberately separate from the ordinary single-candidate
fallback path: `Resolver.call` and `AvailabilitySelector.call` reject them
rather than silently selecting the first available member. Panel-aware workflow
steps consume `Resolver.resolve` and `AvailabilitySelector.panel`; until such a
step owns execution, configuring a panel cannot degrade into one ordinary
reviewer run.

A `type: hold` action
is a terminal successful routing decision: broader scopes are not consulted and
the explanation contains the matched hold rather than presenting provider
exhaustion as a routing failure. A held workflow remains queued with no Run;
dispatch preserves the structured hold decision instead of substituting the
hardcoded provider fallback.
Candidate providers come from the enabled agent-provider plugin catalog,
model choices come from that provider's `.available_models`, and
`effort_level` can be left blank to use the provider default. A blank `model`
likewise runs the provider account's default model -- Claude and Codex pin
none of their own -- and the Run records the model the provider reported. Editor options
come from the same live registries: chat roles from `AgentRole`, agentic step
kinds from `Step::Kind` including plugin-provided entries, workflow-origin
conditions from `Workflow::TriggerKind`, and provider/model/effort data from
the provider catalog.

Direct Job creation and Job detail both expose the deeper job-level override.
Choosing a provider there writes the Job's `job_provider_setting`,
`agent_provider`, optional `model`, and optional `effort_level` directly; "Use
default routing" clears that explicit pin back to the routing resolver. Retry
with provider remains a one-shot workflow override and does not rewrite the
Job-level setting.

Planned execution capabilities are selected before the initial Workflow starts.
Direct Job APIs and chat proposal tools accept an explicit planned execution
override with `project_label`, `target_label`, `capabilities`, and `source`;
operator-provided overrides are recorded with source `operator`. Capabilities
are **declared, never inferred from the request text**. The chat proposal
tools require them (`propose_job` and every child of
`propose_epic_with_jobs`) and reject a call that omits them or passes empty
capabilities. Direct Job APIs accept them, and a Job created without them runs
on the repository's `.syrus.yml` project capabilities when it declares any and
the Linux default otherwise.

The only supported dimension is `os`, with `linux` and `macos` as its canonical
values. Ruby, Node, Chromium, Xcode, architecture, toolchains, simulators, and
other dependencies belong in repository preparation or target commands, not
worker admission capabilities. Any non-OS key is rejected before work is
persisted or dispatched.

Workflow agents also receive read-only lookup tools that are useful for
duplicate checks and local context gathering: `search_jobs`, `list_jobs`,
`list_open_prs`, `read_pr`, and `list_open_issues`. In workflow context these
tools are scoped to the current Run's repository through the Run context's
allowed repository IDs. They do not expose Jobs or GitHub data from other
repositories and do not add write capability.

`list_open_prs` accepts `state` (`open`, `closed`, or `merged`) and a bounded
`limit`. Each result includes the PR number, title, draft and mergeability
state, head/base refs, creation and update timestamps, plus `url`, `head_url`,
and `base_url` links suitable for opening the PR and its branch refs on GitHub.

### run_skill

Agentic. The `skill` workflow's equivalent of `implement`: resolves the Job's
`skill_name` via `Skills.for(repository:, name:)` (repo-local
`.syrus/skills/<name>/SKILL.md` override, else a built-in `Skills::` class),
renders the resolved definition's instructions with `skill_args` substituted
(`Skills::Renderer`, `{{key}}` placeholders — same convention as
`Prompts::ScheduledTask`), and invokes the agent. Records `skill_source`
(`repo_override`/`built_in`) and the resolved path/class onto the Run before
invoking the agent, so provenance is captured even for a no-diff run.

**No-change outcome:** identical to `implement` — a successful run with no
diff raises `Steps::Base::NoChangesProduced`, which `propagate_fail_to_job!`
turns into a `closure_reason: "not_needed"` Job closure instead of `:failed`.
This is the intended outcome for read-only skills (an `investigate` skill) and
purely operational skills that only report.

As with `implement`, a no-diff run that matches the background-wait failure
pattern raises `Steps::Base::AgentGaveUpWaiting` instead of
`Steps::Base::NoChangesProduced`, so it is visible as a retryable
`agent_gave_up_waiting` failure rather than a successful no-op skill.

`Steps::Summarize` treats `run_skill` the same as `implement` — it resumes the
agent session from whichever of the two ran, so `run_skill → summarize →
pr_open` composes exactly like `implement → summarize → pr_open`.

### investigate

Agentic. The `investigation` workflow's read-only exploration step: invokes
the agent with `Prompts::Investigation` (the operator's investigation prompt
plus the standard safety/context blocks). Unlike `implement`/`run_skill`,
`investigate` never calls `perform_agentic_change_step` and never commits,
captures a diff, or calls `raise_no_changes_produced!` — the same read-only
shape `AgentInsights::RunStep` uses. Success here is defined by the following
`submit_report` step persisting a narrative report, not by producing a diff.
Its agent role is the default `AgentRole::WORKFLOW_IMPLEMENT` (no explicit
`agent_role:` on the `Step::Kind` entry), the same role `implement`/`run_skill`
get — so it keeps access to the browser MCP tool set, `start_preview`/
`stop_preview`, and `submit_artifact`/`submit_visual_artifact` for capturing
evidence (a query log, a config dump, a screenshot) while it investigates.
`Prompts::Investigation` tells the agent to note the exact artifact `type`
each of those calls reports back, so the following `submit_report` step can
point at that evidence by `type`.

Investigation runs may also call the workflow-surface `propose_job` tool to
create concrete follow-up implementation work. This is not the chat proposal
card path: it creates a real Job immediately in `triaging` with
`triaging_reason: proposed_job`, records a link back to the investigation in
the Job body, and waits for an operator to Accept or Reject it on the Job page
before anything starts. It requires explicit `planned_execution.capabilities`
using the same placement rule as chat proposals.

Workflow `propose_job` also accepts `depends_on_job_ids` and typed
`dependency_requirements` (`job_id`, `satisfaction_mode`,
`required_deployment_stage_name`) naming Jobs that already exist and are visible
to the proposing user. Bare IDs use the ordinary `success` mode, never `landed`.
The Job and its dependency edges are created in one transaction and validated
like chat proposals (unknown/inaccessible targets, self-dependency, cycles,
satisfaction mode and deployment stage); the result lists the recorded
dependencies. After the operator accepts the proposal it waits while its
dependencies are unsatisfied and starts once they are. It is still created now
and operator-gated, not a delayed continuation of the current Job.

In Questions and mobile Activity, each question links to its repository and
Job. Select the Job or Epic slug to preview it, or use the adjacent copy button
to copy the slug. **Show job description** opens the description above the
question without clearing your draft or selections.

Workflow questions (`ask_user_question`) resume the same Run as soon as they are
answered. Workers are told to offer only options the Run can carry out
immediately, and never "wait until prerequisites land, then re-run": nothing
schedules a later retry. Options that need the operator to retry, hold or change
Job state later must say so as an operator action.

The same tool is available on `implement`, `respond` and `analyze_and_fix`
steps, for work an agent finds that is outside the Job it is working on. It is
not a way to defer part of the current Job: the adversarial review prompt lists
every follow-up the workflow proposed and tells the reviewer to return
`needs_work` when one covers something the Job asks for. An investigation
workflow may propose up to ten Jobs and any other workflow up to three.
Proposing the same title again from the same Job -- for example from a rerun
or a later review round -- returns the existing untriaged proposal instead of
creating a duplicate, and the proposal's body links back to the source Job.

### submit_report

Agentic. Follows `investigate` in `investigation` workflows. Resumes the
`investigate` step's agent session (the same "resume from the prior agentic
step" pattern `test_plan`/`summarize` use) and asks the agent to call the
`submit_report` MCP tool with a `title`, a markdown `narrative`, optional
`findings`, and an optional ordered `references` list. Each `references`
entry is `{ type:, caption: }`, where `type` must match the `type`/
`original_type` of a `typed_artifacts` entry already recorded on the Workflow
this run via `submit_artifact`/`submit_visual_artifact` — `SubmitReportTool`
rejects a `type` that doesn't resolve, so the report can't carry a dangling
pointer. `references` stores pointers, not copies, so a report renderer
resolves each one against `Workflow#artifacts["typed_artifacts"]` at render
time. The tool also accepts `escalate: true` plus an `escalation_reason` of
`needs_human_decision`, `lacks_authority`, `remediation_failed`, or
`unsafe_to_proceed`; an escalation still succeeds and lands the Job as
`:implemented`, but it records the escalation on the report, marks the Job as
needing attention, and creates an `investigation_escalated` notification. Skips
the agent call when the report is already present
(`skip_if_artifact: "investigation_report"` on the `Step::Kind` entry mirrors
`test_plan`'s `skip_if_artifact: "test_plan"`). Raises `Steps::Base::StepFailed`
if the agent never calls the tool. The stored report lands on
`Workflow#artifacts["investigation_report"]`; `submit_report` is the chain's
last step -- a successful workflow then carries the Job to `:implemented`
through the ordinary `Workflows::JobLifecyclePropagation` success path (no
`auto_close` step here; see the `investigation` trigger kind above), where it
waits for the operator to review the report and close it.

### respond

Agentic. Addresses PR review feedback or chat feedback. Reads the new comments and makes the requested changes.
Feedback that asks to retitle the PR, rewrite its description or restate the
Job is handled by the later `refresh_job_metadata` step, so the respond agent
only changes code (or makes no commit when none is needed). Separate follow-up
work the feedback asks for is filed with `propose_job`.

### analyze_and_fix

Agentic. Inspects failing CI checks and fixes the root cause. Used in `ci_failure` workflows.
When an iteration makes no new diff and repeats an earlier `report_main_concern`
for the same observed main SHA, failing grader/test list, and normalized reason,
Syrus treats it as `blocked_by_main`: the current retry loop's remaining grader
check steps are skipped and the workflow proceeds to `summarize_amend`/`push`.
If GitHub Actions reports that a job failed before repository tests ran
(for example runner setup or action-download infrastructure failures), Syrus
records the CI infrastructure reason and does not start an agentic repair
workflow for that signal.

Syrus prefetches each failing GitHub Actions job's log into the repair prompt.
When that log is missing, truncated, or too generic to act on, the agent reads
CI itself with the read-only `list_ci_checks` and `read_ci_log` tools, which
use Syrus's own GitHub access for the Job's repository -- the agent never
needs the gh CLI or a GitHub token. `read_ci_log` returns a log's tail or only
the lines matching a search term, with secrets redacted. Every workflow agent
step has both tools, so an implementation or review agent can check CI on its
own pull request too.

### coding_handoff_fix

Agentic. Used inside `coding_handoff`'s `adversarial_review`/`visual_review` loops and its grader retry loop, before any PR exists — plays the same repair role `implement`/`respond` plays for `initial`/`retry`, since coding_handoff has no bare leading agentic step of its own (the diff was already committed by the chat coding session). Repairs a review's `needs_work` verdict and/or required grader failures on the captured handoff branch with a fresh workflow-agent turn. The prompt includes original Job context, committed handoff branch metadata, recent branch commits, `Prompts::ReviewFeedback`, and `Prompts::GradeFailureFeedback`.

After a successful repair, Syrus records
`workflow.artifacts["latest_coding_handoff_fix"]` with the repair Run, Step,
base/head SHAs, and a stable Git patch-id for that step's diff. This artifact is
the publication guard's source of truth for "the latest repair that must survive"
when the handoff branch is later published or rebased. It also records whether a
later `visual_review` verdict verified that repaired revision; if the latest fix
has no later approved/skipped visual review, the artifact marks it as not
reviewed after the latest fix rather than treating older visual-review failures
as evidence for the final revision.

### landing_fix

Agentic. A focused repair step inside `auto_merge` and `merge_train` workflows. Runs only after final graders fail on the exact PR branch being landed; successful repairs are pushed before the merge API call.

The grading round after a repair re-runs the graders that failed and the graders whose scope the repair touched. A CI-mode grader that already passed (for example the `rspec-ci-*` shards) is carried forward instead, and its focused counterpart (same grader type and project, `focused` mode) re-checks the files the repair changed. When the repair touches a suite-wide input -- `Gemfile`, `Gemfile.lock`, `package.json`, `package-lock.json`, `.syrus.yml`, `spec/rails_helper.rb`, `spec/spec_helper.rb`, `spec/support/`, `config/`, `db/schema.rb`, `vite.config.ts` or `tsconfig.json` -- the full CI grader re-runs. A regression the focused run misses surfaces in the main grader after landing.

A `landing_fix` turn that legitimately finds nothing to fix does not fail the
workflow. If the agent investigates the failing graders and confirms (by
filing `report_main_concern` during this `landing_fix` repair lineage) that
the failure was not caused by the code it is landing, a later no-diff turn in
that same lineage is treated as the step's normal outcome instead of raising
`Steps::Base::NoChangesProduced` (`Steps::Base#no_changes_confirmed_not_broken?`,
overridden in `Steps::LandingFix`) -- the loop proceeds straight to another
`grader_fanout`/`grader_collect` check iteration instead of hard-failing the
landing attempt on a diagnosis it already trusts. The accepted report scope is
intentionally narrow: same workflow, same retry loop id, same step kind, and
the current or an earlier iteration. The agent does not need to re-file the
same concern on every resumed no-op run. This no-diff guard is separate from
`grader_collect`'s evidence-based dismissal below, which still requires a
same-iteration report plus an independent base-revision retry. This does not
apply to agentic steps in general (e.g. a bare `implement`/`respond` producing
no diff is still `NoChangesProduced`) -- only to a step whose job is repairing
one specific, already-diagnosed grader failure.

### manual

Agentic. Operator-triggered free-form step; prompt is supplied at dispatch time.

### format

Non-agentic. Runs `.syrus.yml`'s `formatters:` commands, each scoped to its
own `files:` glob intersected with this iteration's diff (`git diff
--name-only <base>...HEAD`) — a formatter whose glob matches nothing in the
diff is skipped. With no `formatters:` key at all, no formatting runs at
all — the safe default, since a repo that never configured formatting
should never receive unsolicited autocorrect commits. An explicit
`formatters: []` (a blank array) opts into the deterministic
formatter/linter-autocorrect commands language plugins register through the
Ecosystem `autofix` capability (Ruby's `bundle exec rubocop -a`,
JavaScript's `npx eslint --fix .`/`npx prettier --write .`, Go's `gofmt -w
.`, Python's `ruff format .`/`black .`), each gated on the plugin detecting
its own config signal in the repo (e.g. Ruby only offers `rubocop -a` when
`.rubocop.yml` is present) and on the diff being non-empty. `formatters:
false` (or `off`) explicitly disables formatting altogether, including the
plugin defaults. Commits any resulting changes. A
command failing is always soft — logged as a warning and skipped, the same
non-fatal posture `prepare`'s auto-detected commands use — since a broken
formatter must never block the workflow the way an explicit `.syrus.yml`
grader failure does; whatever it managed to fix is still committed.
Before an explicit formatter command runs, Syrus checks target health for the
compiled `//:format/<index>` target. A matching healthy record for the current
input/command/environment fingerprints skips that command, provided all
executable dependencies are also healthy. The skip is logged and recorded in
the `format_target_health_skips` workflow artifact and Step details. Unknown,
stale, failed, timed-out, cancelled, or inconclusive target health runs the
formatter normally. Plugin-default formatters from `formatters: []` are not
target-health skipped because they do not currently compile into stable target
labels.

### generate

Non-agentic. Runs `.syrus.yml`'s `generated:` commands
(`command`/`sources`/`generates`/`codegen_ignore`), each scoped to its own
`sources:` glob intersected with this iteration's diff the same way
`format` scopes `formatters:` (an entry with no `sources` configured always
runs). Commits any resulting changes, which is effectively the `regen ==
committed` check: if the regenerated output already matches what's
committed there's nothing to commit. Entries marked `codegen_ignore` are
skipped here — that flag exists because their generator is non-deterministic
across environments (e.g. `db:schema:dump`'s SQLite vs. MySQL output), so
auto-committing their regenerated output would introduce environment noise
instead of fixing anything; that invariant is meant to be grader-validated
instead. There is no plugin-provided default for codegen — it's inherently
repo-specific — so this step simply no-ops when `generated:` isn't
configured. `generated: false` (or `off`) explicitly disables it. A command
failing is always soft, same posture as `format`.
Before an explicit generator command runs, Syrus checks target health for the
compiled `//:generate/<index>` target. A matching healthy record for the
current input/command/environment fingerprints skips that command, provided
all executable dependencies are also healthy. The skip is logged and recorded
in the `generate_target_health_skips` workflow artifact and Step details.
Unknown, stale, failed, timed-out, cancelled, or inconclusive target health
runs the generator normally.

Both steps are inserted as repair steps of the grader retry loop in `retry`,
`pr_comment`, and `chat_feedback` workflows (`repair: [ implement | respond,
format, generate ], check: [ grader_fanout, grader_collect ]`), so they rerun
on every retry iteration right before graders check again — a style
regression or stale generated output the agent's latest edit reintroduced
gets fixed for free before the next grade rather than costing another agent
turn. See the "Autofix, audits, affected tests, and review criteria" section of `plugins.md` for the
Ecosystem `autofix` capability contract and the bundled providers `format`
falls back to.

Landing loops run `generate` too. When `generated:` is configured, `auto_merge`
and `merge_train` put `generate` first in their landing grade check
(`repair: [ landing_fix ], check: [ generate, grader_fanout, grader_collect ]`),
including the agent rung and every regrade after a base move. Combining
branches is exactly when committed generated output goes stale, so it is
regenerated before graders check it. `format` does not run in landing loops.

During landing, Syrus reads generator commands and `generates` patterns from
the default branch. Each pass starts with a clean checkout. Landing stops if
Syrus cannot verify the configuration, a generator changes HEAD, or Git
reports changes outside the outputs declared by the generators that ran.
Include every checked-in output in `generates`, including files the command
deletes. If generation stops after changing HEAD, restore the clean
pre-generation revision before retrying in place. Grading and publication
stay blocked until generation succeeds.

`initial` shapes the same loop `repair_first: false` instead: `repair: [
implement ], check: [ format, generate, grader_fanout, grader_collect ]`.
Initial's `implement` is always a top-level step that runs before this loop
is ever consulted (see below), so the first grading pass runs the
non-implement pipeline directly against that work; `implement` only comes
back as a repair step once a grader iteration actually fails.

None of `format`, `generate`, or the `grader_fanout`/`grader_collect` check
phase is materialized as a Step by default. `Workflows::Base.grader_retry_loop`
resolves `RepoGradeLoopPlan` (via `.from_syrus_yml` for `initial`/`retry`,
which fetch the repository's default-branch `.syrus.yml` through GitHub once
per workflow instantiation via `RepoDefaultBranchSyrusYml` and share the
parsed config across `RepoAdversarialReviewPlan`/`RepoVisualReviewPlan`/
`RepoGradeLoopPlan` instead of each plan fetching it
independently; other call sites still resolve it standalone via
`RepoGradeLoopPlan.for_job(job)`) before the workspace is cloned, to decide
whether the repository's `.syrus.yml` actually configures `formatters:`,
`generated:`, or `grade:`. A freshly onboarded repository with no
`.syrus.yml` yet gets no grade loop at all — nothing to hide, since no Step
rows are created for it (`retry`/`pr_comment`/`chat_feedback` still get a bare
`implement`/`respond` step in that case; `initial`'s top-level `implement`
covers the same need). As soon as any one of the three is configured, the
whole grade loop materializes together: the agent step, whichever of
`format`/`generate` are actually configured, and `grader_fanout`/
`grader_collect` (the check phase always appears once the loop exists, even
if only `formatters:` or `generated:` triggered it — there is no way to retry
without a check). This gating only applies to the autofix-enabled call sites
(`initial`, `retry`, `pr_comment`, `chat_feedback`); `ci_failure`, `skill`,
`main_branch_repair`, and `external_pr_feedback` always materialize their
grader check unconditionally, since grading is the entire point of those
repair loops.

## Review and quality steps

### adversarial_review

Agentic. An independent reviewer agent critiques the implementation, calls the available `submit_adversarial_review` MCP tool name with a verdict and findings, and any workspace changes it makes are discarded. Runs in a bounded loop before graders when `adversarial_review.rounds > 0`.

Before invocation, Syrus creates one immutable evidence record for the reviewer
Run. It pins the Run/Workflow/Step lineage, resolved provider and model, base
and head commits, canonical diff digest, and prompt/checklist/tool-policy
versions. Verdict submission rechecks the frozen head and diff. A mismatch
monotonically marks the evidence stale and cannot advance the review gate;
repair and rereview therefore require a new Run and a new evidence record.
The existing workflow artifact remains the sole verdict authority and carries
the evidence id when evidence is available. Older artifact entries without an
evidence id remain readable, are presented with a `legacy` marker, and are not
backfilled with invented provenance. Bound approvals are presented as stale if
their evidence no longer matches the reviewed source.

The reviewer prompt includes configured `adversarial_review.criteria`.
Criteria declared in the root `.syrus.yml` apply repo-wide. Criteria declared
in nested project `.syrus.yml` files are added only when the diff under review
touches that project directory. Syrus de-duplicates identical criteria and
includes the affected project metadata that made each project criteria source
relevant.

Most workflows that have this loop (`initial`, `retry`, `pr_comment`,
`chat_feedback`, `external_pr_feedback`) lead with a bare top-level
`implement`/`respond` step that runs regardless of whether adversarial review
is configured, so the loop is always review-first: iteration 1 is
`adversarial_review` alone, reviewing that top-level step's diff directly.
`coding_handoff` has no such leading step — the diff was already committed by
the chat coding session before the workflow started — so `latest_agentic_diff`
falls back to a fresh `git diff` against the default branch when the chain has
no `implement`/`respond` step at all, and `coding_handoff_fix` plays the
repair role in its place. A `needs_work` verdict always inserts a repair
`implement`/`respond` (or `coding_handoff_fix`), unconditionally, regardless of
remaining review budget; the repair pairs with another review whenever budget
remains. Once the review that just ran was the last one `rounds` allows, its
`needs_work` repair runs alone, with no trailing review — there's no budget
left to act on further feedback. `rounds: N` seeks exactly N review opinions,
each reacted to with exactly one repair; the loop never fails the workflow on
its own. See [`adversarial_review.md`](adversarial_review.md).

### visual_review

Agentic. An independent reviewer agent drives a headless browser against its own `start_preview` instance to catch visible defects, then calls the available `submit_visual_review` MCP tool name with a verdict (`approved`, `needs_work`, or `skipped`) and findings; any workspace changes it makes are discarded. The Browser plugin contributes this bounded, review-first loop immediately after the `adversarial_review` loop and before the grader retry loop, in `initial`, `retry`, `pr_comment`, `chat_feedback`, and `coding_handoff` workflows, gated by `visual_review.enabled` in `.syrus.yml`, which defaults to on instance-wide (see [`syrus_yml.md`](syrus_yml.md) and the Browser plugin's visual-review documentation). Like `adversarial_review`, iteration 1 is `visual_review` alone, reviewing whatever `implement`/`respond` step (or the tail of a preceding `adversarial_review` loop) already ran before it — there is no redundant leading `implement`/`respond` inside this loop's own iteration 1. `coding_handoff` has no `implement`/`respond` step at all, so this falls back to a fresh `git diff` against the default branch the same way the standalone `manual_visual_review` workflow does, and repairs run through `coding_handoff_fix` instead.

Before spending an agent turn, the step applies `visual_review.when_files_changed` as a deterministic pre-filter — same glob semantics as a grader's `when_files_changed` — and skips immediately (verdict `skipped`, no agent turn) when configured and no changed file matches. It then prepares every affected preview project deterministically: setup commands already completed by the Workflow's `prepare` step are not repeated, while preview-specific setup and seed commands run as attributed `preview` processes with normal logs, heartbeat, operator cancellation, and a ten-minute command timeout. Successful preparation is recorded in `visual_review_preview_preparations`, so the agent's later `start_preview` call only spawns and health-checks the server. That health-check wait defaults to 60 seconds and can be tuned per repository or nested project with `preview.health_check_timeout_seconds` in `.syrus.yml`; timeout responses name the effective timeout, health-check URL/path, selected preview project, redacted start-command summary, startup stdout/stderr path, configured app log paths, and a short recent output tail so operators can tell whether the server failed early, collided on a fixed port, or simply never became ready. A preparation failure records structured `visual_review_preview_preparation_failure` evidence and an infrastructure skip without consuming an agent turn. When the agent does run, it reads the `submit_test_plan` artifact's `visual_review_recommended`/`visual_review_reason` fields (set by the implementing agent) as a hint, but makes its own independent go/no-go call before ever starting a preview. `needs_work` always inserts a repair `implement`/`respond` iteration, the same way `adversarial_review`'s does; `approved` and `skipped` both exit the loop early.

If the reviewer agent finishes without calling its required MCP tool (`submit_adversarial_review` / `submit_visual_review`), the step raises and `RunFailureClassifier` records `missing_required_tool_call` (confidence 0.85, retryable). Both steps discard the reviewer's workspace changes before this failure is raised, so there is no partial state a retry could compound — `WorkEngine::RepairExecutor` picks it up on the normal 5m/20m/1h auto-retry backoff instead of surfacing as an operator-action-required stuck-job alarm.

Before a review step freezes its evidence it makes sure the commits it reviews against (the implementing step's recorded base and the head it was asked to review) are in the workflow checkout. A checkout rebuilt after a lost worker can lack an earlier iteration's commit, so the review fetches it from the published agent checkpoints, then the Job's branch, then by commit id. If a commit still cannot be obtained, the review fails with `review_evidence_capture_failed`, a retry-the-step infrastructure failure: the review reruns in place under the normal retry budget, and the implementation is kept rather than redone in a fresh Workflow.

Required-tool validation reconciles parsed provider-transcript calls with
completed, successful MCP usage receipts scoped to the same Run and tool. A
persisted sidecar receipt therefore satisfies the gate when a provider changes
its rollout event shape and transcript parsing misses an otherwise successful
call; text that merely names the tool, failed receipts, and receipts from a
different Run or tool do not. The `[mcp_required_health]` log entry reports the
evidence source for each recognized call (`transcript`, `persisted_usage`, or
both) so operators can distinguish a missing invocation from parser drift.

### visual_diff

Agentic. Deferred before/after comparison over already captured visual-review screenshots. The workflow checks out the Job's merge-base against `Job#effective_base_branch` as the before revision, inspects the after-artifact provenance before prompting, starts the same preview/browser capture path from that baseline workspace, asks the agent to submit matching baseline screenshots with `submit_visual_artifact`, then pairs them with the prior visual-review after screenshots into a durable `visual_diff_comparison` typed artifact. If the after screenshots appear to be auth/sign-in/error-wall captures for a different changed surface, the workflow records the rejected artifact and skips instead of asking the agent to reproduce that wall as a meaningful baseline. Auth-page diffs still run when the Job itself targets the auth surface. It runs as its own low-priority `visual_diff` workflow, owns no Job lifecycle transition, and automatic instances skip or cancel once the Job is already approved, landing, or closed. A separate manual Job action can still dispatch it for explicit operator inspection.

### grader_fanout

Non-agentic. Reads grader definitions from `.syrus.yml` and materializes one `grader` Step per configured grader command. Run once at the start of each check cycle.

Grader materialization itself is still a single control-plane step, but the
materialized grader Steps can run as a distributed ready set. When distributed
DAG placement is enabled, `StepDispatcher` enqueues all ready queued `grader`
siblings whose
`depends_on_ids` have settled. A blocked grader sibling is left queued without
holding back unrelated ready graders; `grader_collect` remains blocked until all
of the grader Steps it explicitly depends on are terminal. When distributed DAG
placement is disabled, the dispatcher preserves the legacy successor-walk
behavior and only starts the first runnable successor.

When the instance `distributed_workflow_dag` feature and the repository opt-in
are both enabled, legacy grader fanout records target-style projection metadata
on each materialized
`grader` Step:
`projected_target_label` (`//:grade/<name>`),
`projected_target_fingerprint`, `projected_resource_key`, `barrier_group`, and
`barrier_labels`. The same gated payload connects the Step to the current
workflow source snapshot through `source_snapshot_id` plus a nested
`source_snapshot` summary (`source_sha`, `source_ref`, `tree_sha`, and optional
`fingerprint`). When either distributed rollout gate is disabled, fanout keeps the legacy
pinned placement, writes none of this projection/source-snapshot detail, and
creates no workflow source snapshot solely for grader metadata. Operators can
therefore disable the repository opt-in to fall back to serial in-workflow
grading for newly materialized grader batches. Host pressure is controlled by
RunHostAdmission.

Each `grader_collect` records rollout measurements under the workflow's
`grader_loops` artifact and under
`landing_throughput_metrics["grader_loops"]`: wall-clock batch duration,
summed grader duration, average/max grader queue wait, distinct worker spread,
prepare cache hit/miss counts, source snapshot mismatch count, and
infrastructure failure count. Source snapshot publication, immutable checkout
fetch, and HEAD verification are logged in the run transcript so operators can
separate repository grader failures from rollout infrastructure failures.

Before matching a grader's `when_files_changed` globs, this step also asks
every Ecosystem provider implementing `affected_tests` (see
`plugins.md`, "Autofix, audits, affected tests, and review criteria") whether it can more
precisely resolve which files this diff actually affects — real
import/dependency-graph analysis instead of a glob's path-pattern guess. A
confident answer is added to the matched-file set (never removed from it),
so it can only turn a would-be skip into a run; no registered analyzer, a
declining analyzer, or one that raises all fall back to plain glob matching
against the raw diff. This expanded set is never used for the
`grade_plan_changed_files` artifact or its fingerprint, which stay a literal
diff for comparison against other landing-validation-cache fingerprints.

### grader

Non-agentic. Runs a single configured grader target. Required graders must pass; non-required graders warn on failure.

Framework plugins can provide typed graders such as `type: rspec` and `type:
vitest`; those plugins own the concrete commands, focused-test selection,
coverage toggles, result artifacts, CI-only filtering, and base-revision retry
behavior. Use explicit `run:` graders for repository-specific checks that do
not map to a framework plugin.

Typed RSpec graders can also own tag filtering and optional `parallel_rspec`
execution, so a repository can run a fast non-`ci_only` RSpec pass during
review/landing and a CI-tag pass during CI/main-health workflows without
declaring separate custom wrapper graders.

Graders declare a single command and optional `phases:`. Syrus chooses the
phase from workflow context and runs only graders whose `phases` include it:
`review` before operator approval, `landing` after approval, and `ci` for
`ci_failure` plus `main_grader` workflows. Put cheap smoke/structural checks in
`review`, full suites in `landing`, and CI-only checks in explicit `ci` phase
graders.

`unland` workflows select the explicit `unland` phase. Typed RSpec, Minitest,
and Vitest graders use their focused command for that phase. Fanout treats an
empty required selection after `when_files_changed` filtering as a
configuration-unavailable failure instead of allowing the collector to pass a
zero-validation revert tree.

Speculative `landing_validation` workflows use the `landing` phase. Their
`when_files_changed` selection is computed against the predicted post-merge
base, not the current `origin/main`.

`main_grader` workflows use the `ci` phase and compute `when_files_changed`
selection against the previous checked main SHA recorded by
`PollMainBranchHealthJob`, not against `origin/main` (which already points at
the same checked-out commit in the detached main-grader workspace). Fanout logs
the previous SHA it uses. When no previous SHA exists, fanout logs a baseline
maintenance run and selects every configured grader target so the repository
gets initial target-health records.

An older `ci:` alternate command is still parsed for compatibility. It expands
into a separate `<name>-ci` grader whose only phase is `ci`; new configs should
spell that out directly.

`grader` Runs also persist bounded command spans for top-level phases inside
composite commands. The splitter recognizes conservative top-level `&&`, `||`,
and `;` operators outside quotes and shell groupings, then labels common Syrus
phases such as `bundle check`, `bundle install`, `db:test:prepare`, `rspec`,
`rubocop`, `frontend tests`, `frontend build`, `website build`, `migration
checks`, `eager load check`, and `production build boot`. Commands that are too
complex to split safely fall back to one whole-command span with metadata naming
the fallback reason.

### grader_collect

Non-agentic. Aggregates grader results. Fails the check cycle if any required grader failed; succeeds otherwise.
Failed collect steps still write grader loop timing before raising, so landing
repair loops show whether the failed attempt actually spent time running graders.
In `ci_failure` workflows, `grader_collect` may be skipped after a repeated
no-op `analyze_and_fix` main-concern diagnosis so the workflow can publish
earlier repair commits without rerunning known non-actionable graders.

#### Grade log archive

`grader_collect` writes every non-passing grader's **complete** output to
`.syrus/grade-logs/iteration-<n>/<grader>.log` in its workspace, and records an
index of those files on the workflow under the `grade_log_manifest` artifact
(grader name, path, byte count, exit code, and a short preview).

The logs are rebuilt from the chunk stream the grader published while it ran,
not copied from the grader's own log file. That matters because graders fan out
across workers: the grader's file is usually on a different machine than the
repair step, and the excerpt kept on `Step#details` is truncated by
construction. The chunk stream is the one complete, machine-independent copy.

A repair step (`landing_fix` and the other grade-loop repair steps) rebuilds
those files in *its* workspace before composing its prompt, so the paths it
hands the agent resolve on whichever worker it landed on. The prompt carries
only a preview plus the path, and states that the file is complete — the agent
is expected to read it rather than infer the failure from the preview.

A grader that produced no output at all is recorded with an explicit
`unavailable_reason` (never started, cancelled, died mid-run, or exited without
writing) instead of an empty log, and the repair prompt presents it as
inconclusive rather than as a code defect. Archiving is best-effort: a failure
to write logs is logged and never changes the iteration's pass/fail verdict.

`grader_collect` also asks any registered `:grader_failure_summarizer` plugin
what failed, per non-passing grader, and stores the lines it returns on the
same manifest entry as `failure_summary`. A log excerpt is a poor answer to
that question — the failures are scattered through tens of kilobytes of prose,
and one observed landing iteration recorded nine failing examples while
showing the repair agent two of them. A plugin that already ingested the run's
structured results answers it exactly, in a couple of kilobytes.

When a summary is present the repair prompt leads with it and drops the
log-derived preview, since the preview is scraped from log text and can miss
failures the records already know about; the archived log is still offered for
the detail behind each failure. A summary also survives a grader whose log did
not — test output written just before the process died is still ingested — and
is shown in that case too. Core never interprets these lines; see
`grader_failure_summarizer` in the engineering plugin-authoring reference (`docs/engineering/conventions/plugins/authoring.md`).

When every failing required grader this iteration has an already-persisted
`RunFailureClassification` naming a transient/infrastructure cause (a worker
process dying, a full disk, a DB lock timeout, ...) rather than a code
defect, `grader_collect` still fails the check cycle (so the retry loop
retries) but marks its own Step details with
`Steps::GraderCollect::TRANSIENT_ONLY_FAILURE_DETAIL_KEY`. `StepDispatcher`
reads that marker when materializing the next loop iteration and skips
inserting the repair agent step (e.g. `landing_fix`) for that iteration,
going straight to another `grader_fanout`/`grader_collect` check instead —
there is nothing for an agent to fix when the diagnosis is already known,
only a regrade to retry. The skip is still bounded by the loop's
`max_iterations`, and each skip is recorded on the workflow's
`transient_grader_repair_skips` artifact for operator visibility.

A grader timeout is transient only until it repeats. When a required grader
times out again in the next iteration on the same tree with the same
selection (the regrade changed nothing, and the grader was killed at its
limit again), the timeout is deterministic for that tree rather than a slow
worker: `grader_collect` fails the iteration as a measured
`grader_timeout_repeated` failure instead, and the loop runs its repair step
(`implement`, `landing_fix`, ...) with guidance that another unchanged re-run
would time out the same way. A grader whose timeout the repair was handed and
that still times out is escalated again at once; that repeats the previous
round, so the loop stops as a measured no-progress failure rather than
spending its remaining iterations. A timed-out grader never passes and never
caches a conclusion either way. Escalations are recorded on the workflow's
`grader_timeout_escalations` artifact.

`grader_collect` also consults the same deterministic rung-0 adjudicator
ladder (`Adjudicators`, see `app/services/adjudicators.rb`) that decides
whether a required-grader failure is already known to be inherited from
base, confirmed-flaky, or dismissed by an isolated repro before ever raising
a workflow failure. `Adjudicators::ReportedMainConcern` is one such
adjudicator: an agent's `report_main_concern` call is a claim, not evidence,
so this dismisses a required-grader failure only when BOTH are true for this
exact loop iteration — an agent filed `report_main_concern`, AND a live
`BaseRevisionRetry` independently confirms every currently-failing required
grader also fails when rerun against the base revision (using the grader's
configured `base_retry`, including the custom-grader default described
above). For structured test graders, it first reuses an exact-SHA result from
the same grader in a main-branch grader workflow when one is available. That
preserves the original shard grouping and full-suite context; otherwise it
falls back to the configured focused or full command. The recorded
`base_retry_result.method` identifies which comparison was used.
`failures: strict` graders are never eligible, and a `report_main_concern`
call with no matching base-revision failure changes nothing — the required
grader still blocks the iteration. A dismissal here is recorded the same way
`inherited_grader_failure` is: the grader Step's `details["accepted_failure"]`
is stamped and `Workflow#artifacts["main_concern_verified_grader_failure"]`
records the grader names, the base SHA, and the base_retry results, so the
job detail UI shows the required grader as `warning` rather than `failed`
while preserving its original failing output. Because the workspace tree did
not change to produce that no-op repair (that is exactly what `report_main_concern`
plus a no-diff repair agent turn means), a later regrade of the same
iteration's other, still-passing graders is skipped the same way an
infrastructure-only retry skips them — see `retrying_no_change_repair?` in
`Steps::GraderFanout`.

### builder_fanout

Non-agentic. Runs only in `main_grader` workflows, after `prepare` and before
grader fanout. It compiles explicit `targets:` entries, selects executable
`kind: builder` targets that are worth warming on main (for example
`hot: true`, `critical: true`, `cost: expensive`,
`opportunistic_build: true`, positive downstream dependents/recent failures,
or release relevance), and filters them through the main-branch changed-file
selection.

Before running a selected builder, it checks target health for the builder and
its executable dependencies. A reusable healthy record skips the command and
records a workflow entry pointing at the existing target-health row. Otherwise
it runs any transitive `kind: prepare` target dependencies once per workflow
workspace, then runs the builder command from the target's owning project
directory with the same dependency environment as graders. The
pass/fail/timeout outcome is recorded in `TargetHealthRecord`. Builder
failures are fail-soft: they record unhealthy target health for reuse
decisions and diagnostics but do not make main health broken by themselves.
Declared `artifacts:` paths are resolved relative to the owning project
directory and stored as repository-relative references on the target-health
row.

### grade

Non-agentic. Legacy single-grader step; prefer `grader_fanout`/`grader`/`grader_collect` for new workflows.

## Summary and PR steps

### summarize

Agentic. Asks the agent to call the available `submit_summary` MCP tool name with a PR title, body, and operator-facing summary. Skipped if the upstream agentic step (`implement` or `run_skill`) already called `submit_summary`.

### summarize_amend

Agentic. Same as `summarize` but used after `respond` or `analyze_and_fix` to produce the follow-up commit message for this revision. It does not refresh the canonical Job title, PR body, or test plan.

Both are metadata-only: they describe the change and must not make one. The agent runs without file-editing or shell tools where its provider supports restricting them. If a turn still changes the workspace (files, the index, or commits), Syrus restores the workspace to the commit the turn started from, discarding untracked files except ignored ones. It then runs the turn once more with an explicit warning, and fails the step only if the retry changes the workspace again.

Job attachments are downloaded into `tmp/attachments/` before every agent turn. That folder is listed in the workspace's `.git/info/exclude`, so attachments are never committed, and a later turn reuses an identical file already there rather than writing a numbered copy.

### refresh_job_metadata

Agentic. Runs after successful `pr_comment` and `chat_feedback` workflows. Asks the agent to call `submit_job_metadata` with either `changed=false` for narrow fixes or canonical Job/PR metadata when feedback changed the Job's effective intent. The subsequent `push` step applies changed metadata to direct Job titles, managed PR title/body, Job detail summary/test plan, and search indexing.

### test_plan

Agentic. Asks the agent to call the available `submit_test_plan` MCP tool name with reviewer-facing test steps. Skipped if `implement` already called `submit_test_plan`. Follows `summarize` in initial workflows.

### pr_open


For `coding_handoff` workflows, `pr_open` also verifies that the branch about to
be pushed still contains the latest recorded `coding_handoff_fix` patch-id. A
missing latest fix is a hard failure before any push or PR creation, because
publishing that branch would present an older repair iteration as implemented.
The check writes `workflow.artifacts["coding_handoff_publication_provenance"]`
with the final HEAD, base ref, latest-fix metadata, verification result, and
post-fix visual-review status. Operators should read that artifact as the final
publication evidence; older `visual_review_iterations` entries are historical
findings unless this provenance says a visual review approved or skipped the
revision after the latest fix.

Non-agentic. Pushes the branch and opens the PR using the title/body from workflow artifacts. Falls back to `PrSummarizer`, then to a templated default if no agent-authored copy is available.

For a Job stacked on another Job's branch, `pr_open` first proves the finished
work descends from the parent's current head, replaying the work onto it when
the parent was rebased meanwhile. If that replay conflicts, `pr_open` fails with
`stack_base_rebase_conflict` and expands a recovery branch:
`stack_base_agent_rebase -> grade loop repaired by landing_fix -> pr_open`. A
second conflict in that last `pr_open` fails the Workflow instead of resolving
again. A replay that applies cleanly but whose combined tree fails the
required review-phase graders fails with `stack_base_validation_failed` and
expands the same branch: the work is replayed again and `landing_fix` repairs
the combined tree before the last `pr_open`. That grade loop always runs the
graders the combined tree did not pass (the one that failed, and any it
stopped before they ran), even when the Job's own changes would not select
them, so the last `pr_open` publishes only a tree that passed them. The last
`pr_open` publishes the head the branch produced; it replays again only if
the parent moved since. The failed replay is undone before the step fails, so
a rebased tree that failed validation is never published. Post-rebase
validation runs each grader command with the same environment the grader
Step gives it, including the base branch a focused grader selects tests
against. A parent that keeps moving ends as `awaiting_stable_base`, which is
retried, and the Job is re-driven when its parent is amended or lands; a
stacked Job that never got its PR is not left failed with nothing to pick it
up again.

Publication always starts from the validated implementation head: the head of
the latest successful `implement`, `run_skill` or `coding_handoff_fix` Run.
When the replay (or a rebuilt workspace) leaves a new publication branch with
nothing against its base, `pr_open` compares the validated head's own changes
with the parent. If the parent already makes every one of them, the Job closes
as `no_changes` (`no_pr_reason.validated_changes` is `already_in_base`).
Otherwise the validated head is checked out again and replayed onto the live
parent in the same Run, recorded in `validated_head_restored`; if even that
replay cannot carry the changes, it is handled as a `stack_base_rebase_conflict`
for the agent to resolve. Only a validated head that no checkpoint, branch or
snapshot still holds fails the step.

A Run placed on a worker without the workflow workspace rebuilds an
unpublished branch from the durable checkpoint of the Workflow's latest
successful mutation. If no checkpoint or snapshot holds it, the step fails
rather than recreating the branch from the base tip without the work.

### post_implementation_review

Agentic and advisory. Enabled review-note providers inspect the already-published
implementation and submit notes through their plugin tools. A missing or
uncalled submission tool, `CannotProceed`, or another review exception records
a structured `post_implementation_review_failed` workflow warning with the
provider/tool contract and Run, Step, and Workflow identifiers. The Run and
Step are shown as skipped, while the implementation Workflow and WorkUnit still
succeed and the Job remains implemented.

The warning exposes two operator actions on Job workflow detail. **Retry
review** starts a standalone `manual_post_implementation_review` workflow whose
chain is only `prepare → post_implementation_review`; concurrent clicks reuse
the active retry and never rerun implementation or publish the branch. A
successful retry resolves the warning. **Acknowledge and skip** resolves it
without another agent run. Both resolutions retain timestamps, actor or retry
identifiers, and the original failure evidence in the warning audit record.

When a duplicate retry workflow reaches `pr_open` after a newer workflow has
already published the same PR branch, Syrus marks the older workflow
superseded/cancelled instead of surfacing a nonretryable branch-divergence
failure. Real branch divergence with no newer successful publisher still
requires operator review.

An **implementation retry** rebuilds the work from the base branch, so the PR
branch it publishes to never contains its new commits. When the branch head is
a commit Syrus itself pushed to that branch -- the attempt being retried, or
that attempt after a stack rebase rewrote it -- `pr_open` replaces it (a
force push leased on the observed head) and records
`pr_open_replaced_own_publication` instead of asking. A branch head Syrus never
pushed, such as a commit a person pushed, still stops for branch divergence
review.

Before any publication (`pr_open`, `push`, `force_push`, `stack_force_push`,
and merge-train integration pushes), Syrus compares the branch it is about to
publish with the remote branch by commits and patch content. When the remote
already holds the workflow's work -- someone pushed on top of it, or a stack
rebase republished the same commits onto a moved parent -- Syrus takes the
remote branch as the result and pushes nothing. When the workflow's branch
holds every remote commit's change on a base at least as fresh, it replaces
the remote under a lease. Only when the two sides hold different work does
publication stop; the recorded divergence then names *retry from the current
PR branch* as the recovery, and Syrus performs that retry automatically for
the latest failed workflow even if the PR branch moved again in the meantime.
A rebase workflow never force-pushes over a remote head it has not
classified, and a merge-train integration branch holding work the train did
not build fails with "rebuild required" instead of being overwritten.

**Branch divergence review.** When the remote PR branch moved and no newer
workflow published it, `pr_open` records a `branch_divergence` artifact and the
Job page offers four choices: retry from the current PR branch, replace the
branch with this workflow's output, adopt the current PR head, or discard the
stale output. Two properties make that choice workable:

- The artifact carries a `comparison` captured **at detection time**, while the
  workspace still exists: the commits each side has that the other does not
  (`discarded` is what replacing would destroy, `published` is what it would
  publish) plus the affected file list. The operator usually sees the banner
  hours later on a different worker, where neither side can be recomputed, so
  capturing it later is not an option. The comparison is best-effort — if it
  cannot be computed the divergence is still recorded and every action still
  works, the banner just shows less. Each side also links into the Source tab
  with an explicit `?diff_base=&diff_head=` pair, so the operator can read the
  real patch before choosing: GitHub compares three-dot, so replacing *discards*
  `local...remote` and *publishes* `remote...local`. That diff is served by the
  existing `source_diff` endpoint straight from GitHub, so it needs no workflow
  workspace either.

- **Replace does not require the workflow's workspace.** Workspaces are
  node-local while the action runs on whichever worker is free, so requiring one
  made the button fail based on nothing but which pod picked up the job. When
  the workspace is absent, `BranchDivergenceRecovery` republishes the branch
  from the `RunCheckpoint` whose `commit_sha` matches the recorded `local_sha` —
  that commit is already on the remote as a checkpoint ref, so the update is a
  pure ref write through `GithubClient#update_branch_ref`. The lease is
  preserved: the write is refused unless the branch still points at the
  `remote_sha` the divergence recorded. Only a `published` checkpoint holding
  exactly that commit qualifies; anything else falls back to the previous
  "retry from the current PR branch instead" message.

## Push and rebase steps

### push

Non-agentic. Pushes the PR branch, applies any `job_metadata` refresh artifact, and updates managed PR footers. On a non-fast-forward rejection, fetches and attempts a deterministic rebase, retrying the push if clean. If the rebase conflicts, dynamically inserts `push_agent_rebase` → grader repair loop → `push_after_rebase`.

### push_agent_rebase

Agentic. Resolves a rebase conflict mid-push-chain.

### push_after_rebase

Non-agentic. Final push after a conflict-resolved rebase.

### stack_base_agent_rebase

Agentic. Resolves the conflict `pr_open` hit while replaying a stacked Job's
unpublished work onto its restacked parent. It fetches the parent's current
head, starts the replay again (skipping the agent if it now applies cleanly),
and requires a completed rebase, a clean working tree, and a HEAD that
descends from the parent. It fails if the agent leaves the conflict unresolved.
After a replay that failed validation it replays the work again without the
agent, and the grade loop that follows repairs the combined tree.

### auto_rebase

Non-agentic. Attempts a deterministic `git rebase` onto the base branch. On clean rebase, marks `agent_rebase` skipped and proceeds to `force_push`.

If the rebase leaves the branch with no commits ahead of the base, every commit already has an equivalent there and the Job has, in substance, landed — usually through a merge train whose member reconciliation failed to close it. Syrus reports `already_landed`, does **not** push (pushing would leave the branch at the base tip, emptying the PR and destroying the record of what the Job did), closes the Job as `pr_merged`, and closes the PR with a comment.

### agent_rebase

Agentic. Resolves rebase conflicts. Runs only when `auto_rebase` encounters
conflicts. The rebase prompt requires the agent to attempt concrete
file-by-file conflict resolution before it may abort as "not mechanical"; broad
architecture or commit-history judgments are not sufficient.

Autonomous rebase dispatch is guarded against retry storms. After three
consecutive failed `agent_rebase` / `stack_agent_rebase` attempts for the same
Job and unchanged PR head/base SHA pair, the pollers pause redispatch for
`AppSetting.rebase_failure_cooldown_minutes`. The block is normally
time-boxed: successful rebases, PR head/base changes, cooldown expiry, or an
explicit operator rebase can allow another attempt. But when the most recent
matching failure was classified non-retryable by `RunFailureClassifier` (e.g.
a missing or invalid agent provider credential), nothing about the next
attempt would differ from the last one, so the block does **not** expire with
the cooldown timer — only a PR head/base change or an explicit operator
rebase lifts it. See `RebaseAttemptGuard.permanently_blocked_by?`.

### force_push

Non-agentic. Force-pushes with `--force-with-lease=<branch>:<observed_sha>` to prevent clobbering concurrent pushes. Skips the push entirely when `auto_rebase` reported a no-op or `already_landed`.

When rebasing a Job that came from a `coding_handoff` workflow with a recorded
`latest_coding_handoff_fix`, `force_push` runs the same patch-id guard as
`pr_open` before updating the remote branch. If the conflict resolution or clean
rebase result no longer contains the latest handoff-fix patch, the step fails
before the force-push and records
`workflow.artifacts["coding_handoff_publication_provenance"]` with
`"verified" => false`. This prevents a rebase from silently resurrecting an
implementation a prior visual review rejected.

### stack_auto_rebase / stack_agent_rebase / stack_force_push

Non-agentic / Agentic / Non-agentic. Same as the single-PR rebase chain but operates across a dependent PR stack in dependency order.

Publication is fail-closed for every open stack member. After any leased branch
push and PR retarget, `stack_force_push` rereads the uncached remote branch and
PR and verifies the intended head SHA, PR base, and Syrus stack parent. It then
records the live mergeability/base identities, recomputes
`commits_behind_base`, and refreshes landing blockers. A push, retarget, footer,
provider/auth, refresh, or postcondition failure fails the step with a
`stack_publication_failure` artifact; when the intended local output differs
from the remote branch, it also records recoverable `branch_divergence`
evidence. A branch rebase no-op is successful only when this publication check
proves the requested topology is already live. The verified
`stack_publication` artifact distinguishes `branch_publication: already_correct`
from a rewritten publication.

## Landing steps

### mergeability_preflight

Non-agentic. Refreshes GitHub mergeability, mechanically rebases and
force-pushes a ready owned PR branch or same-repository external PR head onto
the current base before landing graders run, runs a local rebase preflight when
GitHub is still computing, dispatches rebase workflows for conflicts, and
short-circuits if a prior landing validation is still valid. Fork external PRs
are checked for mergeability but are not rebased because Syrus cannot push their
head branches.

### speculative_landing_build

Non-agentic. Used only by the feature-gated `landing_validation` infrastructure
workflow. It verifies the current landing workflow's local workspace is still at
the predicted base commit, verifies the candidate PR head when known, fetches the
predicted base from the source workspace, and performs a local `git rebase`
without pushing. Conflicts or stale identities fail only the speculative
workflow; the Job remains approved for the normal landing queue path.

### speculative_merge_train_build

Non-agentic. Used only by the feature-gated `merge_train_validation`
infrastructure workflow. It verifies the current landing workflow's local
workspace is still at the predicted base commit, fetches that predicted base,
builds a scratch integration branch for the next Epic merge-train unit by
mechanically rebasing each member branch in dependency order, and records the
speculative head/tree identity. It never creates a real `MergeTrain`, pushes,
or repairs. Conflicts or stale identities fail only the speculative workflow;
the Epic remains approved for the normal landing queue path.

### auto_merge

Non-agentic. Calls the GitHub merge API. Transient failures defer the Job back to `approved`; a 405 "can't rebase" dispatches the rebase path instead of treating the attempt as terminal.

If the base moved after the landing graders ran and a trusted clean rebase onto it cannot carry the grade (the new base is neither the graded commit nor the same tree), the step fails with `landing_base_moved_regrade`. The workflow then inserts the landing grade loop, `push`, and a fresh `auto_merge`, so the merged tree is always graded. This nests at most three times; after that the landing defers.

When a merge succeeds and GitHub returns a merge commit SHA, Syrus stores it as `Job#landed_sha`. `PollAllDeploymentStagesJob` later uses that SHA to detect configured deployment stages from repository tags.

### external_pr_merge

Non-agentic. Calls the GitHub merge API for an `external_pr` Job's `external_pr_number`. If same-repository landing repair produced commits in the workflow workspace, pushes those commits to the PR's actual head branch before merging. Fork PRs are never pushed by this step.

### merge_train_assemble

Non-agentic. Validates that all open Epic child Jobs are approved. Epic trains are not size-capped; `AppSetting.merge_train_max_size` applies to epicless job bundles only.

### merge_train_build

Agentic. Rebases member branches onto a growing integration branch in dependency order. Tries deterministic `git rebase` first; hands conflicts to the agent on failure.

On success it pushes the integration branch and records it as the workflow's required workspace branch, so a later step that resumes on a different worker checks out the train rather than falling back to a member branch. See [Merge Train](merge_train.md).

### merge_train_reconcile

Agentic. Runs on the built merge-train integration branch before prepare, graders, coverage, and landing. Asks the configured agent provider to inspect the integrated tree for cross-Job inconsistencies. No diff is a successful result; focused reconciliation edits are committed onto the integration branch and then the normal gates continue.

### merge_train_land

Non-agentic. Pushes the integration branch, merges one integration PR into base, then comments on and closes the member PRs.

### merge_train_rebase / merge_train_agent_rebase / merge_train_land_after_rebase

Base-moved recovery chain during merge-train landing. `merge_train_rebase` is
non-agentic and attempts a deterministic integration-branch rebase onto the
moved base. `merge_train_agent_rebase` is agentic and is skipped on a clean
deterministic rebase; when the deterministic rebase conflicts, it resolves and
completes that in-progress rebase. `merge_train_land_after_rebase` is
non-agentic and lands the recovered integration branch after validation.

## Dependency audit steps

### dependency_audit

Non-agentic. Runs after the post-implementation contributions (such as the Coverage plugin's `coverage_analyze`), in `initial`, `retry`, `pr_comment`, and `chat_feedback` workflows. Always present in these chains, but self-skips at runtime unless the PR diff (`git diff <default>...HEAD`) touched a lockfile owned by an Ecosystem `dependency_audit` provider (Ruby's `Gemfile.lock`, JavaScript's `yarn.lock`/`pnpm-lock.yaml`/`package-lock.json`, Python's `uv.lock`/`poetry.lock`/`requirements.txt`, Go's `go.sum`) — see `plugins.md`, "Autofix, audits, affected tests, and review criteria" for the capability contract.

When a matching lockfile changed, runs each matching provider's audit command (`bundle-audit check --update`, `npm`/`yarn`/`pnpm audit --json`, `pip-audit`, `govulncheck ./...`) and stores the results as the `dependency_audit` workflow artifact. A non-zero exit status is not a step failure — it is how these tools report that vulnerabilities were found, and `dependency_audit`'s `fail_policy` is `:advance` so a broken audit tool never blocks the chain. A clean scan across every scanned ecosystem leaves no `pr_comment_body` in the artifact, so nothing gets posted — a clean scan is a silent no-op. `Steps::PrOpen` posts the formatted findings as a PR comment (alongside the coverage comment) when it opens or updates the PR in `initial`/`retry` workflows.

### dependency_audit_pr_comment

Non-agentic. Posts or updates the formatted dependency-audit comment on an existing PR. Inserted after `dependency_audit` in `pr_comment` and `chat_feedback` workflows, where the PR already exists (mirrors `coverage_pr_comment`). No-ops when the `dependency_audit` artifact has no `pr_comment_body` (no lockfile changed, or every scanned ecosystem was clean) or the Job has no PR yet.

## Preflight grader steps (main_branch_repair)

### preflight_grader_fanout

Non-agentic. Materializes one `preflight_grader` Step per configured grader at the start of a `main_branch_repair` workflow. When the repair was opened for specific failing graders (main branch health records them from main's grader run), only those are materialized, so preflight rechecks just what is broken on main in minutes; with no recorded failing graders, or none of them in the plan, it runs the full set. While main stays broken, a repair still in preflight carries over when main moves instead of being superseded; it is closed only once main reads healthy. Unlike `grader_fanout`, this step:

- Runs **all** configured graders regardless of `when_files_changed` (no PR diff exists before the implement step)
- Does **not** check the `GraderConclusionCache` for reuse (always runs fresh)
- Is not inside a retry loop (no `apply_loop_max_iterations!`)

Resolves its grader plan via `LandingGraderPlan`'s `:ci` phase (`main_branch_repair` is one of `LandingGraderPlan::CI_TRIGGER_KINDS`), the same phase `ci_failure`/`main_grader` use — not the `:landing` phase auto-merge/merge-train use. This matters because a repository can configure a lightweight landing grader and a separate, slower, GitHub-Actions-equivalent CI grader (for example the `ci` variant generated by `type: rspec`, including `:ci_only` specs) that is the one actually reflected in `Repository#ci_health`. Resolving `:landing` here would let preflight report "all required graders passed" without ever re-running the CI-equivalent suite, closing the repair Job on a false positive while the real CI-only failures (and `ci_health`) stayed broken — `MainHealthChangedService.ensure_repair_job!` would then spawn another `main_branch_repair` Job on the very next poll tick, looping indefinitely.

### preflight_grader

Non-agentic. Identical to `grader` but writes logs to `.syrus/grade-output/preflight/<name>.log` to avoid collisions with the main grade loop's per-iteration log files. Preflight graders run like any other grader: from the workflow's immutable source snapshot, in parallel across workers when distributed grading is enabled. A grader declared with `metadata: { preflight_mutates_source: true }` (a formatter, for example) instead runs in the mutable workflow checkout, so a source repair it makes is kept for the implementing agent rather than lost with a temporary checkout.

Preflight graders use the same command-span instrumentation as normal graders. Each one runs with its own test database namespace (`TEST_ENV_NUMBER` and `SYRUS_TEST_DB_NAMESPACE` set to `pf<step id>`, which parallel RSpec workers extend to `pf<step id>-<n>`) so concurrent database-using graders never share mutable state; the files of that namespace are removed when the grader ends, pass or fail.

`preflight_grader_fanout` does not release the whole CI plan at once. Graders run in a bounded number of lanes (default 6, override with `SYRUS_PREFLIGHT_GRADER_WAVE_SIZE`, hard maximum 16), so at most that many are active at once; each grader waits only for the one before it in its lane to settle, whatever its outcome, on top of normal run-host admission. A slow grader holds back its own lane, not the whole batch.

### preflight_grader_collect

Non-agentic. Aggregates preflight grader results using the `GraderOutcome` taxonomy (the latest attempt per grader wins). Outcomes:

- **All required graders passed and the tracked checkout is unchanged:** Sets the `preflight_passed` workflow artifact, cancels all downstream steps (`prepare`, `implement`, the grade loop, `summarize`, `test_plan`, `pr_open`), and returns. The dispatcher advances past the cancelled steps and marks the workflow succeeded. `Workflows::MainBranchRepair#after_success` detects the artifact and marks the repository's `grader_health` **and** `ci_health` healthy (a preflight pass is conclusive for both, since it re-ran the same `:ci`-phase graders that mark `ci_health` broken) without the agent ever running.
- **All required graders passed but changed tracked source files:** Stores the changed paths in `preflight_source_changes` and continues to `implement`, preserving the formatter-produced diff in the workflow checkout. Untracked, ignored, and `.syrus/` output does not count as a source repair.
- **A required grader is `infrastructure_failed`** (worker death, lost result, database lock timeout, ...): the collector inserts a fresh `preflight_grader` Step and Run for just that grader (`infrastructure_retry_attempt`, `retry_of_step_id`, `previous_worker` recorded) plus a replacement collector, and finishes. The budget is `PreflightGraderPolicy.retry_budget` (2) per grader. Only that grader is affected; the Workflow does not fail. Genuine `test_failed` results are never retried as infrastructure.
- **At least one required grader reproducibly failed (`test_failed`):** Stores `preflight_failures` with only the reproducible failures: exact command, outcome, exit metadata, named failing examples (from Test Insights evidence when available), source SHA, Step/Run ids, and the log/JUnit/JSON references. The chain continues to `implement`. Required graders beside them without a conclusive result (a timeout, exhausted infrastructure retries) are stored as `preflight_unproven`; the repair prompt names them as not known to be broken, and the repair's grade loop runs them again.
- **No required grader reproducibly failed and one lacks a conclusive result** (infrastructure retries exhausted, inconclusive, cancelled, blocked, skipped): sets `preflight_inconclusive` and skips downstream steps. `Workflows::MainBranchRepair#after_success` then marks `grader_health` and `ci_health` inconclusive, notifies the operator through the main-inconclusive notification, and closes the anchor Job with `preflight_inconclusive`. No coding repair is spawned from missing execution evidence.

Unlike `grader_collect`, this step never raises `StepFailed`.

A conclusive no-change repair records separate CI and grader evidence
fingerprints. Strict-policy polling suppresses an identical reasserted signal
for the same commit, including when CI and grader results return at different
times, but changed CI checks or grader failures on that commit remain eligible
for a new repair immediately. A later grader workflow is new evidence even
when it reports the same failed grader names.

The next `main_branch_repair` `implement` prompt includes `preflight_failures`
and tells the agent to reproduce the exact failed command(s), run focused
examples against the failure tail first, and commit once the focused checks pass
before any optional full-suite verification. The grade loop that follows is the
broader required gate.

## Coding handoff steps

### grader_fanout / grader_collect

Same as above. In `coding_handoff`, they run inside a retry loop repaired by `coding_handoff_fix`.

### local_mode_handoff_fix

Agentic repair step for `local_mode_handoff` grader failures. The operator's local daemon has already committed and pushed the implementation branch, so this worker workflow owns any grader-failure repair. The step uses the latest grader failure feedback, makes the smallest focused branch changes needed for required graders to pass, commits those changes, and must not route repair back to the originating Local Mode chat.

### apply_suggestions

Non-agentic. Applies structured code-suggestion patches (e.g., from review comments) before the agent responds.

## Step resilience: worker_died replacement retry

When a worker process is killed mid-step (deploy rolling restart, OOM, node eviction), the run is classified as `worker_died`. For **non-agentic** steps (e.g., `prepare`, `push`, `grade`, `auto_merge`), Syrus creates a new Run on the same Step instead of immediately failing it. This repeats up to `Run::WORKER_DIED_STEP_MAX_RETRIES` (3) times before the step fails normally and the operator sees the Retry button.

The replacement is scheduled through `AutoRetryAttempt`/`AutoRetryJob`, not dispatched synchronously from the failed Run callback. Worker affinity is cleared before the replacement Run is created, so queue placement can choose a fresh worker instead of returning to the host that just lost the Run. Scheduling uses deterministic per-Run jitter within `Run::WORKER_DIED_STEP_RETRY_JITTER_SECONDS` to smooth rolling-restart bursts while still starting replacement work quickly.

**Agentic steps** (e.g., `implement`, `respond`) do not use this worker-loss replacement policy. They use the work-engine reconciler's session-resume path so the agent can pick up where it left off with prior conversation context intact. Successful provider session transcripts are retained until the normal `ProviderSession::RETAIN_AFTER_TERMINAL` pruning window expires so later workflow steps can rehydrate resume state after worker movement or deploys.

If Codex resume state is unavailable (`thread/resume failed`, missing rollout JSONL, or equivalent), Syrus classifies the failure as `agent_resume_unavailable`. Automatic failed-step retries carry an explicit no-resume marker so step-specific session fallbacks cannot keep selecting the same stale provider thread. Short synthesis steps such as `test_plan` may retry once in a fresh provider session using bounded durable context from the Job, PR summary, and implementation diff before falling back to deterministic artifacts.

If an agent CLI starts before Syrus finishes delivering the stdin prompt, the
provider may fail immediately with messages such as `no stdin data received`,
`Input must be provided either through stdin`, or `No deferred tool marker found
in the resumed session`. Syrus classifies these as `stdin_race_failed`, a
retryable infrastructure failure, so operators can distinguish prompt-delivery
races from genuine agent/application errors and automatic retry scheduling can
handle them through the normal retryable-failure path.

Retry scheduling for agentic steps is handled by `WorkEngine::RepairExecutor`, which creates `AutoRetryAttempt` rows and enqueues `AutoRetryJob` so retry classification and remediation stay under unified work-engine authority.

The replacement retry count is per-step per-workflow, not per-job. Each step failure classification is persisted as a `RunFailureClassification` row so the reaper and `RunJob` can accurately count prior retries.

## Grader outcome taxonomy

Every grader Step records one persisted `outcome` (and `outcome_reason`) in its
details, and `grader_collect` copies both into each iteration entry:

| Outcome | Meaning |
| --- | --- |
| `passed` | The grader succeeded. |
| `test_failed` | A valid exit status (integer 0..255, non-zero) **and** captured failure evidence (log output, log artifact, or JUnit/JSON reference). |
| `infrastructure_failed` | Worker death, disk full, setup/dependency-install failure, database lock or resource contention. |
| `inconclusive` | Missing or invalid exit status, timeout, lost result transport, or a non-zero exit with no captured evidence. |
| `cancelled` | Stopped or killed by an operator or the system. |

Classification evidence (raw command, source SHA, worker identity, exit status,
timeout/cancellation metadata, log/JUnit/JSON references) is kept alongside the
outcome. `GraderOutcome` (`app/services/grader_outcome.rb`) is the single
classifier.

### Effect on main health and repair admission

Only `test_failed` graders can set `grader_health` to `broken`, record failed
grader names, change main-health state, or let `MainHealthChangedService`
admit a repair Job. `infrastructure_failed` and `inconclusive` results settle
main health as `inconclusive` (or leave it `unknown` and enqueue a
replacement check for worker interruptions) and never spawn repair. A missing
or invalid exit status can never mark `ci_health` or `grader_health` broken.
Timeouts are always `inconclusive`: the per-repository
`treat_grader_timeouts_as_failures` setting no longer promotes them to a main
health failure or repair admission.
