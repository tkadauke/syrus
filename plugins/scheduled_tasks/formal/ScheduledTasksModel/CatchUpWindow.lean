/-!
# Scheduled catch-up dates form one bounded, exhaustive journal partition

This models `ScheduledTasks::SystemSchedules.catch_up_partition`: dates are
local calendar-day ordinals after the caller has converted `now` to the
schedule's time zone. Thus DST changes cannot create or remove an ordinal;
the Ruby conformance fixture separately checks that exact pure decision.

For all natural-number dates and positive limits, the model proves returned
dates are real outstanding daily occurrences inside the catch-up window, at
most `limit` are returned, and every outstanding occurrence is returned or
skipped exactly once. After all returned dates are journaled, advancing the
first outstanding date past `yesterday` returns neither set again.

`beforeSkipped` records the prior split calculation: skipped dates began at
the next unprocessed date rather than the earlier of that and a failed date.
`before_old_failure_is_neither` is its counterexample for an old failure after
later dates have already been journaled.
-/

namespace ScheduledTasksModel
namespace CatchUpWindow

structure Partition where
  targets : List Nat
  skipped : List Nat
  deriving DecidableEq, Repr

def dates (first yesterday : Nat) : List Nat :=
  if first > yesterday then []
  else (List.range (yesterday - first + 1)).map (first + ·)

def windowStart (yesterday limit : Nat) : Nat := yesterday + 1 - limit

def partition (first yesterday limit : Nat) : Partition :=
  let outstanding := dates first yesterday
  let start := windowStart yesterday limit
  { targets := dates (max first start) yesterday, skipped := outstanding.filter (· < start) }

/-- Before: skipped dates ignored an earlier failed date and began at the next
unprocessed date, while targets did begin at the failure. -/
def beforeSkipped (_failed nextUnprocessed yesterday limit : Nat) : List Nat :=
  (dates nextUnprocessed yesterday).filter (· < windowStart yesterday limit)

/-- Before, failed day 1 is outside a three-day window ending at day 10, but
later journaling advanced `nextUnprocessed` to 9: it is neither target nor skip. -/
theorem before_old_failure_is_neither :
    1 ∉ (partition 1 10 3).targets ∧ 1 ∉ beforeSkipped 1 9 10 3 := by decide

theorem mem_dates {d first yesterday : Nat} :
    d ∈ dates first yesterday ↔ first ≤ d ∧ d ≤ yesterday := by
  unfold dates
  split
  · simp
    omega
  · simp only [List.mem_map, List.mem_range]
    constructor
    · rintro ⟨offset, bound, rfl⟩
      omega
    · rintro ⟨lower, upper⟩
      exact ⟨d - first, by omega, by omega⟩

theorem length_dates (first yesterday : Nat) :
    (dates first yesterday).length = if first > yesterday then 0 else yesterday - first + 1 := by
  unfold dates
  split <;> simp_all

theorem target_is_occurrence_in_window {d first yesterday limit : Nat}
    (h : d ∈ (partition first yesterday limit).targets) :
    first ≤ d ∧ d ≤ yesterday ∧ windowStart yesterday limit ≤ d := by
  have hd := mem_dates.mp (by simpa [partition] using h)
  exact ⟨by omega, hd.2, by omega⟩

theorem target_count_bounded (first yesterday limit : Nat) (positive : 0 < limit) :
    (partition first yesterday limit).targets.length ≤ limit := by
  simp only [partition]
  by_cases hw : limit ≤ yesterday + 1
  · unfold dates
    split
    · simp
    · simp only [List.length_map, List.length_range]
      simp only [windowStart] at *
      omega
  · have hz : windowStart yesterday limit = 0 := by
      simp [windowStart]
      omega
    simp only [hz, Nat.max_zero]
    rw [length_dates]
    split
    · omega
    · omega

theorem occurrence_returned_xor_skipped {d first yesterday limit : Nat}
    (h : d ∈ dates first yesterday) :
    (d ∈ (partition first yesterday limit).targets) ≠
      (d ∈ (partition first yesterday limit).skipped) := by
  have hd := mem_dates.mp h
  by_cases hs : windowStart yesterday limit ≤ d
  · have ht : d ∈ dates (max first (windowStart yesterday limit)) yesterday :=
      mem_dates.mpr ⟨by omega, hd.2⟩
    simp [partition, ht, h, hs]
  · have ht : d ∉ dates (max first (windowStart yesterday limit)) yesterday := by
      intro member
      have := (mem_dates.mp member).1
      omega
    simp [partition, ht, h, hs]

theorem occurrence_accounted {d first yesterday limit : Nat}
    (h : d ∈ dates first yesterday) :
    d ∈ (partition first yesterday limit).targets ∨
      d ∈ (partition first yesterday limit).skipped := by
  have hd := mem_dates.mp h
  by_cases hs : windowStart yesterday limit ≤ d
  · left
    simp only [partition]
    exact mem_dates.mpr ⟨by omega, hd.2⟩
  · right
    simp only [partition, List.mem_filter]
    exact ⟨h, by simpa using Nat.lt_of_not_ge hs⟩

theorem journaled_targets_not_returned (yesterday limit : Nat) :
    (partition (yesterday + 1) yesterday limit).targets = [] := by
  simp only [partition]
  unfold dates
  exact ite_eq_left (by omega)

end CatchUpWindow
end ScheduledTasksModel
