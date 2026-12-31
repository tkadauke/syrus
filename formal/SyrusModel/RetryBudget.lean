/-!
# Retry budgets across retry paths

Two paths create `AutoRetryAttempt`s for an ordinary failed Run, for one
(job, provider, classification):

* the reconciler's retry repair (`WorkEngine::RepairExecutor::Policies::Base#
  schedule_auto_retry!`) numbers an attempt by
  the scope's persisted rung cursor (`RepairLadderCursor`, one row per job,
  provider and Problem code) and refuses past `retry_budget_limit` =
  `RepairLadder.automatic_limit_for`
  (`MAX_WORKER_DIED_ATTEMPTS` = 20 for `worker_died`, `MAX_OUTAGE_ATTEMPTS` = 8
  for the outage classifications, `MAX_ATTEMPTS` = 3 otherwise). An attempt
  skipped as a WAIT -- its source Run stopped mattering (the Step recovered, or a
  later loop iteration superseded it), the Job went terminal, and so on --
  gives its rung back, at most `RepairLadder::MAX_WAITS` times per cursor. The
  "moot" flag below over-approximates that: a moot attempt stays in the
  history as if still charged to its own source Run, which only loosens the
  bounds proved here; `RepairLadder.lean` proves the cursor's own bound
  (`ladder_terminates`, `per_problem_scope_bounded`), which subsumes
  `job_bound` for the reconciler's path;
* the in-place step retry (`Runs::LifecyclePropagation#
  scheduled_in_place_step_retry?`) runs only when the Step kind's recovery
  declaration for the classification is in place
  (`Step::Kind.recovery_handler_for(kind).recovery_for(classification).in_place?`),
  and not for a `GraderCollect` that failed only on grader infrastructure nor
  for an iteration-target member of a retry-until loop
  (`in_place_retry_classification?`), on a deterministic idempotent Step. It
  numbers the attempt by the same scope (`AutoRetryAttempt.charged_for`), restricted to this
  Step's Runs (`prior_in_place_step_attempts`), or the Step's prior failures of
  that classification (`prior_in_place_step_failures`), whichever is larger,
  and refuses past `in_place_step_retry_limit`
  (`Run::WORKER_DIED_STEP_MAX_RETRIES` = 3 for `worker_died`, `MAX_ATTEMPTS` = 3
  otherwise).

The model is a history of the budget-charged attempts (budget-exempt skips are
dropped by both scopes, so they are not in it): each attempt's Step, source
Run, path, and whether it ended as a source-run-moot skip. The two limits are
parameters (`jobLimit` for the reconciler, `stepLimit` for the in-place path),
and `eligible` is the in-place predicate above. The prior-failure count only
raises the in-place number, so ignoring it lets the model admit more: every
bound below holds for the code a fortiori. Admission is checked against the
*final* moot flags; a skip only ever turns an attempt moot later, so the count
the code saw at admission was at least the modelled one, and again the model
admits a superset.

Proved here:

* `reconciler_counts_in_place`: every attempt on a Step counts against the
  reconciler's number, except moot skips of other source Runs;
  `reconciler_respects_in_place` (the old statement) holds when there are none.
* `job_bound` (restated): an exhausted in-place budget implies the reconciler
  refuses only when `jobLimit ≤ stepLimit` and the Step has no moot skips of
  other Runs. Both conditions fail in the code:
  `job_bound_counterexample_worker_died` (3 in-place `worker_died` retries,
  and the reconciler still allows up to 20) and
  `job_bound_counterexample_moot` (equal limits of 3; a moot skip of an
  earlier Run spends the in-place budget but not the reconciler's for a new
  Run). Both are by design: the reconciler's `worker_died` budget was raised
  to 20 before the in-place path existed, so a rolling deploy does not exhaust
  a Job, and the moot exclusion exists so a stale failure cannot spend a new
  failure's budget. Switching paths still cannot exceed the reconciler's own
  limit: it counts the in-place attempts.
* `step_bound`, `in_place_per_step` (unchanged): the in-place path budgets per
  Step, so one Job can take `stepLimit` in-place retries on every Step (NY11,
  decided: per-Step budget kept).
* The correct total, over any admitted trace from an empty history:
  `trace_in_place_step_bound` (at most `stepLimit` in-place attempts per Step,
  none when not `eligible`: `trace_ineligible_no_in_place`),
  `trace_reconciler_run_bound` (at most `jobLimit` reconciler attempts per
  source Run, moot or not), `trace_reconciler_live_bound` (at most `jobLimit`
  reconciler attempts that are not moot skips), and so
  `total_bound`: at most `jobLimit + stepLimit × #Steps` attempts that are not
  moot skips, and `total_bound_ineligible`: at most `jobLimit` when the
  classification does not retry in place.
