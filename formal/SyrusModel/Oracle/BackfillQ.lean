import SyrusModel.IsolatedRepro
import SyrusModel.Oracle.Protocol

/-!
# Isolated repro dismissal as an oracle model (formal/ORACLE.md)

`IsolatedRepro` compares two rules for dismissing a required-grader failure
from same-SHA isolated repro attempts of its one failing test. The code is
`dismissAny` (NY60 A): any attempt that reproduced keeps the failure; the
earlier most-recent-wins rule, `dismissLatest`, is the counterexample.

An input is one attempt sequence from `seqs 4`, oldest first, `true` for an
attempt that reproduced the failure. The answer is whether the failure is
dismissed.

`fixture_answers_are_the_proofs` ties the answers to the model: every case
answers `dismissAny`, the laundering sequence of `latest_rule_launders` is
among the cases and is not dismissed, and the rule differs from the old
`dismissLatest` exactly on the sequences where an earlier attempt reproduced
and the last one did not.
-/

namespace SyrusModel
namespace Oracle
namespace IsolatedReproOracle

open Lean
open IsolatedRepro

structure Input where
  /-- Same-SHA isolated repro attempts for the one failing test, oldest
  first: `true` if that attempt reproduced the failure. -/
  attempts : List Bool
  deriving ToJson, FromJson

structure Output where
  /-- The grader failure is dismissed. -/
  dismissed : Bool
  deriving ToJson, FromJson, BEq

def answer (i : Input) : Output := { dismissed := dismissAny i.attempts }

def cases : List Input := (seqs 4).map fun as => ⟨as⟩

/-- An earlier attempt reproduced, the last one did not. -/
def laundered (as : List Bool) : Bool := as.contains true && as.getLast? == some false

theorem fixture_answers_are_the_proofs :
    cases.any (fun c => c.attempts == [true, true, false] && !(answer c).dismissed) = true ∧
    (seqs 4).all (fun as => (dismissLatest as != dismissAny as) == laundered as) = true := by
  constructor <;> native_decide

#guard cases.length == 31
-- No attempt at all is no evidence: the failure stands.
#guard (answer ⟨[]⟩).dismissed == false
-- One clean attempt dismisses.
#guard (answer ⟨[false]⟩).dismissed == true
-- A later reproduction un-dismisses an earlier clean attempt.
#guard (answer ⟨[false, true]⟩).dismissed == false
-- NY60 A: a later clean attempt does not dismiss an earlier reproduction.
#guard (answer ⟨[true, false]⟩).dismissed == false

def model : Model := Model.ofFn "isolated_repro" .fixture answer cases

end IsolatedReproOracle

/-- The models of this module. -/
def backfillQModels : List Model := [IsolatedReproOracle.model]

#guard backfillQModels.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome

end Oracle
end SyrusModel
