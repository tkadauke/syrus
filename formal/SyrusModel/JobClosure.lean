/-!
# Closing Jobs: no Workflow keeps running for a closed Job

Production showed Workflows starting Runs *after* their Job closed: a rebase
created for an Epic member seconds before the PR poller closed it as merged,
then started a second later with a `force_push` queued. Close paths cancelled
only active Runs, so queued or between-steps Workflows survived until the
reconciler's `closed_job_active_runtime_work` repair cancelled them.

Operator decision: a Workflow that closes its own Job may only do so as its
final act. Model that as a *pending closure* recorded on the Workflow and
applied when the Workflow finishes, whatever its outcome.

Invariant `ClosedQuiet`: no active Workflow has a closed Job among its members
(its own Job, or a merge train's member Jobs).

The model shows the closing primitive must also cancel the Job's *other*
active Workflows (`closeNow`): deferring to a landing and later closing
"plainly" would leave, say, a concurrent rebase running on a closed Job
(`plainClose_breaks`).

Mirrors `JobClosure#close_now!` / `#other_active_workflows`, `#request!` /
`#active_landing_owner`, `JobClosure.apply_pending!` and
`Workflow#request_job_closure!`. `other_active_workflows` cancels every active
Workflow with the Job as a WorkUnit member, whatever its kind (`closeNow`);
`active_landing_owner` only finds first-class landing kinds
(`landing_workflow_kinds` requires `first_class?`, `Wf.firstClass`).

Proved: `ClosedQuiet` is preserved by every operation, unconditionally
(`closeNow_quiet`, `requestClose_quiet`, `externalClose_quiet`,
`finish_quiet`). `ClosedQuietFirstClass` and `ChildFree` are preserved too
(`*_quiet_first_class`, `*_childFree`).

History: `other_active_workflows` used to cancel only Workflows whose kind is
in `WorkDefinitions.first_class_work_unit_kinds` (`closeNowBefore`). A `child`
unit (`visual_diff`, a `landing_validation` prefetch) or an `infrastructure`
unit with the Job as member was neither cancelled nor a landing owner, so it
outlived the close (`closeNow_child_counterexample`,
`externalClose_child_counterexample`); `ClosedQuiet` held then only under
`ChildFree` (`closeNowBefore_quiet`).
-/

namespace SyrusModel
namespace JobClosure

structure Wf (nJ : Nat) where
  active : Bool
  landing : Bool
  /-- WorkUnit kind is in `first_class_work_unit_kinds` (not `child`,
      `infrastructure`, or `legacy`). -/
  firstClass : Bool
  /-- Jobs this Workflow works on (WorkUnit members). -/
  member : Fin nJ → Bool
  /-- Jobs to close when this Workflow finishes. -/
  pending : Fin nJ → Bool

structure World (nJ nW : Nat) where
  closed : Fin nJ → Bool
  wf : Fin nW → Wf nJ

variable {nJ nW : Nat}

def upd {α : Type} {n : Nat} (f : Fin n → α) (i : Fin n) (v : α) : Fin n → α :=
  fun j => if j = i then v else f j

namespace World
variable (s : World nJ nW)

def ClosedQuiet : Prop := ∀ w j, (s.wf w).active = true → (s.wf w).member j = true → s.closed j = false

instance : Decidable s.ClosedQuiet := by unfold ClosedQuiet; infer_instance

/-- `ClosedQuiet` restricted to first-class Workflows. -/
def ClosedQuietFirstClass : Prop :=
  ∀ w j, (s.wf w).active = true → (s.wf w).firstClass = true → (s.wf w).member j = true →
    s.closed j = false

instance : Decidable s.ClosedQuietFirstClass := by unfold ClosedQuietFirstClass; infer_instance

/-- No active non-first-class Workflow works on any Job. -/
def ChildFree : Prop :=
  ∀ w j, (s.wf w).active = true → (s.wf w).firstClass = false → (s.wf w).member j = false

instance : Decidable s.ChildFree := by unfold ChildFree; infer_instance

/-- `close_now!`: cancel every active Workflow working on `j`, whatever its
    kind (`other_active_workflows`), then close. -/
def closeNow (j : Fin nJ) : World nJ nW :=
  { closed := upd s.closed j true
    wf := fun w => if (s.wf w).member j then { s.wf w with active := false } else s.wf w }

/-- `close_now!` before the fix: cancel only *first-class* Workflows working
    on `j`, then close. -/
def closeNowBefore (j : Fin nJ) : World nJ nW :=
  { closed := upd s.closed j true
    wf := fun w => if (s.wf w).member j && (s.wf w).firstClass then { s.wf w with active := false }
      else s.wf w }

/-- The old behavior: close without touching Workflows. -/
def plainClose (j : Fin nJ) : World nJ nW := { s with closed := upd s.closed j true }

/-- Some active first-class landing Workflow is working on `j`. -/
def landingOwner (j : Fin nJ) (w : Fin nW) : Prop :=
  (s.wf w).active = true ∧ (s.wf w).landing = true ∧ (s.wf w).firstClass = true ∧
    (s.wf w).member j = true

instance (j : Fin nJ) (w : Fin nW) : Decidable (s.landingOwner j w) := by
  unfold landingOwner; infer_instance

/-- A step of active Workflow `w` asks for `j` to be closed when `w` finishes. -/
def requestClose (w : Fin nW) (j : Fin nJ) : World nJ nW :=
  { s with wf := upd s.wf w { s.wf w with pending := upd (s.wf w).pending j true } }

/-- External close (PR poller, grace expiry, …): when an active landing
    Workflow `w` owns the Job, defer to it (`requestClose w j`); otherwise
    `closeNow j`. Both cases are covered by the theorems below. -/
def externalClose (j : Fin nJ) (owner : Option (Fin nW)) : World nJ nW :=
  match owner with
  | some w => s.requestClose w j
  | none => s.closeNow j

/-- External close before the fix, closing with `closeNowBefore`. -/
def externalCloseBefore (j : Fin nJ) (owner : Option (Fin nW)) : World nJ nW :=
  match owner with
  | some w => s.requestClose w j
  | none => s.closeNowBefore j

/-- Apply pending closures one Job at a time, each with `closeNow`. -/
def applyPending (w : Fin nW) : List (Fin nJ) → World nJ nW → World nJ nW
  | [], t => t
  | j :: js, t => applyPending w js (if (s.wf w).pending j then t.closeNow j else t)

/-- `w` finishes (any terminal state), then its pending closures are applied. -/
def finish (w : Fin nW) : World nJ nW :=
  let t : World nJ nW := { s with wf := upd s.wf w { s.wf w with active := false } }
  s.applyPending w (List.finRange nJ) t

end World

open World

theorem quiet_first_class_of_quiet {s : World nJ nW} (h : s.ClosedQuiet) :
    s.ClosedQuietFirstClass :=
  fun w j ha _ hm => h w j ha hm

/-- Without active non-first-class Workflows the restricted invariant is the
    full one. -/
theorem quiet_of_childFree {s : World nJ nW} (hc : s.ChildFree) (h : s.ClosedQuietFirstClass) :
    s.ClosedQuiet := by
  intro w j ha hm
  cases hf : (s.wf w).firstClass
  · have := hc w j ha hf; rw [this] at hm; cases hm
  · exact h w j ha hf hm

theorem closeNow_quiet_first_class {s : World nJ nW} (j : Fin nJ) (h : s.ClosedQuietFirstClass) :
    (s.closeNow j).ClosedQuietFirstClass := by
  intro w k ha hf hm
  simp only [closeNow] at ha hf hm ⊢
  by_cases hc : (s.wf w).member j = true
  · simp [hc] at ha
  · simp only [hc, Bool.false_eq_true, ite_false] at ha hf hm
    simp only [upd]
    by_cases hk : k = j
    · subst hk; exact absurd hm hc
    · simp [hk]; exact h w k ha hf hm

theorem closeNow_childFree {s : World nJ nW} (j : Fin nJ) (h : s.ChildFree) :
    (s.closeNow j).ChildFree := by
  intro w k ha hf
  simp only [closeNow] at ha hf ⊢
  by_cases hc : (s.wf w).member j = true
  · simp [hc] at ha
  · simp only [hc, Bool.false_eq_true, ite_false] at ha hf ⊢
    exact h w k ha hf

theorem closeNow_quiet {s : World nJ nW} (j : Fin nJ) (h : s.ClosedQuiet) :
    (s.closeNow j).ClosedQuiet := by
  intro w k ha hm
  simp only [closeNow] at ha hm ⊢
  by_cases hc : (s.wf w).member j = true
  · simp [hc] at ha
  · simp only [hc, Bool.false_eq_true, ite_false] at ha hm
    simp only [upd]
    by_cases hk : k = j
    · subst hk; exact absurd hm hc
    · simp [hk]; exact h w k ha hm

/-- Before the fix, the first-class-only close kept the restricted invariant. -/
theorem closeNowBefore_quiet_first_class {s : World nJ nW} (j : Fin nJ)
    (h : s.ClosedQuietFirstClass) : (s.closeNowBefore j).ClosedQuietFirstClass := by
  intro w k ha hf hm
  simp only [closeNowBefore] at ha hf hm ⊢
  by_cases hc : ((s.wf w).member j && (s.wf w).firstClass) = true
  · simp [hc] at ha
  · simp only [hc, Bool.false_eq_true, ite_false] at ha hf hm
    simp only [upd]
    by_cases hk : k = j
    · subst hk; simp [hm, hf] at hc
    · simp [hk]; exact h w k ha hf hm

theorem closeNowBefore_childFree {s : World nJ nW} (j : Fin nJ) (h : s.ChildFree) :
    (s.closeNowBefore j).ChildFree := by
  intro w k ha hf
  simp only [closeNowBefore] at ha hf ⊢
  by_cases hc : ((s.wf w).member j && (s.wf w).firstClass) = true
  · simp [hc] at ha
  · simp only [hc, Bool.false_eq_true, ite_false] at ha hf ⊢
    exact h w k ha hf

/-- Before the fix, `ClosedQuiet` survived a close only under `ChildFree`. -/
theorem closeNowBefore_quiet {s : World nJ nW} (j : Fin nJ) (hc : s.ChildFree)
    (h : s.ClosedQuiet) : (s.closeNowBefore j).ClosedQuiet :=
  quiet_of_childFree (closeNowBefore_childFree j hc)
    (closeNowBefore_quiet_first_class j (quiet_first_class_of_quiet h))

theorem requestClose_quiet_first_class {s : World nJ nW} (w : Fin nW) (j : Fin nJ)
    (h : s.ClosedQuietFirstClass) : (s.requestClose w j).ClosedQuietFirstClass := by
  intro v k ha hf hm
  simp only [requestClose, upd] at ha hf hm ⊢
  by_cases hv : v = w
  · subst hv; simp at ha hf hm; exact h v k ha hf hm
  · simp [hv] at ha hf hm; exact h v k ha hf hm

theorem requestClose_childFree {s : World nJ nW} (w : Fin nW) (j : Fin nJ) (h : s.ChildFree) :
    (s.requestClose w j).ChildFree := by
  intro v k ha hf
  simp only [requestClose, upd] at ha hf ⊢
  by_cases hv : v = w
  · subst hv; simp at ha hf ⊢; exact h v k ha hf
  · simp [hv] at ha hf ⊢; exact h v k ha hf

theorem requestClose_quiet {s : World nJ nW} (w : Fin nW) (j : Fin nJ)
    (h : s.ClosedQuiet) : (s.requestClose w j).ClosedQuiet := by
  intro v k ha hm
  simp only [requestClose, upd] at ha hm ⊢
  by_cases hv : v = w
  · subst hv; simp at ha hm; exact h v k ha hm
  · simp [hv] at ha hm; exact h v k ha hm

theorem externalClose_quiet_first_class {s : World nJ nW} (j : Fin nJ) (owner : Option (Fin nW))
    (h : s.ClosedQuietFirstClass) : (s.externalClose j owner).ClosedQuietFirstClass := by
  cases owner with
  | some w => exact requestClose_quiet_first_class w j h
  | none => exact closeNow_quiet_first_class j h

theorem externalClose_childFree {s : World nJ nW} (j : Fin nJ) (owner : Option (Fin nW))
    (h : s.ChildFree) : (s.externalClose j owner).ChildFree := by
  cases owner with
  | some w => exact requestClose_childFree w j h
  | none => exact closeNow_childFree j h

theorem externalClose_quiet {s : World nJ nW} (j : Fin nJ) (owner : Option (Fin nW))
    (h : s.ClosedQuiet) : (s.externalClose j owner).ClosedQuiet := by
  cases owner with
  | some w => exact requestClose_quiet w j h
  | none => exact closeNow_quiet j h

/-- `applyPending` preserves any property `closeNow` preserves. -/
theorem applyPending_preserves {s : World nJ nW} (w : Fin nW) (P : World nJ nW → Prop)
    (hP : ∀ (t : World nJ nW) (j : Fin nJ), P t → P (t.closeNow j)) :
    ∀ (js : List (Fin nJ)) (t : World nJ nW), P t → P (s.applyPending w js t)
  | [], _, ht => ht
  | j :: js, t, ht => by
    simp only [applyPending]
    apply applyPending_preserves w P hP js
    split
    · exact hP t j ht
    · exact ht

theorem applyPending_quiet_first_class {s : World nJ nW} (w : Fin nW)
    (js : List (Fin nJ)) (t : World nJ nW) (ht : t.ClosedQuietFirstClass) :
    (s.applyPending w js t).ClosedQuietFirstClass :=
  applyPending_preserves w _ (fun _ j h => closeNow_quiet_first_class j h) js t ht

theorem applyPending_quiet {s : World nJ nW} (w : Fin nW)
    (js : List (Fin nJ)) (t : World nJ nW) (ht : t.ClosedQuiet) :
    (s.applyPending w js t).ClosedQuiet :=
  applyPending_preserves w _ (fun _ j h => closeNow_quiet j h) js t ht

theorem finish_quiet_first_class {s : World nJ nW} (w : Fin nW) (h : s.ClosedQuietFirstClass) :
    (s.finish w).ClosedQuietFirstClass := by
  unfold finish
  apply applyPending_quiet_first_class
  intro v k ha hf hm
  simp only [upd] at ha hf hm
  by_cases hv : v = w
  · simp [hv] at ha
  · simp [hv] at ha hf hm; exact h v k ha hf hm

theorem finish_childFree {s : World nJ nW} (w : Fin nW) (h : s.ChildFree) :
    (s.finish w).ChildFree := by
  unfold finish
  apply applyPending_preserves w _ (fun _ j h => closeNow_childFree j h)
  intro v k ha hf
  simp only [upd] at ha hf ⊢
  by_cases hv : v = w
  · simp [hv] at ha
  · simp [hv] at ha hf ⊢; exact h v k ha hf

theorem finish_quiet {s : World nJ nW} (w : Fin nW) (h : s.ClosedQuiet) :
    (s.finish w).ClosedQuiet := by
  unfold finish
  apply applyPending_quiet
  intro v k ha hm
  simp only [upd] at ha hm
  by_cases hv : v = w
  · simp [hv] at ha
  · simp [hv] at ha hm; exact h v k ha hm

/-- Every pending closure is honored once the Workflow finishes. -/
theorem applyPending_closes {s : World nJ nW} (w : Fin nW) :
    ∀ (js : List (Fin nJ)) (t : World nJ nW) (j : Fin nJ),
      (j ∈ js ∧ (s.wf w).pending j = true) ∨ t.closed j = true →
      (s.applyPending w js t).closed j = true
  | [], _, _, h => by
    rcases h with ⟨hm, _⟩ | h
    · cases hm
    · exact h
  | k :: js, t, j, h => by
    simp only [applyPending]
    apply applyPending_closes w js
    by_cases hkj : k = j
    · subst hkj
      rcases h with ⟨_, hp⟩ | hc
      · right; simp [hp, closeNow, upd]
      · right
        split
        · simp [closeNow, upd]
        · exact hc
    · rcases h with ⟨hm, hp⟩ | hc
      · left
        refine ⟨?_, hp⟩
        rcases List.mem_cons.mp hm with he | hm'
        · exact absurd he.symm hkj
        · exact hm'
      · right
        split
        · simp only [closeNow, upd]; simp [hc]
        · exact hc

theorem finish_honors_pending {s : World nJ nW} (w : Fin nW) (j : Fin nJ)
    (hp : (s.wf w).pending j = true) : (s.finish w).closed j = true :=
  applyPending_closes w _ _ j (Or.inl ⟨List.mem_finRange j, hp⟩)

/-- The old close leaves a concurrent Workflow running on the closed Job. -/
theorem plainClose_breaks :
    let s : World 1 1 := { closed := fun _ => false,
                           wf := fun _ => ⟨true, false, true, fun _ => true, fun _ => false⟩ }
    s.ClosedQuiet ∧ ¬ (s.plainClose 0).ClosedQuiet := by
  decide

/-- Record of the bug: the first-class-only `close_now!` left an active
    non-first-class Workflow (for example a queued `visual_diff`) working on
    the Job it just closed. The fixed `close_now!` cancels it. -/
theorem closeNow_child_counterexample :
    let s : World 1 1 := { closed := fun _ => false,
                           wf := fun _ => ⟨true, false, false, fun _ => true, fun _ => false⟩ }
    s.ClosedQuiet ∧ ¬ (s.closeNowBefore 0).ClosedQuiet ∧ (s.closeNow 0).ClosedQuiet := by
  decide

/-- The same held for an external close: a non-first-class Workflow is never
    a landing owner, so the closer closed now and the Workflow survived. The
    fixed close cancels it. -/
theorem externalClose_child_counterexample :
    let s : World 1 1 := { closed := fun _ => false,
                           wf := fun _ => ⟨true, false, false, fun _ => true, fun _ => false⟩ }
    (∀ w, ¬ s.landingOwner 0 w) ∧ ¬ (s.externalCloseBefore 0 none).ClosedQuiet ∧
      (s.externalClose 0 none).ClosedQuiet := by
  decide

end JobClosure
end SyrusModel
