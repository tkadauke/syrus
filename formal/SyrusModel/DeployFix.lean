import SyrusModel.RepairSelection

/-! Deployment eligibility and the single charge in the repair ladder's terminal history. -/

namespace SyrusModel.RepairLadder

/-- Run and build revisions are optional ASCII identifiers. Only the
    blank check trims whitespace. Keep the original identifier for equality. -/
def deployRevision (value : Option String) : Option String :=
  value.bind fun s => if s.trimAscii.isEmpty || s == "dev" then none else some s

/-- Revision identifiers are normalized before comparison. Missing and
    development builds provide no deployment evidence. A wait never creates
    an attempt. The terminal history counts charges across providers. -/
def deployEligible (used : Nat) (failed current : Option String) : Bool :=
  used == 0 && failed.isSome && current.isSome && failed != current

def deployCharge (used : Nat) (failed current : Option String) : Nat :=
  if deployEligible used failed current then used + 1 else used

theorem deploy_rung_once (used : Nat) (failed current nextFailed nextCurrent : Option String)
    (h : deployEligible used failed current) :
    failed.isSome ∧ current.isSome ∧ failed ≠ current ∧
    deployEligible (deployCharge used failed current) nextFailed nextCurrent = false := by
  have gate := h
  simp [deployEligible] at gate
  simp [deployCharge, deployEligible, gate]

theorem unchanged_deploy_waits (used : Nat) (rev : Option String) :
    deployCharge used rev rev = used := by
  simp [deployCharge, deployEligible]

/-- A charged deploy attempt occupies position one. For any prior history
    and any subsequent charges before a scope reset, a second deploy is
    inadmissible, even if a different provider or build is now available. -/
theorem deploy_history_spent (prior later : List Nat) (failed current : Option String) :
    deployEligible (historyUsed (prior ++ [1] ++ later)) failed current = false := by
  have positive (n : Nat) (hn : 0 < n) :
      0 < later.foldl (fun used position => max (used + 1) position) n := by
    induction later generalizing n with
    | nil => exact hn
    | cons x xs ih =>
      rw [List.foldl_cons]
      apply ih
      omega
  have spent : 0 < historyUsed (prior ++ [1] ++ later) := by
    unfold historyUsed
    rw [List.foldl_append]
    exact positive _ (skipped_prefix_spent prior 1)
  unfold deployEligible
  rw [beq_eq_false_iff_ne.mpr (Nat.ne_of_gt spent)]
  rfl

end SyrusModel.RepairLadder
