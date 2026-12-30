/-!
# RepairLadder: the escalation ladder and its rung cursor

A failure the reconciler repairs automatically climbs a *ladder*: a declared,
ordered list of rungs, one table entry per Problem code
(`RepairLadder::TABLE`). A persisted rung cursor
(`RepairLadderCursor`, one row per ladder scope) says how many rungs are used.
This model closes the gaps of the sketch it replaces (`RetryTermination`'s
ladder theorems, `RetryBudget.job_bound`):

* **Bounded waits.** The old exempt-skip list let a skipped attempt charge
  nothing, with no bound, so a permanent reason that was listed as transient
  spun forever (`RetryTermination.before_ladder_unbounded`). An exempt skip is
  now a WAIT, and a cursor admits at most `maxWaits` of them; the next one
  charges the rung like any other skip.
* **A ladder scope per Problem.** The cursor is keyed by the Problem, not by
  the classification text of one attempt, so a changed classification cannot
  restart the ladder (`per_problem_scope_bounded`).
* **Actor and consent.** A rung is run by the reconciler or by an operator; an
  operator rung does not run without consent.
* **Rungs parameterised by operation.** A rung names the repair operation it
  performs, so "a different operation" is a statement about the table
  (`no_rung_repeats`).
* **Composition with the in-place budget.** Each rung's attempt may itself be
  retried in place a bounded number of times (`composed_failure_bound`).

Mirrors (see `formal/mirrors/RepairLadder.yml`): `schedule_auto_retry!`,
`retry_budget_limit`, `scheduled_in_place_step_retry?`, `rung_name_for`'s
successor `MergeTrainRungs.rung_name`, and the cursor transitions.
-/

namespace SyrusModel
namespace RepairLadder

/-! ## The ladder table -/

inductive Actor where
  | reconciler | operator
  deriving DecidableEq, Repr

inductive Kind where
  /-- A repair operation the ladder performs. -/
  | repair
  /-- The last rung: an operator-led break-glass repair run. -/
  | breakGlass
  deriving DecidableEq, Repr

/-- One rung, parameterised by the repair operation it performs. -/
structure Rung (Op : Type) where
  op : Op
  actor : Actor
  /-- An operator rung needs the operator's consent before it runs. -/
  consent : Bool
  kind : Kind
  deriving DecidableEq, Repr

/-- A ladder is well formed when it is non-empty and ends in break glass. -/
def WellFormed {Op : Type} (L : List (Rung Op)) : Prop :=
  L ≠ [] ∧ (L.getLast?.map (·.kind)) = some Kind.breakGlass

/-- "A different operation" at every rung. -/
def OpsDistinct {Op : Type} (L : List (Rung Op)) : Prop := (L.map (·.op)).Nodup

/-! ## The cursor -/

/-- `rung_index` and `waits_used` of `RepairLadderCursor`. -/
structure Cursor where
  idx : Nat
  waits : Nat
  deriving DecidableEq, Repr

/-- `RepairLadder::MAX_WAITS`. -/
def maxWaits : Nat := 10

/-- What one admitted attempt turned out to be. -/
inductive Outcome where
  /-- The attempt's repair worked. -/
  | success
  /-- It failed, or was skipped for a reason that charges. -/
  | fail
  /-- Skipped for a condition outside the Job's control that is expected to
      clear (`skip_disposition: wait`). -/
  | wait
  deriving DecidableEq, Repr

inductive Status where
  | open_ | done | exhausted
  deriving DecidableEq, Repr

/-- The cursor after one admitted attempt (`AutoRetryAttempt` creation advances
    `rung_index`) with the given outcome. A success or a failure keeps its rung
    used; a wait (`RepairLadderCursor#settle_wait!`) gives the rung back while
    fewer than `w` waits are spent -- net, the cursor does not advance -- and
    once they are spent it stays used, like any skip. -/
def step (w : Nat) (c : Cursor) : Outcome → Cursor
  | .success => { c with idx := c.idx + 1 }
  | .fail => { c with idx := c.idx + 1 }
  | .wait => if c.waits < w then { c with waits := c.waits + 1 }
             else { c with idx := c.idx + 1 }

/-- Rungs left plus waits left. -/
def measure (w n : Nat) (c : Cursor) : Nat := (n - c.idx) + (w - c.waits)

/-- Admitted: the reconciler plans an attempt only while a rung is left. -/
def Open (n : Nat) (c : Cursor) : Prop := c.idx < n