-/

namespace SyrusModel
namespace RetryBudget

/-- One budget-charged `AutoRetryAttempt` of the fixed (job, provider,
    classification). -/
structure Attempt where
  /-- The Step of the source Run. -/
  step : Nat
  /-- The source Run (`run_id`). -/
  run : Nat
  /-- Made by the in-place path (`true`) or the reconciler (`false`). -/
  inPlace : Bool
  /-- Ended as a skip with a `SOURCE_RUN_MOOT_SKIPPED_REASON_PREFIXES` reason. -/
  moot : Bool
  deriving DecidableEq, Repr

/-- The reconciler's scope: an attempt counts unless it is a moot
    skip of another source Run. -/
def counted (r : Nat) (a : Attempt) : Bool := !a.moot || a.run == r

def jobCount (history : List Attempt) (r : Nat) : Nat := (history.filter (counted r)).length
/-- `charged_for(...)` restricted to the Step's Runs. -/
def stepCount (history : List Attempt) (s : Nat) : Nat := (history.filter (·.step == s)).length

/-- The reconciler's next attempt number for source Run `r`. -/
def jobNumber (history : List Attempt) (r : Nat) : Nat := jobCount history r + 1

/-- The in-place path's next attempt number for Step `s` (ignoring the
    prior-failure count, which only raises it). -/
def stepNumber (history : List Attempt) (s : Nat) : Nat := stepCount history s + 1

def reconcilerAllows (jobLimit : Nat) (history : List Attempt) (r : Nat) : Bool :=
  jobNumber history r ≤ jobLimit

def inPlaceAllows (eligible : Bool) (stepLimit : Nat) (history : List Attempt) (s : Nat) : Bool :=
  eligible && stepNumber history s ≤ stepLimit

/-! ## The limits in the code -/

/-- The classifications the limits distinguish. -/
inductive Cls where
  | workerDied | outage | other
  deriving DecidableEq, Repr

/-- `RepairLadder.automatic_limit_for`. -/
def reconcilerLimit : Cls → Nat
  | .workerDied => 20
  | .outage => 8
  | .other => 3

/-- `LifecyclePropagation#in_place_step_retry_limit`. -/
def inPlaceLimit : Cls → Nat
  | .workerDied => 3
  | _ => 3

/-- The reconciler's budget is never below the in-place one. -/
theorem in_place_limit_le (c : Cls) : inPlaceLimit c ≤ reconcilerLimit c := by
  cases c <;> decide

/-! ## Single admissions -/

/-- Moot skips of source Runs other than `r`. -/
def mootElsewhere (history : List Attempt) (r : Nat) : Nat :=
  (history.filter (fun a => !counted r a)).length

theorem length_filter_split {α : Type} (p : α → Bool) (l : List α) :
    l.length = (l.filter p).length + (l.filter (fun a => !p a)).length := by
  induction l with
  | nil => rfl
  | cons x xs ih =>
    simp only [List.filter_cons, List.length_cons]
    cases p x <;> simp <;> omega

theorem length_filter_mono {α : Type} (p q : α → Bool) (h : ∀ a, p a = true → q a = true) (l : List α) :
    (l.filter p).length ≤ (l.filter q).length := by
  induction l with
  | nil => simp
  | cons x xs ih =>
    simp only [List.filter_cons]
    cases hp : p x
    · cases q x <;> simp <;> omega
    · simp [h x hp]; omega

/-- Every attempt on the Step counts against the reconciler's number, except
    moot skips of other source Runs. -/
