/-!
# A failed restore stays in maintenance and rolls back exactly its promotions

This models `Recovery::Restore#call` after maintenance has been entered and
`Recovery::PromotionJournal`: promotions run in order, a failed promotion
stops the call, each successful promotion is prepended to the journal, and
the resume command runs only after every promotion and the post-promotion
checks pass.  Its process result and its externally visible side effect are
separate because an operator command can resume workloads and then fail.

The proofs range over an arbitrary list of promotion outcomes, not only the
database and object promotions used by Ruby.  Staging, validation, token
verification, entering/draining maintenance, and the safety backup are
abstracted as failures before the empty journal; they cannot resume service.
The external rollback command's own behavior is outside this model: the
journal promises the exact reverse-order instructions, not that an operator's
later execution of an external command succeeds.
-/

namespace LocalBackupsModel
namespace RestoreRollback

structure Promotion where
  name : String
  succeeds : Bool
  deriving DecidableEq, Repr

structure PromotionResult where
  completed : Bool
  journal : List String
  deriving DecidableEq, Repr

/-- Run promotions in call order.  `journal` has rollback order, matching
`PromotionJournal#replace` and `#external_rollback`'s `unshift`. -/
def promote : List Promotion → PromotionResult
  | [] => ⟨true, []⟩
  | step :: rest =>
      if step.succeeds then
        let result := promote rest
        ⟨result.completed, result.journal ++ [step.name]⟩
      else
        ⟨false, []⟩

structure Result where
  failed : Bool
  resumed : Bool
  rollback : List String
  deriving DecidableEq, Repr

/-- Ruby trusts the resume command's exit status, but a command's service side
effect can occur before it returns failure. -/
def restore (steps : List Promotion) (postSucceeds resumeSucceeds resumeSideEffect : Bool) : Result :=
  let promoted := promote steps
  let resumeAttempted := promoted.completed && postSucceeds
  let succeeded := resumeAttempted && resumeSucceeds
  ⟨!succeeded, resumeAttempted && resumeSideEffect, promoted.journal⟩

/-- The unfixed Ruby has the reported violation: the resume command makes
service live, then returns failure, so restore fails on promoted state. -/
theorem before_failed_resume_can_have_resumed :
    let result := restore [⟨"database", true⟩, ⟨"objects", true⟩] true false true
    result.failed = true ∧ result.resumed = true := by
  decide

/-- A failed restore cannot resume service under the unverified deployment
contract that a command has no resume side effect unless it succeeds. -/
theorem failed_never_resumes_if_resume_atomic
    (steps : List Promotion) (postSucceeds resumeSucceeds resumeSideEffect : Bool)
    (atomic : resumeSideEffect = true → resumeSucceeds = true)
    (h : (restore steps postSucceeds resumeSucceeds resumeSideEffect).failed = true) :
    (restore steps postSucceeds resumeSucceeds resumeSideEffect).resumed = false := by
  cases hp : (promote steps).completed <;>
    cases hpost : postSucceeds <;>
    cases hresume : resumeSucceeds <;>
    cases heffect : resumeSideEffect <;>
    simp [restore, hp, hpost, hresume, heffect] at atomic h ⊢

/-- The journal is exactly the successfully promoted prefix, reversed. -/
theorem journal_eq_successful_prefix_reverse (steps : List Promotion) :
    (promote steps).journal =
      ((steps.takeWhile (fun step => step.succeeds)).map (·.name)).reverse := by
  induction steps with
  | nil => rfl
  | cons step rest ih =>
      cases hs : step.succeeds <;> simp [promote, hs, ih]

/-- Consequently rollback undoes exactly what was promoted, in reverse. -/
theorem rollback_eq_successful_prefix_reverse (steps : List Promotion)
    (postSucceeds resumeSucceeds resumeSideEffect : Bool) :
    (restore steps postSucceeds resumeSucceeds resumeSideEffect).rollback =
      ((steps.takeWhile (fun step => step.succeeds)).map (·.name)).reverse := by
  simp [restore, journal_eq_successful_prefix_reverse]

end RestoreRollback
end LocalBackupsModel
