/-!
# Retrying an isolated repro until it passes does not dismiss (NY60 A)

`Adjudicators::IsolatedReproDismissal` dismisses a required-grader failure
when every failing test has a same-SHA isolated repro record that did not
reproduce. `IsolatedReproRecorder` keeps the agent honest about each attempt
(Syrus derives and runs the command itself, at the graded SHA), but the
agent decides how many attempts to make.

The test_insights provider (`TestEvidence.isolated_repro_evidence`) used to
answer with the most recent attempt (`dismissLatest`), so an agent could
re-run a failing test until one run passed and have the failure dismissed
although an earlier run at the same SHA reproduced it
(`latest_rule_launders`). The operator chose (NY60 A) that any reproducing
attempt wins: the provider answers with a reproducing attempt when there is
one, so the decision is `dismissAny`. It never dismisses a test that
reproduced (`any_rule_never_dismisses_reproduced`) and still dismisses one
that never did (`any_rule_keeps_clean_dismissals`).
-/

namespace SyrusModel
namespace IsolatedRepro

/-- One attempt: `true` if it reproduced the failure. -/
abbrev Attempt := Bool

/-- Today: the most recent attempt decides. -/
def dismissLatest (as : List Attempt) : Bool :=
  match as.getLast? with
  | some r => !r
  | none => false

/-- Stricter: dismiss only if attempts exist and none reproduced. -/
def dismissAny (as : List Attempt) : Bool := !as.isEmpty && as.all (· == false)

def seqs : Nat → List (List Attempt)
  | 0 => [[]]
  | n + 1 => [[]] ++ [true, false].flatMap fun a => (seqs n).map (a :: ·)

theorem latest_rule_launders : dismissLatest [true, true, false] = true := by decide

theorem any_rule_never_dismisses_reproduced :
    (seqs 6).all (fun as => !as.contains true || !dismissAny as) = true := by native_decide

theorem any_rule_keeps_clean_dismissals :
    (seqs 6).all (fun as => !(as ≠ [] && !as.contains true) || dismissAny as) = true := by native_decide

end IsolatedRepro
end SyrusModel
