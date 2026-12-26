/-!
# Structured Claude failure outcomes

This model proves the issue's authentication and exhausted-usage-window
property. `ClaudeInvocation#api_error_outcome` also returns
`model_unsupported`, `prompt_too_long`, and `policy_refusal`; those branches
are intentionally represented by `generic` because they are outside this
property's defer/escalate claim. In particular, the provider-message check
used only by `prompt_too_long` is excluded, while the structured `error`,
`apiErrorStatus`, rate-limit status, and rate-limit type fields used by this
property are modeled directly. Recorded-payload conformance covers the Ruby
field extraction.
-/
namespace ClaudeAgentModel.FailureOutcome

inductive Outcome where | generic | auth | usage deriving DecidableEq, Repr

def classify (error : String) (status : Nat) (windowStatus windowType : String) : Outcome :=
  if windowStatus == "rejected" && ["five_hour", "seven_day", "seven_day_opus", "seven_day_sonnet", "overage"].contains windowType then .usage
  else if error == "authentication_failed" || status == 401 then .auth
  else .generic

def action : Outcome → String | .usage => "defer" | .auth => "escalate" | .generic => "fail"

theorem rejected_usage_window_defers : action (classify "rate_limit" 429 "rejected" "five_hour") = "defer" := by decide
theorem transient_429_fails : classify "rate_limit" 429 "allowed" "five_hour" = .generic := by decide
theorem auth_escalates : action (classify "authentication_failed" 0 "" "") = "escalate" := by decide

end ClaudeAgentModel.FailureOutcome