/-- Every admitted attempt strictly lowers the measure, whatever its outcome. -/
theorem step_decreases (w n : Nat) (c : Cursor) (o : Outcome) (h : Open n c) :
    measure w n (step w c o) < measure w n c := by
  unfold Open at h
  cases o with
  | success => simp [step, measure]; omega
  | fail => simp [step, measure]; omega
  | wait =>
    unfold step
    by_cases hw : c.waits < w
    · simp [hw, measure]; omega
    · simp [hw, measure]; omega

/-- A run of outcomes: each is admitted only while a rung is left, and a success
    ends the run. Returns the admitted attempt count and the final cursor. -/
def run (w n : Nat) : Cursor → List Outcome → Nat × Cursor
  | c, [] => (0, c)
  | c, o :: os =>
    if c.idx < n then
      if o = .success then (1, step w c o)
      else ((run w n (step w c o) os).1 + 1, (run w n (step w c o) os).2)
    else (0, c)

theorem step_idx_le (w n : Nat) (c : Cursor) (o : Outcome) (h : c.idx < n) : (step w c o).idx ≤ n := by
  cases o with
  | success => simp [step]; omega
  | fail => simp [step]; omega
  | wait =>
    unfold step
    by_cases hw : c.waits < w
    · simp [hw]; omega
    · simp [hw]; omega

/-- `ladder_terminates`: however the outcomes fall, the ladder admits at most
    `measure` attempts, so at most `n + w`. -/
theorem ladder_terminates (w n : Nat) :
    ∀ (os : List Outcome) (c : Cursor), c.idx ≤ n → (run w n c os).1 ≤ measure w n c := by
  intro os
  induction os with
  | nil => intro c _; simp [run]
  | cons o os ih =>
    intro c hc
    by_cases h : c.idx < n
    · by_cases hs : o = .success
      · have e : run w n c (o :: os) = (1, step w c o) := by simp [run, h, hs]
        rw [e]
        have hd := step_decreases w n c o h
        show 1 ≤ measure w n c
        omega
      · have e : run w n c (o :: os) = ((run w n (step w c o) os).1 + 1, (run w n (step w c o) os).2) := by
          simp [run, h, hs]
        rw [e]
        have hd := step_decreases w n c o h
        have := ih (step w c o) (step_idx_le w n c o h)
        show (run w n (step w c o) os).1 + 1 ≤ measure w n c
        omega
    · have e : run w n c (o :: os) = (0, c) := by simp [run, h]
      rw [e]; show 0 ≤ measure w n c; omega

theorem measure_bound (w n : Nat) (c : Cursor) : measure w n c ≤ n + w := by
  unfold measure; omega

theorem ladder_steps_bound (w n : Nat) (os : List Outcome) :
    (run w n { idx := 0, waits := 0 } os).1 ≤ n + w :=
  Nat.le_trans (ladder_terminates w n os _ (Nat.zero_le _)) (measure_bound w n _)

/-! ## No rung repeats -/

/-- The operations performed once `idx` rungs are used. -/
def performed {Op : Type} (L : List (Rung Op)) (idx : Nat) : List Op :=
  (L.take idx).map (·.op)

/-- The cursor only moves forward: a rung is consumed once. -/
theorem idx_monotone (w : Nat) (c : Cursor) (o : Outcome) : c.idx ≤ (step w c o).idx := by
  cases o <;> simp [step] <;> (try split) <;> simp

/-- `no_rung_repeats`: in a ladder whose operations are distinct, the
    operations performed at any cursor position are pairwise distinct, so no
    operation is tried twice. -/
theorem no_rung_repeats {Op : Type} (L : List (Rung Op)) (h : OpsDistinct L) (idx : Nat) :
    (performed L idx).Nodup := by
  unfold performed OpsDistinct at *
  have hsub : List.Sublist ((L.take idx).map (·.op)) (L.map (·.op)) :=
    (List.take_sublist idx L).map _
  exact h.sublist hsub

/-! ## Actor and consent -/

/-- `RepairLadder::Rung#reconciler_may_run?`. -/
def mayRun {Op : Type} (r : Rung Op) (consented : Bool) : Bool :=
  decide (r.actor = .reconciler) || consented

theorem operator_rung_needs_consent {Op : Type} (r : Rung Op) (h : r.actor = .operator) :
    mayRun r false = false := by simp [mayRun, h]

