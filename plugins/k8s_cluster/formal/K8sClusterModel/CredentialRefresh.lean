/-!
# OIDC credential refresh keeps the newest received refresh token

Models `K8sCluster::CredentialRefresher#refresh_locked!`,
`#persist_rotated_refresh_token!`, and `#post_refresh` as the externally
observable steps of one serialized refresh: discovery, the token request,
response parsing, receipt of a rotated refresh token, ID-token validation,
kubeconfig parsing, and expiry validation. `Outcome` names every failure point.

`before_missing_id_loses_rotated_token` is the old Ruby counterexample: the
provider rotated and Syrus received the new token, but a missing `id_token`
discarded it. `after_keeps_newest_received` proves over every outcome that the
stored token is the newest refresh token Syrus received. `unknown_response_needs_operator`
proves that timeouts, dropped responses, and unreadable successful responses
after the request require operator action; the provider may have rotated, but
Syrus received no token it could store. Persistence and the cluster row lock
are assumptions supplied by Active Record and the calling Ruby method, not
modelled here.
-/

namespace K8sClusterModel
namespace CredentialRefresh

inductive Token where | old | rotated deriving DecidableEq, Repr

inductive ProviderTokenState where | oldValid | rotated deriving DecidableEq, Repr

inductive Status where | healthy | failed | operatorActionRequired deriving DecidableEq, Repr

inductive Outcome where
  | discoveryFailure
  | rejected
  | malformedResponse
  | missingIdToken
  | kubeconfigParseFailure
  | noFutureExpiry
  | success
  | readTimeout
  | droppedResponse
  deriving DecidableEq, Repr

structure Result where
  stored : Token
  provider : ProviderTokenState
  status : Status
  deriving DecidableEq, Repr

/-- The provider rotated and Syrus parsed the new refresh token in these
outcomes. Later validation determines whether the whole refresh succeeds. -/
def receivedRotated : Outcome → Bool
  | .missingIdToken | .kubeconfigParseFailure | .noFutureExpiry | .success => true
  | _ => false

/-- Once the provider accepts the token request it may invalidate the old
token, including when the response never reaches Syrus. -/
def providerState : Outcome → ProviderTokenState
  | .discoveryFailure | .rejected => .oldValid
  | _ => .rotated

/-- The old implementation saved both tokens only after every validation. -/
def beforeRefresh (outcome : Outcome) : Result :=
  if outcome == .success then ⟨.rotated, providerState outcome, .healthy⟩
  else if outcome == .readTimeout || outcome == .droppedResponse then
    ⟨.old, providerState outcome, .operatorActionRequired⟩
  else ⟨.old, providerState outcome, .failed⟩

/-- The fixed implementation saves a received rotated refresh token before it
reads or validates the ID token. -/
def afterRefresh (outcome : Outcome) : Result :=
  let stored := if receivedRotated outcome then Token.rotated else .old
  let status :=
    if outcome == .success then Status.healthy
    else if outcome == .malformedResponse || outcome == .readTimeout || outcome == .droppedResponse then
      .operatorActionRequired
    else .failed
  ⟨stored, providerState outcome, status⟩

example : (beforeRefresh .missingIdToken).stored = .old := by decide
example : receivedRotated .missingIdToken = true := by decide

/-- Counterexample for the old Ruby: the newest token Syrus received was not
the one it retained. -/
theorem before_missing_id_loses_rotated_token :
    (beforeRefresh .missingIdToken).stored ≠ .rotated := by decide

/-- For every refresh outcome, a received rotation is retained; without a
received rotation the old stored token remains. -/
theorem after_keeps_newest_received (outcome : Outcome) :
    (afterRefresh outcome).stored = if receivedRotated outcome then .rotated else .old := by
  cases outcome <;> decide

/-- A request whose response is unreadable or lost may have rotated at the
provider, but is always surfaced as requiring operator action rather than
healthy. -/
theorem unknown_response_needs_operator (outcome : Outcome)
    (unknown : outcome = .malformedResponse ∨ outcome = .readTimeout ∨ outcome = .droppedResponse) :
    (afterRefresh outcome).provider = .rotated ∧
      (afterRefresh outcome).status = .operatorActionRequired := by
  rcases unknown with rfl | rfl | rfl <;> decide

end CredentialRefresh
end K8sClusterModel