theorem reconciler_counts_in_place (history : List Attempt) (s r : Nat) :
    stepNumber history s ≤ jobNumber history r + mootElsewhere history r := by
  unfold stepNumber jobNumber jobCount mootElsewhere stepCount
  have h1 := List.length_filter_le (fun a : Attempt => a.step == s) history
  have h2 := length_filter_split (counted r) history
  omega

/-- The old statement, under the hypothesis that the history has no moot skips
    of other source Runs. -/
theorem reconciler_respects_in_place (history : List Attempt) (s r : Nat)
    (hm : ∀ a ∈ history, counted r a = true) :
    stepNumber history s ≤ jobNumber history r := by
  have : mootElsewhere history r = 0 := by
    unfold mootElsewhere
    rw [List.length_eq_zero_iff, List.filter_eq_nil_iff]
    intro a ha; simp [hm a ha]
  have := reconciler_counts_in_place history s r
  omega

/-- Once a Step's in-place budget is gone, the reconciler refuses too -- when
    its limit is no larger and no moot skip of another Run is in the history. -/
theorem job_bound (jobLimit stepLimit : Nat) (history : List Attempt) (s r : Nat)
    (hl : jobLimit ≤ stepLimit) (hm : ∀ a ∈ history, counted r a = true)
    (h : stepLimit < stepNumber history s) :
    reconcilerAllows jobLimit history r = false := by
  have := reconciler_respects_in_place history s r hm
  simp only [reconcilerAllows, decide_eq_false_iff_not, Nat.not_le]
  omega

/-- `worker_died`: three in-place retries spend the Step's budget of 3, and
    the reconciler still allows the next one (and up to 20). -/
theorem job_bound_counterexample_worker_died :
    let history := [⟨1, 1, true, false⟩, ⟨1, 2, true, false⟩, ⟨1, 3, true, false⟩]
    inPlaceAllows true (inPlaceLimit .workerDied) history 1 = false ∧
      reconcilerAllows (reconcilerLimit .workerDied) history 4 = true := by
  decide

/-- Equal limits of 3: an attempt of Run 1 skipped as moot still spends the
    Step's in-place budget, but not the reconciler's for Run 3. -/
theorem job_bound_counterexample_moot :
    let history := [⟨1, 1, false, true⟩, ⟨1, 2, true, false⟩, ⟨1, 2, false, false⟩]
    inPlaceAllows true (inPlaceLimit .other) history 1 = false ∧
      reconcilerAllows (reconcilerLimit .other) history 3 = true := by
  decide

theorem in_place_adm {e : Bool} {k : Nat} {h : List Attempt} {s : Nat}
    (hh : inPlaceAllows e k h s = true) : e = true ∧ stepCount h s + 1 ≤ k := by
  unfold inPlaceAllows stepNumber at hh
  rcases (Bool.and_eq_true _ _).mp hh with ⟨h1, h2⟩
  exact ⟨h1, of_decide_eq_true h2⟩

theorem reconciler_adm {k : Nat} {h : List Attempt} {r : Nat}
    (hh : reconcilerAllows k h r = true) : jobCount h r + 1 ≤ k := by
  unfold reconcilerAllows jobNumber at hh
  exact of_decide_eq_true hh

/-- Each attempt the in-place path allows is within the Step's budget. -/
theorem step_bound (eligible : Bool) (stepLimit : Nat) (history : List Attempt) (s : Nat)
    (h : inPlaceAllows eligible stepLimit history s = true) : stepCount history s < stepLimit := by
  have := (in_place_adm h).2
  omega

/-- Three Steps that each used the in-place limit of 3 have taken 9 retries of
    one classification, and a fourth Step may still retry in place, while the
    reconciler's job-wide budget of 3 was spent after the third. -/
theorem in_place_per_step :
    let history := [1, 1, 1, 2, 2, 2, 3, 3, 3].map (fun s => (⟨s, s, true, false⟩ : Attempt))
    inPlaceAllows true (inPlaceLimit .other) history 4 = true ∧
      reconcilerAllows (reconcilerLimit .other) history 4 = false := by
  decide