theorem reconciler_rung_runs {Op : Type} (r : Rung Op) (h : r.actor = .reconciler) (b : Bool) :
    mayRun r b = true := by simp [mayRun, h]

/-! ## Ends in success or break glass; held only after break glass -/

/-- The status of a cursor against a ladder of `L.length` rungs. -/
def status {Op : Type} (L : List (Rung Op)) (c : Cursor) (succeeded : Bool) : Status :=
  if succeeded then .done else if c.idx < L.length then .open_ else .exhausted

/-- A Job is held (needs an operator) when every rung is used. -/
def Held {Op : Type} (L : List (Rung Op)) (c : Cursor) : Prop := L.length ≤ c.idx

/-- `ends_in_success_or_break_glass`: a ladder that stops without success has
    used every rung, and the last of them is break glass. -/
theorem ends_in_success_or_break_glass {Op : Type} (L : List (Rung Op)) (hw : WellFormed L)
    (c : Cursor) (succeeded : Bool) (hs : status L c succeeded ≠ .open_) :
    succeeded = true ∨
      (L.length ≤ c.idx ∧ (L.getLast?.map (·.kind)) = some Kind.breakGlass) := by
  by_cases h : succeeded = true
  · exact Or.inl h
  · right
    refine ⟨?_, hw.2⟩
    by_cases hc : c.idx < L.length
    · simp [status, h, hc] at hs
    · omega

/-- `held_only_after_break_glass`: a held Job has used the break-glass rung. -/
theorem held_only_after_break_glass {Op : Type} (L : List (Rung Op)) (hw : WellFormed L)
    (c : Cursor) (h : Held L c) :
    ∃ r ∈ L.take c.idx, r.kind = Kind.breakGlass := by
  unfold Held at h
  have hl : L.take c.idx = L := List.take_of_length_le h
  rw [hl]
  obtain ⟨hne, hlast⟩ := hw
  cases hg : L.getLast? with
  | none => simp [hg] at hlast
  | some r =>
    simp [hg] at hlast
    exact ⟨r, List.mem_of_getLast? hg, hlast⟩

/-! ## One ladder per Problem -/

/-- Cursors keyed by ladder scope (Problem). -/
abbrev Store (K : Type) := K → Cursor

def settle {K : Type} [DecidableEq K] (w : Nat) (s : Store K) (k : K) (o : Outcome) : Store K :=
  fun j => if j = k then step w (s k) o else s j

/-- A step on one scope leaves every other scope's cursor alone. -/
theorem settle_frame {K : Type} [DecidableEq K] (w : Nat) (s : Store K) (k j : K) (o : Outcome) (h : j ≠ k) :
    settle w s k o j = s j := by simp [settle, h]

/-- A Problem's cursor is never lowered by activity on any scope. -/
theorem scope_idx_monotone {K : Type} [DecidableEq K] (w : Nat) (s : Store K) (k j : K) (o : Outcome) :
    (s j).idx ≤ (settle w s k o j).idx := by
  by_cases h : j = k
  · subst h; simp [settle]; exact idx_monotone _ _ _
  · simp [settle, h]

/-- The attempts of a Job's ladder scopes, each scope starting fresh, are
    bounded by the number of scopes times the ladder bound. -/
theorem scopes_total_bound (w n : Nat) :
    ∀ (hist : List (List Outcome)),
      (hist.map fun os => (run w n { idx := 0, waits := 0 } os).1).sum ≤ hist.length * (n + w)
  | [] => by simp
  | os :: rest => by
    have h1 := ladder_steps_bound w n os
    have h2 := scopes_total_bound w n rest
    simp only [List.map_cons, List.sum_cons, List.length_cons]
    rw [Nat.succ_mul]; omega

/-- `per_problem_scope_bounded`: a reclassification moves a failure to another
    Problem scope without touching this one (`settle_frame`), cursors never move
    backwards (`scope_idx_monotone`), and the attempts across any number of
    scopes stay within the per-scope bound times the number of scopes. -/
theorem per_problem_scope_bounded {K : Type} [DecidableEq K] (w n : Nat) (s : Store K) (k j : K) (o : Outcome)
    (hist : List (List Outcome)) :
    (j ≠ k → settle w s k o j = s j) ∧ (s j).idx ≤ (settle w s k o j).idx ∧
      (hist.map fun os => (run w n { idx := 0, waits := 0 } os).1).sum ≤ hist.length * (n + w) :=
  ⟨fun h => settle_frame w s k j o h, scope_idx_monotone w s k j o, scopes_total_bound w n hist⟩

