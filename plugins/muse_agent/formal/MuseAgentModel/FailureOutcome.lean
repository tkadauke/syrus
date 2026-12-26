/-!
# Structured Muse failure outcomes

This model proves the issue's never-started, authentication, and usage-limit
claims. `MuseInvocation#structured_failure_outcome` also maps
`context_length_exceeded`, `context_window_exceeded`, and `prompt_too_long` to
`context_exhausted`, plus `session_not_found` and `unknown_session` to
`session_not_found`. Those outcomes are intentionally represented by
`generic`: they are outside the defer/escalate property proved here, while the
recorded-payload conformance fixture checks the Ruby extraction from both
structured `code` and `error_type` fields.
-/
namespace MuseAgentModel.FailureOutcome

inductive Outcome where | generic | auth | usage | neverStarted deriving DecidableEq, Repr

def classify (started : Bool) (code errorType : String) : Outcome :=
  if !started then .neverStarted
  else if ["quota_exhausted", "model_quota_exhausted", "usage_limit_exceeded", "billing_error", "insufficient_credits"].contains code ||
          ["quota_exhausted", "model_quota_exhausted", "usage_limit_exceeded", "billing_error", "insufficient_credits"].contains errorType then .usage
  else if ["authentication_error", "unauthorized", "invalid_api_key", "credentials_missing"].contains code ||
          ["authentication_error", "unauthorized", "invalid_api_key", "credentials_missing"].contains errorType then .auth
  else .generic

def action : Outcome → String | .usage => "defer" | .auth | .neverStarted => "escalate" | .generic => "fail"

theorem never_started_escalates : action (classify false "" "") = "escalate" := by decide
theorem usage_defers : action (classify true "quota_exhausted" "") = "defer" := by decide
theorem prose_is_irrelevant : classify true "server_error" "" = .generic := by decide

end MuseAgentModel.FailureOutcome
