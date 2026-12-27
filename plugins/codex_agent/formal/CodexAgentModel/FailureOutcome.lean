/-!
# Structured Codex failure outcomes

Models `CodexErrorClassifier#outcome` and the event fold in
`CodexInvocation#merge_event_update!`. Only parsed status/code fields affect
classification. `beforeGenericOverwrite` is the pre-fix counterexample: a
later generic event erased an authentication outcome.

The safety property is limited to usage and authentication failures, so the
Ruby classifier's `model_unsupported` and `content_refusal` result branches
are intentionally represented by `generic`; neither participates in defer,
escalation, or preservation of the specific outcomes proved here. The
`error_bodies` mirror is abstracted to its normalized `(code, status)` output:
JSON parsing, the top-level payload, and its nested `error` object are covered
by the recorded-payload conformance fixture and Ruby regression specs rather
than reimplemented as a JSON parser in Lean.
-/
namespace CodexAgentModel.FailureOutcome

inductive Outcome where | generic | auth | usage | serverError deriving DecidableEq, Repr

def classify (code : String) (status : Nat) : Outcome :=
  if ["usage_limit_reached", "insufficient_quota", "usage_not_included"].contains code then .usage
  else if ["token_expired", "token_invalidated", "invalid_api_key", "authentication_error", "unauthorized"].contains code || status == 401 then .auth
  else if status >= 500 then .serverError
  else .generic

def merge (prior incoming : Outcome) : Outcome :=
  if incoming == .generic && prior != .generic then prior else incoming

def action : Outcome → String
  | .usage => "defer"
  | .auth => "escalate"
  | .serverError => "fail"
  | .generic => "fail"

def beforeGenericOverwrite (_prior incoming : Outcome) : Outcome := incoming

theorem structured_server_error : classify "server_error" 500 = .serverError := by decide
theorem usage_defers : action (classify "usage_limit_reached" 0) = "defer" := by decide
theorem auth_escalates : action (classify "" 401) = "escalate" := by decide
theorem specific_survives_generic (o : Outcome) (h : o != .generic) : merge o .generic = o := by simp [merge, h]
example : beforeGenericOverwrite .auth .generic = .generic := by decide

end CodexAgentModel.FailureOutcome
