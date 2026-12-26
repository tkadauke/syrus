/-!
# Retention cannot delete live run data or a valid dry-run proof

`Retention#call` turns the two settings into age cutoffs. Its three purge
methods delete only records strictly older than their cutoff; dry runs must
also be terminal. `RunSettings.positive_setting` accepts a configured integer
only when it is positive, so the smallest accepted retention is one day.

An in-flight run can have been queued for at most `QUEUE_DEADLINE` (10 minutes)
and execute for at most `MAX_RUN_SECONDS` (2 hours). A dry run that is still a
valid proof can have spent that queue time and those two hours executing, then
be finished for at most `DryRunProof::VALIDITY` (1 hour). Both bounds are
strictly below the one-day minimum retention. The same bound protects
artifacts, whose minimum setting is independently one day.

No suspected bug reproduces: the strict purge cutoff and these inequalities
make the property hold in the Ruby today. `invalid_zero_uses_default` records
the tempting counterexample to a pre-validation interpretation where zero
would mean immediate deletion: the real validator replaces it with the
default instead.
-/

namespace MonitorsModel
namespace Retention

def minutesPerDay : Nat := 24 * 60
def queueDeadlineMinutes : Nat := 10
def maxRunMinutes : Nat := 2 * 60
def proofValidityMinutes : Nat := 60
def defaultStepResultDays : Nat := 90
def defaultArtifactDays : Nat := 14

/-- `RunSettings.positive_setting`, after Ruby's `to_i` conversion. -/
def positiveSetting (configured : Int) (fallback : Nat) : Nat :=
  if configured > 0 then configured.toNat else fallback

/-- The `created_at: ...cutoff` predicates used by all three purge methods. -/
def purged (ageMinutes retentionDays : Nat) : Bool :=
  ageMinutes > retentionDays * minutesPerDay

def oldestInFlight : Nat := queueDeadlineMinutes + maxRunMinutes
def oldestValidProof : Nat := queueDeadlineMinutes + maxRunMinutes + proofValidityMinutes

theorem positive_setting_at_least_one_day (configured : Int) (fallback : Nat)
    (h : 0 < fallback) : 0 < positiveSetting configured fallback := by
  simp only [positiveSetting]
  split <;> omega

theorem in_flight_results_kept (configured : Int) (fallback : Nat)
    (h : 0 < fallback) (age : Nat) (hage : age ≤ oldestInFlight) :
    purged age (positiveSetting configured fallback) = false := by
  have hs := positive_setting_at_least_one_day configured fallback h
  have hd : 1 ≤ positiveSetting configured fallback := Nat.one_le_iff_ne_zero.mpr (Nat.ne_of_gt hs)
  have hret := Nat.mul_le_mul_right minutesPerDay hd
  have hageDay : age < 1 * minutesPerDay := by
    simp only [oldestInFlight, queueDeadlineMinutes, maxRunMinutes, minutesPerDay] at hage ⊢
    omega
  have hkept := Nat.lt_of_lt_of_le hageDay hret
  simp [purged, Nat.not_lt.mpr (Nat.le_of_lt hkept)]

theorem in_flight_artifacts_kept (configured : Int) (fallback : Nat)
    (h : 0 < fallback) (age : Nat) (hage : age ≤ oldestInFlight) :
    purged age (positiveSetting configured fallback) = false :=
  in_flight_results_kept configured fallback h age hage

theorem valid_dry_run_kept (configured : Int) (fallback : Nat)
    (h : 0 < fallback) (age : Nat) (hage : age ≤ oldestValidProof) :
    purged age (positiveSetting configured fallback) = false := by
  have hs := positive_setting_at_least_one_day configured fallback h
  have hd : 1 ≤ positiveSetting configured fallback := Nat.one_le_iff_ne_zero.mpr (Nat.ne_of_gt hs)
  have hret := Nat.mul_le_mul_right minutesPerDay hd
  have hageDay : age < 1 * minutesPerDay := by
    simp only [oldestValidProof, queueDeadlineMinutes, maxRunMinutes,
      proofValidityMinutes, minutesPerDay] at hage ⊢
    omega
  have hkept := Nat.lt_of_lt_of_le hageDay hret
  simp [purged, Nat.not_lt.mpr (Nat.le_of_lt hkept)]

/-- Zero would purge old-enough live data if used directly, but the real
validator substitutes the 90-day result default. -/
example : purged oldestInFlight 0 = true := by decide
theorem invalid_zero_uses_default :
    purged oldestInFlight (positiveSetting 0 defaultStepResultDays) = false := by decide

end Retention
end MonitorsModel
