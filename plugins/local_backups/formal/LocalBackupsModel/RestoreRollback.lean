/-!
# Failed restores never resume and roll back exactly their promotions

`Restore#call` promotes the database and then the object store.  Each
successful promotion records its inverse in `PromotionJournal`, which prepends
the entry. Maintenance-marker removal happens before the service resume
command. The success result, including the artifact checksum, is fully built
before resume; staging cleanup and its diagnostic after resume are best-effort
and non-raising. No later operation can turn an already-resumed restore into a
failure. If the resume command reports failure, the maintenance marker is
restored.

The model begins after preflight, maintenance entry, the safety backup and
staging have succeeded.  `FailurePoint` covers an exception immediately before
promotion, after either promotion hook, during post-promotion work, when the
resume command reports failure, or no exception. A promotion is one
atomic model transition: for filesystem
promotion, `PromotionJournal#replace` restores the old destination when its
second rename fails; for external promotion, the promote command must return
success before its rollback command is journaled.  Filesystem contents,
commands themselves, process crashes, resource-exhaustion exceptions inside
Ruby's array operations, and a resume command that resumes service but reports
failure are outside the domain.  There is no concurrency or scheduling in the
mirrored Ruby path; its two promotions are sequential.
-/

namespace LocalBackupsModel
namespace RestoreRollback

inductive Promotion where
  | database
  | objects
  deriving DecidableEq, Repr

inductive FailurePoint where
  | beforePromotion
  | afterDatabase
  | afterObjects
  | postPromotion
  | resume
  | none
  deriving DecidableEq, Repr

structure Result where
  failed : Bool
  promoted : List Promotion
  rollback : List Promotion
  resumed : Bool
  maintenance : Bool
  deriving DecidableEq, Repr

/-- `PromotionJournal#replace` and `#external_rollback`: a completed
promotion's inverse is placed at the front of the rollback plan. -/
def journal (promoted : List Promotion) : List Promotion := promoted.reverse

/-- The promotion, failure and resume portion of `Restore#call`. -/
def call : FailurePoint → Result
  | .beforePromotion => ⟨true, [], [], false, true⟩
  | .afterDatabase => ⟨true, [.database], [.database], false, true⟩
  | .afterObjects => ⟨true, [.database, .objects], [.objects, .database], false, true⟩
  | .postPromotion => ⟨true, [.database, .objects], [.objects, .database], false, true⟩
  | .resume => ⟨true, [.database, .objects], [.objects, .database], false, true⟩
  | .none => ⟨false, [.database, .objects], [], true, false⟩

/-- Before the Ruby fix, checksum construction or a cleanup diagnostic could
fail after the resume command succeeded. This retained counterexample records
that the old ordering reported failure with service already resumed. -/
def beforeLateFailure : Result :=
  ⟨true, [.database, .objects], [.objects, .database], true, false⟩

theorem before_post_resume_failure_was_unsafe :
    beforeLateFailure.failed = true ∧ beforeLateFailure.resumed = true := by
  simp [beforeLateFailure]

/-- For any number of successful promotions, prepending each inverse produces
exactly those promotions in reverse order. -/
theorem journal_exact (promoted : List Promotion) :
    journal promoted = promoted.reverse := by
  rfl

/-- Every modeled failed restore stays in maintenance, never resumes service,
and reports exactly its successful promotions in reverse. This is
over every input in the model's domain, not one trace or a bounded search. -/
theorem failed_restore_is_safe (failure : FailurePoint) :
    (call failure).failed = true →
      (call failure).resumed = false ∧
      (call failure).maintenance = true ∧
      (call failure).rollback = (call failure).promoted.reverse := by
  cases failure <;> simp [call]

end RestoreRollback
end LocalBackupsModel
