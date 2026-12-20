/-!
# A failed restore stays in maintenance and rolls back exactly its promotions

This models `Recovery::Restore#call` after maintenance has been entered and
`Recovery::PromotionJournal`: promotions run in order, a failed promotion
stops the call, each successful promotion is prepended to the journal, and
service resumes only after every promotion and the post-promotion checks pass.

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

/-- The maintenance marker is the service-availability gate.  Ruby removes it
only after the post-promotion checks and resume command both succeed. -/
def restore (steps : List Promotion) (postSucceeds resumeSucceeds : Bool) : Result :=
  let promoted := promote steps
  let succeeded := promoted.completed && postSucceeds && resumeSucceeds
  ⟨!succeeded, succeeded, promoted.journal⟩

/-- A failed restore never resumes service. -/
theorem failed_never_resumes (steps : List Promotion) (postSucceeds resumeSucceeds : Bool)
    (h : (restore steps postSucceeds resumeSucceeds).failed = true) :
    (restore steps postSucceeds resumeSucceeds).resumed = false := by
  cases hp : (promote steps).completed <;>
    cases hpost : postSucceeds <;>
    cases hresume : resumeSucceeds <;>
    simp [restore, hp, hpost, hresume] at h ⊢

/-- The journal is exactly the successfully promoted prefix, reversed. -/
theorem journal_eq_successful_prefix_reverse (steps : List Promotion) :
    (promote steps).journal =
      ((steps.takeWhile (fun step => step.succeeds)).map (·.name)).reverse := by
  induction steps with
  | nil => rfl
  | cons step rest ih =>
      cases hs : step.succeeds <;> simp [promote, hs, ih]

/-- Consequently rollback undoes exactly what was promoted, in reverse. -/
theorem rollback_eq_successful_prefix_reverse (steps : List Promotion) (postSucceeds resumeSucceeds : Bool) :
    (restore steps postSucceeds resumeSucceeds).rollback =
      ((steps.takeWhile (fun step => step.succeeds)).map (·.name)).reverse := by
  simp [restore, journal_eq_successful_prefix_reverse]

end RestoreRollback
end LocalBackupsModel