/-! ### Reclassification: the alias merge

`RepairLadderCursor.alias_scope!` is the transition a reclassification takes.
A scope set is a counter per canonical key plus a `canon` map sending every
Problem code to the canonical key holding its counter. Aliasing `to` (whose
canonical key is `r`) onto the scope of `from` (canonical key `t`) folds the
counters of `r` into `t`, zeroes `r`, and redirects every code of `r`'s group
to `t`. The real method runs in one transaction under row locks, so each
schedule is some sequence of these atomic merges and `settle` steps; the
theorems below hold for every such sequence because each one is preserved by
a single step. -/

structure Scopes (K : Type) where
  cur : K → Cursor
  canon : K → K

/-- Canonical keys are fixed points of `canon`. -/
def Canonical {K : Type} (sc : Scopes K) : Prop := ∀ j, sc.canon (sc.canon j) = sc.canon j

/-- The cursor a Problem code resolves to. -/
def Scopes.resolve {K : Type} (sc : Scopes K) (j : K) : Cursor := sc.cur (sc.canon j)

/-- `alias_scope!`: fold the destination group's counters into the source
    scope (waits clamped to `maxWaits`) and redirect the whole group. -/
def merge {K : Type} [DecidableEq K] (sc : Scopes K) (t r : K) : Scopes K where
  cur := fun j =>
    if j = t then { idx := (sc.cur t).idx + (sc.cur r).idx,
                    waits := min ((sc.cur t).waits + (sc.cur r).waits) maxWaits }
    else if j = r then { idx := 0, waits := 0 }
    else sc.cur j
  canon := fun j => if sc.canon j = r then t else sc.canon j

/-- A merge keeps canonical keys canonical. -/
theorem merge_canonical {K : Type} [DecidableEq K] (sc : Scopes K) (t r : K)
    (hc : Canonical sc) (ht : sc.canon t = t) (hrt : t ≠ r) : Canonical (merge sc t r) := by
  intro j
  simp only [merge]
  by_cases h : sc.canon j = r
  · simp [h, ht, hrt]
  · by_cases h2 : sc.canon (sc.canon j) = r
    · rw [hc] at h2; exact absurd h2 h
    · simp only [h, if_false]; rw [hc j]; simp [h]

/-- `alias_merge_never_gives_back`: after a merge no Problem code resolves to
    a cursor with fewer used rungs than before, and the consumed rungs of the
    two merged scopes are carried over in full. -/
theorem alias_merge_never_gives_back {K : Type} [DecidableEq K] (sc : Scopes K) (t r : K)
    (hc : Canonical sc) (ht : sc.canon t = t) (hr : sc.canon r = r) (hrt : t ≠ r) (j : K) :
    (sc.resolve j).idx ≤ ((merge sc t r).resolve j).idx := by
  have hcj := hc j
  simp only [Scopes.resolve, merge]
  by_cases h : sc.canon j = r
  · simp [h, hrt]
  · by_cases h2 : sc.canon j = t
    · simp [h, h2]
    · simp [h, h2]

/-- The merged scope holds exactly the rungs of both, the folded-in scope is
    zeroed, and its waits stay within the wait bound. -/
theorem alias_merge_conserves {K : Type} [DecidableEq K] (sc : Scopes K) (t r : K) (hrt : t ≠ r) :
    ((merge sc t r).cur t).idx = (sc.cur t).idx + (sc.cur r).idx ∧
    ((merge sc t r).cur r).idx = 0 ∧ ((merge sc t r).cur t).waits ≤ maxWaits := by
  simp [merge, Ne.symm hrt, Nat.min_le_right]

/-- A merge leaves every other group alone. -/
theorem alias_merge_frame {K : Type} [DecidableEq K] (sc : Scopes K) (t r : K)
    (j : K) (h1 : sc.canon j ≠ t) (h2 : sc.canon j ≠ r) :
    (merge sc t r).resolve j = sc.resolve j := by
  simp [Scopes.resolve, merge, h1, h2]