/-! ## Traces -/

/-- A chronological sequence of attempts, each admitted by its path against
    the history before it. -/
def Admitted (eligible : Bool) (jobLimit stepLimit : Nat) : List Attempt → List Attempt → Prop
  | _, [] => True
  | h, a :: rest =>
    (if a.inPlace then inPlaceAllows eligible stepLimit h a.step
      else reconcilerAllows jobLimit h a.run) = true ∧
    Admitted eligible jobLimit stepLimit (h ++ [a]) rest

/-- In-place attempts on Step `s`. -/
def inPlaceOn (s : Nat) (l : List Attempt) : Nat := (l.filter (fun a => a.inPlace && a.step == s)).length

theorem length_filter_append_one {α : Type} (p : α → Bool) (l : List α) (a : α) :
    ((l ++ [a]).filter p).length = (l.filter p).length + (if p a then 1 else 0) := by
  rw [List.filter_append, List.length_append]
  cases hp : p a <;> simp [hp]

theorem in_place_step_gen (eligible : Bool) (jobLimit stepLimit s : Nat) :
    ∀ (h tr : List Attempt), Admitted eligible jobLimit stepLimit h tr →
      inPlaceOn s tr ≤ stepLimit - stepCount h s
  | _, [], _ => by simp [inPlaceOn]
  | h, a :: rest, ⟨hadm, hrest⟩ => by
    have ih := in_place_step_gen eligible jobLimit stepLimit s (h ++ [a]) rest hrest
    have hc : stepCount (h ++ [a]) s = stepCount h s + (if a.step == s then 1 else 0) :=
      length_filter_append_one _ h a
    have hcons : inPlaceOn s (a :: rest) = inPlaceOn s rest + (if a.inPlace && a.step == s then 1 else 0) := by
      unfold inPlaceOn; simp only [List.filter_cons]; split <;> simp_all
    rw [hcons]; rw [hc] at ih
    by_cases hi : a.inPlace = true
    · simp only [hi, ↓reduceIte] at hadm
      have hk := (in_place_adm hadm).2
      by_cases hs : a.step = s
      · subst hs; simp [hi] at ih ⊢; omega
      · have hs' : (a.step == s) = false := by simpa using hs
        simp [hs'] at ih ⊢; omega
    · have hi' : a.inPlace = false := by simpa using hi
      by_cases hs : a.step = s
      · subst hs; simp [hi'] at ih ⊢; omega
      · have hs' : (a.step == s) = false := by simpa using hs
        simp [hs', hi'] at ih ⊢; omega

/-- At most `stepLimit` in-place attempts on any one Step. -/
theorem trace_in_place_step_bound (eligible : Bool) (jobLimit stepLimit s : Nat) (tr : List Attempt)
    (h : Admitted eligible jobLimit stepLimit [] tr) : inPlaceOn s tr ≤ stepLimit := by
  have := in_place_step_gen eligible jobLimit stepLimit s [] tr h
  simpa [stepCount] using this

/-- A classification that does not retry in place (no in-place declaration,
    a transient-only `GraderCollect`, a retry-until loop member) gets none. -/
theorem trace_ineligible_no_in_place (jobLimit stepLimit : Nat) :
    ∀ (h tr : List Attempt), Admitted false jobLimit stepLimit h tr →
      (tr.filter (·.inPlace)).length = 0
  | _, [], _ => rfl
  | h, a :: rest, ⟨hadm, hrest⟩ => by
    have ih := trace_ineligible_no_in_place jobLimit stepLimit (h ++ [a]) rest hrest
    cases hi : a.inPlace
    · simpa [List.filter_cons, hi] using ih
    · simp [hi, inPlaceAllows] at hadm

/-- Reconciler attempts satisfying `Q`, where every two `Q` attempts count in
    each other's scope, are bounded by the reconciler's limit. -/
theorem reconciler_gen (eligible : Bool) (jobLimit stepLimit : Nat) (Q : Attempt → Bool)
    (hQ : ∀ a b, Q a = true → Q b = true → counted a.run b = true) :
    ∀ (h tr : List Attempt), Admitted eligible jobLimit stepLimit h tr →
      (tr.filter (fun a => !a.inPlace && Q a)).length ≤ jobLimit - (h.filter Q).length
  | _, [], _ => by simp
  | h, a :: rest, ⟨hadm, hrest⟩ => by
    have ih := reconciler_gen eligible jobLimit stepLimit Q hQ (h ++ [a]) rest hrest
    have hc := length_filter_append_one Q h a
    have hcons := length_filter_append_one (fun a => !a.inPlace && Q a) [] a
    rw [hc] at ih
    have hcons' : ((a :: rest).filter (fun a => !a.inPlace && Q a)).length =
        (rest.filter (fun a => !a.inPlace && Q a)).length + (if (!a.inPlace && Q a) then 1 else 0) := by
      simp only [List.filter_cons]; split <;> simp_all
    rw [hcons']
    cases hi : a.inPlace <;> cases hq : Q a
    · simp [hq] at ih ⊢; omega
    · rw [hi] at hadm
      have hk := reconciler_adm (by simpa using hadm)
      have hmono := length_filter_mono Q (counted a.run) (fun b hb => hQ a b hq hb) h
      unfold jobCount at hk
      simp [hq] at ih ⊢; omega
    · simp [hq] at ih ⊢; omega
    · simp [hq] at ih ⊢; omega

/-- At most `jobLimit` reconciler attempts per source Run, moot or not. -/
theorem trace_reconciler_run_bound (eligible : Bool) (jobLimit stepLimit r : Nat) (tr : List Attempt)
    (h : Admitted eligible jobLimit stepLimit [] tr) :
    (tr.filter (fun a => !a.inPlace && a.run == r)).length ≤ jobLimit := by
  have := reconciler_gen eligible jobLimit stepLimit (fun a => a.run == r)
    (by intro a b ha hb; simp only [beq_iff_eq] at ha hb; simp [counted, ha, hb]) [] tr h
  simpa using this

/-- At most `jobLimit` reconciler attempts that are not moot skips. -/
theorem trace_reconciler_live_bound (eligible : Bool) (jobLimit stepLimit : Nat) (tr : List Attempt)
    (h : Admitted eligible jobLimit stepLimit [] tr) :
    (tr.filter (fun a => !a.inPlace && !a.moot)).length ≤ jobLimit := by
  have := reconciler_gen eligible jobLimit stepLimit (fun a => !a.moot)
    (by intro a b _ hb; simp [counted, hb]) [] tr h
  simpa using this

/-- Attempts that are not moot skips: at most the reconciler's limit plus the
    in-place ones. -/
theorem live_le (eligible : Bool) (jobLimit stepLimit : Nat) (tr : List Attempt)
    (h : Admitted eligible jobLimit stepLimit [] tr) :
    (tr.filter (fun a => !a.moot)).length ≤ jobLimit + (tr.filter (·.inPlace)).length := by
  have hr := trace_reconciler_live_bound eligible jobLimit stepLimit tr h
  have split : ∀ l : List Attempt, (l.filter (fun a => !a.moot)).length ≤
      (l.filter (fun a => !a.inPlace && !a.moot)).length + (l.filter (·.inPlace)).length := by
    intro l
    induction l with
    | nil => simp
    | cons x xs ih =>
      simp only [List.filter_cons]
      cases x.inPlace <;> cases x.moot <;> simp <;> omega
  have := split tr
  omega

theorem in_place_le_sum (tr : List Attempt) :
    ∀ (steps : List Nat), (∀ a ∈ tr, a.inPlace = true → a.step ∈ steps) →
      (tr.filter (·.inPlace)).length ≤ (steps.map (fun s => inPlaceOn s tr)).sum := by
  induction tr with
  | nil => intro steps _; simp
  | cons a rest ih =>
    intro steps hs
    have ih' := ih steps (fun b hb => hs b (List.mem_cons_of_mem a hb))
    -- the per-step counts of `a :: rest` are those of `rest`, plus one at `a.step`
    have hterm : ∀ s, inPlaceOn s (a :: rest) = inPlaceOn s rest + (if a.inPlace && a.step == s then 1 else 0) := by
      intro s; unfold inPlaceOn; simp only [List.filter_cons]; split <;> simp_all
    have hsum : ∀ ss : List Nat, (ss.map (fun s => inPlaceOn s (a :: rest))).sum =
        (ss.map (fun s => inPlaceOn s rest)).sum + (ss.map (fun s => if a.inPlace && a.step == s then 1 else 0)).sum := by
      intro ss
      induction ss with
      | nil => simp
      | cons x xs ihs => simp only [List.map_cons, List.sum_cons, hterm x, ihs]; omega
    rw [hsum]
    by_cases hi : a.inPlace = true
    · have hmem := hs a List.mem_cons_self hi
      have hone : 1 ≤ (steps.map (fun s => if (a.inPlace && a.step == s) = true then 1 else 0)).sum := by
        clear hsum ih' hterm ih hs
        induction steps with
        | nil => simp at hmem
        | cons x xs ihx =>
          simp only [List.map_cons, List.sum_cons]
          rcases List.mem_cons.mp hmem with hx | hx
          · subst hx; simp [hi]
          · have := ihx hx; omega
      have hl : ((a :: rest).filter (·.inPlace)).length = (rest.filter (·.inPlace)).length + 1 := by
        simp [hi]
      rw [hl]; omega
    · have hi' : a.inPlace = false := by simpa using hi
      have hl : ((a :: rest).filter (·.inPlace)).length = (rest.filter (·.inPlace)).length := by
        simp [hi']
      have hz : ∀ ss : List Nat, (ss.map (fun s => if (a.inPlace && a.step == s) = true then 1 else 0)).sum = 0 := by
        intro ss
        induction ss with
        | nil => rfl
        | cons x xs ihx => simp only [List.map_cons, List.sum_cons]; rw [ihx]; simp [hi']
      rw [hl, hz]; omega

theorem sum_le_mul (f : Nat → Nat) (k : Nat) (hf : ∀ s, f s ≤ k) :
    ∀ steps : List Nat, (steps.map f).sum ≤ k * steps.length
  | [] => by simp
  | s :: ss => by
    have := sum_le_mul f k hf ss
    have := hf s
    simp only [List.map_cons, List.sum_cons, List.length_cons, Nat.mul_succ]
    omega

/-- The correct total: over an admitted trace whose in-place attempts fall on
    `steps`, at most `jobLimit + stepLimit × #steps` attempts are not moot
    skips. -/
theorem total_bound (eligible : Bool) (jobLimit stepLimit : Nat) (tr : List Attempt) (steps : List Nat)
    (h : Admitted eligible jobLimit stepLimit [] tr)
    (hs : ∀ a ∈ tr, a.inPlace = true → a.step ∈ steps) :
    (tr.filter (fun a => !a.moot)).length ≤ jobLimit + stepLimit * steps.length := by
  have h1 := live_le eligible jobLimit stepLimit tr h
  have h2 := in_place_le_sum tr steps hs
  have h3 := sum_le_mul (fun s => inPlaceOn s tr) stepLimit
    (fun s => trace_in_place_step_bound eligible jobLimit stepLimit s tr h) steps
  omega

/-- A classification that does not retry in place: at most `jobLimit`. -/
theorem total_bound_ineligible (jobLimit stepLimit : Nat) (tr : List Attempt)
    (h : Admitted false jobLimit stepLimit [] tr) :
    (tr.filter (fun a => !a.moot)).length ≤ jobLimit := by
  have h1 := live_le false jobLimit stepLimit tr h
  have h2 := trace_ineligible_no_in_place jobLimit stepLimit [] tr h
  omega

/-- The bound is reached: a reconciler retry of `worker_died` admitted after
    three in-place ones on the same Step. -/
theorem total_bound_mixed_example :
    Admitted true (reconcilerLimit .workerDied) (inPlaceLimit .workerDied) []
      [⟨1, 1, true, false⟩, ⟨1, 2, true, false⟩, ⟨1, 3, true, false⟩, ⟨1, 4, false, false⟩] := by
  simp only [Admitted]; decide

end RetryBudget
end SyrusModel
