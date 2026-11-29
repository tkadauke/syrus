/-!
# Renaming a closure reason never changes what a stored Job means

Main's closure-reason registry renamed `no_changes` to `not_needed` (and
`promotion_landed`, `replaced`, `operator_cancelled`, `preempted`), writing
new closes under the new names (`Job#close_with_reason!` normalizes) while a
one-off backfill an admin runs rewrites stored rows. Until it runs, the store
holds both names. The deciding readers (`SatisfactionModes::Landed`,
`Job#dependency_succeeded?`, `Epic#complete?`) compared the raw stored name
against the new names only, so a stored `no_changes` close stopped being a
success (F170).

Reasons are the old and new names; `normalize` is `ClosureReason.normalize`.
A verdict is a function of the reason. Proved: reading through `normalize`
gives a stored legacy name exactly the verdict of the name it was renamed to,
so the backfill (rewriting each row to `normalize` of its reason) changes no
verdict; the raw reader disagrees on `no_changes`.
-/

namespace SyrusModel
namespace ClosureRename

inductive R
  | noChanges | notNeeded | promotionLanded | prMerged | replaced | superseded
  | operatorCancelled | cancelled | preempted | externalPrClosed | externalPrMerged
  deriving DecidableEq, Repr

def normalize : R → R
  | .noChanges => .notNeeded
  | .promotionLanded => .prMerged
  | .replaced => .superseded
  | .operatorCancelled => .cancelled
  | .preempted => .externalPrClosed
  | r => r

/-- Success verdict over registered (new) names. -/
def successNew : R → Bool
  | .notNeeded | .prMerged | .externalPrMerged => true
  | _ => false

def rawReader (r : R) : Bool := successNew r
def fixedReader (r : R) : Bool := successNew (normalize r)

theorem normalize_idem (r : R) : normalize (normalize r) = normalize r := by
  cases r <;> rfl

/-- The backfill rewrites a row to `normalize` of its reason; the fixed reader
    gives the same verdict before and after, for every stored reason. -/
theorem backfill_preserves_verdict (r : R) : fixedReader (normalize r) = fixedReader r := by
  simp [fixedReader, normalize_idem]

/-- The two readers agree on every row the backfill already rewrote. -/
theorem readers_agree_after_backfill (r : R) : rawReader (normalize r) = fixedReader r := by
  simp [rawReader, fixedReader]

/-- Before the fix: a stored `no_changes` success read as unsuccessful. -/
theorem raw_reader_broke_no_changes : rawReader .noChanges = false ∧ fixedReader .noChanges = true := by
  decide

end ClosureRename
end SyrusModel
