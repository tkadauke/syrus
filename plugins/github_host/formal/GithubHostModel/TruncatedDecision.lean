import SyrusModel.RepositoryContentChain

/-!
# A truncated repository answer is never accepted by a decision

This builds on the core provider-chain model rather than reproducing it. The
chain may preserve a truncated partial in its raised error for display callers;
the decision boundary modelled here accepts only a complete value and rejects
every raised result. `beforeDecision` models the tempting bug in which a caller
rescues `Truncated` and treats its fragment as complete.

Proved for every provider list, of arbitrary length: a decision over the
chain's result never returns `acceptedPartial`. The paired counterexample shows
that the former rescue pattern accepts a one-provider truncated fragment.
-/

namespace GithubHostModel
namespace TruncatedDecision

open SyrusModel.RepositoryContentChain

inductive Decision where
  | accepted (value : Nat)
  | rejected
  | acceptedPartial (fragment : Nat)
  deriving DecidableEq, Repr

/-- The safe boundary used by non-display callers: raised answers are not data. -/
def afterDecision : Result → Decision
  | .value value => .accepted value
  | .raised _ => .rejected

/-- The former rescue pattern, which mistakes a truncated fragment for data. -/
def beforeDecision : Result → Decision
  | .value value => .accepted value
  | .raised (.truncated fragment) => .acceptedPartial fragment
  | .raised _ => .rejected

theorem after_chain_never_accepts_partial (answers : List Answer) (fragment : Nat) :
    afterDecision (chain answers) != .acceptedPartial fragment := by
  cases h : chain answers <;> simp [afterDecision]

theorem before_chain_accepts_partial :
    beforeDecision (chain [.truncated 7]) = .acceptedPartial 7 := by
  decide

end TruncatedDecision
end GithubHostModel