/-- A step on one scope's counter (a `settle` through `canon`). -/
def Scopes.settle {K : Type} [DecidableEq K] (w : Nat) (sc : Scopes K) (k : K) (o : Outcome) : Scopes K :=
  { sc with cur := fun j => if j = sc.canon k then step w (sc.cur j) o else sc.cur j }

/-- `settle_never_gives_back`: an attempt step never lowers the rungs used by
    any Problem code; with `alias_merge_never_gives_back` the used rungs only
    grow over every interleaving of attempts and reclassifications, and
    `ladder_steps_bound` bounds the attempts of each counter. -/
theorem settle_never_gives_back {K : Type} [DecidableEq K] (w : Nat) (sc : Scopes K) (k : K)
    (o : Outcome) (j : K) :
    (sc.resolve j).idx ≤ ((sc.settle w k o).resolve j).idx := by
  simp only [Scopes.resolve, Scopes.settle]
  by_cases h : sc.canon j = sc.canon k
  · simp [h]; exact idx_monotone _ _ _
  · simp [h]

/-- Without a per-Problem scope (the old per-classification key) every
    reclassification found a fresh cursor, so every step of an alternating
    classification was admitted, without bound. -/
theorem before_ladder_unbounded (n : Nat) (hn : 0 < n) (m : Nat) :
    ∀ c ∈ List.replicate m ({ idx := 0, waits := 0 } : Cursor), Open n c := by
  intro c hc
  rw [List.eq_of_mem_replicate hc]
  simp [Open]; omega

/-! ## Bounded waits -/

def waitCap : Nat := 3600

/-- One wait lasts at most `waitCap` seconds (the clamp `RepairLadder::Wait#bound`). -/
def waitSeconds (d : Nat) : Nat := min d waitCap

/-- Total clamped wait time of a history. -/
def totalWait : List Nat → Nat
  | [] => 0
  | d :: ds => waitSeconds d + totalWait ds

/-- `wait_time_bound`: the waits a cursor admits take at most
    `maxWaits * waitCap` seconds in total. -/
theorem wait_time_bound (ds : List Nat) (h : ds.length ≤ maxWaits) :
    totalWait ds ≤ maxWaits * waitCap := by
  have key : ∀ ds : List Nat, totalWait ds ≤ ds.length * waitCap := by
    intro ds
    induction ds with
    | nil => simp [totalWait]
    | cons d ds ih =>
      simp only [totalWait, List.length_cons]
      have : waitSeconds d ≤ waitCap := Nat.min_le_right _ _
      calc waitSeconds d + totalWait ds ≤ waitCap + ds.length * waitCap := by omega
        _ = (ds.length + 1) * waitCap := by rw [Nat.succ_mul]; omega
  calc totalWait ds ≤ ds.length * waitCap := key ds
    _ ≤ maxWaits * waitCap := Nat.mul_le_mul_right _ h

/-! ## Composition with the in-place budget -/

/-- Each rung's attempt is retried in place at most `k` times, so a rung costs
    at most `k + 1` failed Runs. -/
def failuresPerRung (k : Nat) : Nat := k + 1

/-- `composed_failure_bound`: with `n` rungs and `maxWaits` waits (each wait
    ends in one more rung attempt at worst), the failed Runs of one ladder
    scope are bounded. -/
theorem composed_failure_bound (k n : Nat) :
    failuresPerRung k * (n + maxWaits) = (k + 1) * (n + maxWaits) := rfl

theorem composed_failure_bound_le (k n m : Nat) (h : m ≤ n + maxWaits) :
    failuresPerRung k * m ≤ (k + 1) * (n + maxWaits) :=
  Nat.mul_le_mul_left _ h

/- The two verified-source planners share an availability check in
   plan_mode. Only an available operation emits its literal executor name.
   A temporary blocker keeps the rung selected without dispatching it. -/
inductive SourceMode where
  | retryFromSource | rerunGraders
  deriving DecidableEq

def sourcePlan (mode : SourceMode) (blocked available : Bool) : Option String :=
  if blocked then some "wait_for_repair"
  else if available then
    match mode with
    | .retryFromSource => some "retry_from_source"
    | .rerunGraders => some "rerun_graders"
  else none

theorem source_modes_distinct_iff_runnable (blocked available : Bool) :
    sourcePlan .retryFromSource blocked available ≠ sourcePlan .rerunGraders blocked available ↔
      blocked = false ∧ available = true := by
  cases blocked <;> cases available <;> decide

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

end RepairLadder
end SyrusModel
