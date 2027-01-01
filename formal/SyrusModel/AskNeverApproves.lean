/-!
# An "ask" decision never runs the effect without a confirmation

Requirements: "Ask never becomes implicit approval"; "Deny, allow, and ask
precedence follows the declared policy"; "Plugin-contributed capabilities
cannot bypass the evaluator."

`Permissions::PolicyEvaluator` decides `allow`, `ask` or `deny`. Any matching
deny in any layer wins, matching and scope-normalization failures fail closed,
over-broad allows are dropped, and non-delegable rules cap the result. The MCP
gate (`Mcp::Tools::AuthorizationSupport.authorization_gate`) returns a
retryable refusal if durable permission rules cannot be read. Otherwise it
acts on the decision on four paths:

* scheduled runs (`ScheduledAuthorization`): `allow` runs the tool; `deny`,
  and every routing outcome of `ask` (created, reused, cooldown, cap), return a
  response instead of running it;
* operator and coworker chats (`AuthorizationRequest`): `deny` raises; `allow`
  runs; `ask` always yields a request (an equivalent existing one or a new one),
  and the gate runs the tool only when there is none;
* coworker tools whose effect *is* the owner's confirmation card
  (`approval_effect_backed?`, consulted only on the coworker path,
  `pending_coworker_approval`): the policy is still evaluated, `deny` raises,
  and `ask` lets the tool run because what it does is create that card;
* operator-chat tools registered as a pending action (`pending_actor_approval`
  on `pending_action_tool?`, including the explicit mapping from the outcome
  override request to its confirmation action): the gate evaluates the policy through
  `AuthorizationRequest#decision`, which creates no request. A deny decided by
  a rule (the user's own, or a non-delegable ceiling) raises; `allow` and
  `ask` let the tool run without a second, redundant request. Its effect is
  creating the confirmation card, and the action executes only on the
  operator's confirmation. A deny no rule decided -- a scope that does not
  resolve, a role default -- is left to the tool, which refuses with its own
  explanation (a missing Job, a mode the tool needs); the model's `deny` is
  the rule-decided one.

The paths here are first submissions. Scheduled replay under an already
claimed invocation is a confirmed effect, outside this ask decision.
It requires the descriptor, claim state, Run, claimant, key, tool and
fingerprint to match or raises before dispatch. Claim-time revalidation
owns the policy check, so replay does not consume another lease use.
Workflow descriptor lookup and argument-derived resource scope feed the
policy input. Missing descriptors are outside the gated domain.

Bug history: the pending-action path used to return before evaluating the
policy, so a deny rule on such a tool still produced a card the user could
confirm (`runsBefore`, `chat_pending_action_ignores_deny`).

Proved: every path evaluates the policy (`evaluates_every_path`), a deny never
runs a tool on any path (`deny_never_runs`), and on every path the effect runs
on `ask` only for a tool whose effect is a confirmation card
(`ask_runs_only_confirmation_tools`). An unavailable durable-rule read never
runs the tool (`unavailable_rules_never_run`). Out of scope: essential and
`ungated` tools and local-mode actions, which the gate also passes without a
generic request (essentials are non-deniable by design; local-mode actions are
evaluated inside the tool). The trust boundary: `approval_effect` is a
declaration, and a plugin tool definition can declare it (NY12).
-/

namespace SyrusModel
namespace AskNeverApproves

inductive Policy where | allow | ask | deny deriving DecidableEq, Repr

inductive Path where
  | scheduled
  | chat
  /-- Coworker path, `approval_effect_backed?`: policy evaluated. -/
  | confirmationTool
  /-- Operator-chat path, `pending_action_tool?`: policy evaluated with
      `request_on_ask: false`. -/
  | chatPendingAction
  deriving DecidableEq, Repr

/-- The gate evaluates the policy on this path: every path now. -/
def evaluates : Path → Bool
  | _ => true

/-- Before: the pending-action path returned before evaluating the policy. -/
def evaluatesBefore : Path → Bool
  | .chatPendingAction => false
  | _ => true

/-- The tool's only effect is creating the owner's confirmation card. -/
def effectIsCard : Path → Bool
  | .confirmationTool | .chatPendingAction => true
  | _ => false

/-- What `AuthorizationRequest#call` returns on `ask`: an existing
    equivalent request or a new one, never none. -/
def requestOnAsk : Bool := true

/-- Whether the gate lets the tool body run. -/
def runs : Path → Policy → Bool
  | _, .deny => false
  | _, .allow => true
  | .scheduled, .ask => false
  | .chat, .ask => !requestOnAsk
  | .confirmationTool, .ask => true
  /- `request_on_ask: false`: no request, the tool creates the card. -/
  | .chatPendingAction, .ask => true

/-- The outer authorization gate fails closed when durable permission rules
    cannot be read. `runs` describes the successfully evaluated inner paths. -/
def gateRuns (rulesReadable : Bool) (path : Path) (policy : Policy) : Bool :=
  rulesReadable && runs path policy

theorem unavailable_rules_never_run (p : Path) (d : Policy) :
    gateRuns false p d = false := by
  simp [gateRuns]

/-- Before: the pending-action path ran whatever the decision. -/
def runsBefore : Path → Policy → Bool
  | .chatPendingAction, _ => true
  | p, d => runs p d

theorem evaluates_every_path (p : Path) : evaluates p = true := rfl

/-- A deny never runs a tool, on any path. -/
theorem deny_never_runs (p : Path) : runs p .deny = false := by
  cases p <;> rfl

/-- On every path, a deny at most creates a confirmation card (vacuous now:
    a deny runs nothing). -/
theorem deny_runs_only_card (p : Path) (h : runs p .deny = true) : effectIsCard p = true := by
  simp [deny_never_runs] at h

/-- Before, a deny at most created a confirmation card. -/
theorem deny_runs_only_card_before (p : Path) (h : runsBefore p .deny = true) :
    effectIsCard p = true := by
  cases p <;> first | rfl | simp_all [runsBefore, runs]

/-- Before, a deny was honoured only where the policy was evaluated. -/
theorem deny_never_runs_before (p : Path) (he : evaluatesBefore p = true) :
    runsBefore p .deny = false := by
  cases p <;> simp_all [evaluatesBefore, runsBefore, runs]

/-- Finding (before): the operator-chat pending-action path ran on a deny. -/
theorem chat_pending_action_ignores_deny : runsBefore .chatPendingAction .deny = true := by decide

/-- After: that path refuses on a deny. -/
theorem chat_pending_action_refuses_deny : runs .chatPendingAction .deny = false := by decide

/-- Was: `p = .confirmationTool`. -/
theorem ask_runs_only_confirmation_tools (p : Path) (h : runs p .ask = true) : effectIsCard p = true := by
  cases p <;> simp_all [runs, requestOnAsk, effectIsCard]

/-- The fix changes only the deny case: allow and ask behave as before. -/
theorem fix_only_refuses (p : Path) (d : Policy) (h : d ≠ .deny) : runs p d = runsBefore p d := by
  cases p <;> cases d <;> simp_all [runs, runsBefore]

/-- Precedence: a deny in any layer is decisive. -/
def combine (layers : List Policy) (innermost : Policy) : Policy :=
  if layers.contains .deny then .deny else innermost

theorem any_deny_wins (layers : List Policy) (inner : Policy) (h : Policy.deny ∈ layers) :
    combine layers inner = .deny := by
  simp [combine, h]

end AskNeverApproves
end SyrusModel
