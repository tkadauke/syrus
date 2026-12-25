/-!
# Investigation escalation

When an incident opens and the monitor's alert policy says investigate, one
investigation-only Job starts (`Monitors::Investigations::Starter`). The agent
reports a typed verdict with at most one proposed fix
(`Investigations::Submission`); the operator accepts or rejects the fix
(`Investigations::Decision`). An `inconclusive` verdict and an investigation that
fails go to the operator (`Investigations::Escalation`) and are never retried.

The model is one incident's investigation and the events that reach it:

* `policyStart linked`: the alert policy starts the investigation; with no
  repository linked to the target it is recorded as failed instead;
* `operatorStart`: an operator or `monitor_investigate` starts it;
* `report v p auto`: the agent reported verdict `v` with proposal `p`; `auto`
  says the monitor's alert policy files `product_regression` fix Jobs on its own;
* `jobFailed`: the investigation Job failed or closed without a verdict;
* `accept` / `reject`: the operator decides the proposal.

Proved here:

* at most one investigation per incident, whatever the events
  (`run_at_most_one_investigation`);
* an investigation that fails, and an `inconclusive` verdict, each hand the
  incident to the operator, and only once (`failed_escalates`,
  `inconclusive_escalates`, `escalate_idempotent`);
* a failed investigation is never retried: nothing changes it, and nothing starts
  another (`failed_is_final`); a reported one keeps its verdict
  (`reported_is_final`);
* no fix is applied without acceptance unless the policy files it: a fix is
  applied only when the decision is `accepted` or `filedAutomatically`
  (`no_fix_without_acceptance`), and a fix is filed automatically only by a
  `product_regression` report of a fix Job under the filing policy
  (`filed_automatically_needs_policy`);
* a decision is final (`decision_final`).
-/

namespace MonitorsModel
namespace InvestigationEscalation

inductive Verdict where
  | productRegression
  | environment
  | providerOutage
  | monitorDefect
  | inconclusive
  deriving DecidableEq, Repr

/-- The one proposed fix (`Investigation::proposal_kind`). -/
inductive Proposal where
  | fixJob
  | monitorChange
  | rollback
  deriving DecidableEq, Repr

/-- `Investigation#state`, with `none` before one is started. -/
inductive Phase where
  | none
  | started
  | reported
  | failed
  deriving DecidableEq, Repr

/-- `Investigation#decision`. -/
inductive Decision where
  | none
  | pending
  | accepted
  | rejected
  | filedAutomatically
  deriving DecidableEq, Repr

structure World where
  /-- How many investigations the incident has (the unique index). -/
  investigations : Nat
  phase : Phase
  verdict : Option Verdict
  proposal : Option Proposal
  decision : Decision
  /-- Whether the incident was handed to the operator (`escalated_at`). -/
  escalated : Bool
  /-- Operator notifications: the escalation and an accepted rollback. -/
  notices : Nat
  /-- Fixes Syrus applied: a filed fix Job or a saved monitor change. -/
  applied : Nat
  deriving DecidableEq, Repr

def initial : World := ⟨0, .none, Option.none, Option.none, .none, false, 0, 0⟩

inductive Event where
  | policyStart (linked : Bool)
  | operatorStart
  | report (v : Verdict) (p : Option Proposal) (auto : Bool)
  | jobFailed
  | accept
  | reject
  deriving DecidableEq, Repr

/-- `Escalation#call`: stamped once, so a second call changes nothing. -/
def escalate (w : World) : World :=
  { w with escalated := true, notices := if w.escalated then w.notices else w.notices + 1 }

/-- `Starter#start`: an incident has one investigation. -/
def start (w : World) : World :=
  if w.investigations = 0 then { w with investigations := 1, phase := .started } else w

/-- A policy start that cannot start (`Starter#record_failure`). -/
def failStart (w : World) : World :=
  if w.investigations = 0 then escalate { w with investigations := 1, phase := .failed } else w

/-- `Submission#record` and `#follow_up`. -/
def reported (w : World) (v : Verdict) (p : Option Proposal) (auto : Bool) : World :=
  let w1 : World := { w with phase := .reported, verdict := some v, proposal := p,
                             decision := if p.isSome then .pending else .none }
  let w2 := if v = .inconclusive then escalate w1 else w1
  if auto = true ∧ v = .productRegression ∧ p = some .fixJob then
    { w2 with decision := .filedAutomatically, applied := w2.applied + 1 }
  else w2

/-- `Decision#accept`: a rollback only tells the operator; the other two are done. -/
def acceptIt (w : World) : World :=
  match w.proposal with
  | some .rollback => { w with decision := .accepted, notices := w.notices + 1 }
  | some _ => { w with decision := .accepted, applied := w.applied + 1 }
  | Option.none => w

def apply (w : World) : Event → World
  | .policyStart linked => if linked then start w else failStart w
  | .operatorStart => start w
  | .report v p auto => if w.phase = .started then reported w v p auto else w
  | .jobFailed => if w.phase = .started then escalate { w with phase := .failed } else w
  | .accept => if w.phase = .reported ∧ w.decision = .pending then acceptIt w else w
  | .reject => if w.phase = .reported ∧ w.decision = .pending then { w with decision := .rejected } else w

def run (w : World) (es : List Event) : World := es.foldl apply w

/-! ## Escalation happens once -/

theorem escalate_idempotent (w : World) : escalate (escalate w) = escalate w := by
  unfold escalate
  cases w with | mk a b c d e f g h => cases f <;> simp

/-! ## The invariant every reachable world satisfies -/

structure Inv (w : World) : Prop where
  one : w.investigations ≤ 1
  zero : w.investigations = 0 → w.phase = .none
  failed : w.phase = .failed → w.escalated = true
  inconclusive : w.verdict = some .inconclusive → w.escalated = true
  idle : w.phase ≠ .reported → w.decision = .none ∧ w.applied = 0
  applied : 0 < w.applied → w.decision = .accepted ∨ w.decision = .filedAutomatically

theorem inv_initial : Inv initial := by
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩ <;> simp [initial]

theorem escalate_fields (w : World) :
    (escalate w).phase = w.phase ∧ (escalate w).decision = w.decision ∧ (escalate w).applied = w.applied ∧
    (escalate w).verdict = w.verdict ∧ (escalate w).investigations = w.investigations ∧
    (escalate w).proposal = w.proposal := by
  simp [escalate]

theorem escalate_escalated (w : World) : (escalate w).escalated = true := by
  simp [escalate]

theorem inv_start (w : World) (h : Inv w) : Inv (start w) := by
  obtain ⟨h1, h2, h3, h4, h5, h6⟩ := h
  unfold start
  split
  · rename_i hz
    have hp := h2 hz
    have hi := h5 (by simp [hp])
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩ <;> simp_all
  · exact ⟨h1, h2, h3, h4, h5, h6⟩

theorem inv_failStart (w : World) (h : Inv w) : Inv (failStart w) := by
  obtain ⟨h1, h2, h3, h4, h5, h6⟩ := h
  unfold failStart
  split
  · rename_i hz
    have hp := h2 hz
    have hi := h5 (by simp [hp])
    obtain ⟨ep, ed, ea, ev, ei, epr⟩ := escalate_fields { w with investigations := 1, phase := Phase.failed }
    have ee := escalate_escalated { w with investigations := 1, phase := Phase.failed }
    refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩
    · rw [ei]; simp
    · intro hz'; rw [ei] at hz'; simp at hz'
    · intro _; exact ee
    · intro _; exact ee
    · intro _; rw [ed, ea]; simp [hi.1, hi.2]
    · intro ha; rw [ea] at ha; simp [hi.2] at ha
  · exact ⟨h1, h2, h3, h4, h5, h6⟩

theorem inv_reported (w : World) (v : Verdict) (p : Option Proposal) (auto : Bool)
    (h : Inv w) (hs : w.phase = .started) : Inv (reported w v p auto) := by
  obtain ⟨h1, h2, h3, h4, h5, h6⟩ := h
  have hi := h5 (by simp [hs])
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩ <;>
    rcases p with _ | ⟨_ | _ | _⟩ <;> cases v <;> cases auto <;> simp_all [reported, escalate]

theorem inv_jobFailed (w : World) (h : Inv w) (hs : w.phase = .started) :
    Inv (escalate { w with phase := .failed }) := by
  obtain ⟨h1, h2, h3, h4, h5, h6⟩ := h
  have hi := h5 (by simp [hs])
  have hz : w.investigations ≠ 0 := fun hz => by have := h2 hz; simp_all
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩ <;> simp_all [escalate]

theorem inv_accept (w : World) (h : Inv w) (hr : w.phase = .reported) (hd : w.decision = .pending) :
    Inv (acceptIt w) := by
  obtain ⟨h1, h2, h3, h4, h5, h6⟩ := h
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩ <;>
    rcases hp : w.proposal with _ | ⟨_ | _ | _⟩ <;> simp_all [acceptIt]

theorem inv_apply (w : World) (e : Event) (h : Inv w) : Inv (apply w e) := by
  cases e with
  | policyStart linked =>
    cases linked
    · simpa [apply] using inv_failStart w h
    · simpa [apply] using inv_start w h
  | operatorStart => simpa [apply] using inv_start w h
  | report v p auto =>
    simp only [apply]
    split
    · rename_i hs; exact inv_reported w v p auto h hs
    · exact h
  | jobFailed =>
    simp only [apply]
    split
    · rename_i hs; exact inv_jobFailed w h hs
    · exact h
  | accept =>
    simp only [apply]
    split
    · rename_i hc; exact inv_accept w h hc.1 hc.2
    · exact h
  | reject =>
    simp only [apply]
    split
    · rename_i hc
      obtain ⟨h1, h2, h3, h4, h5, h6⟩ := h
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_⟩ <;> simp_all
    · exact h

theorem inv_run (w : World) (es : List Event) (h : Inv w) : Inv (run w es) := by
  induction es generalizing w with
  | nil => simpa [run] using h
  | cons e rest ih => exact ih (apply w e) (inv_apply w e h)

/-- Every reachable world satisfies the invariant. -/
theorem inv_reachable (es : List Event) : Inv (run initial es) := inv_run initial es inv_initial

/-! ## At most one investigation per incident -/

theorem at_most_one_investigation (w : World) (e : Event) (h : Inv w) : (apply w e).investigations ≤ 1 :=
  (inv_apply w e h).one

theorem run_at_most_one_investigation (es : List Event) : (run initial es).investigations ≤ 1 :=
  (inv_reachable es).one

/-! ## A failure and an inconclusive verdict go to the operator, once -/

theorem failed_escalates (es : List Event) : (run initial es).phase = .failed → (run initial es).escalated = true :=
  (inv_reachable es).failed

theorem inconclusive_escalates (es : List Event) :
    (run initial es).verdict = some .inconclusive → (run initial es).escalated = true :=
  (inv_reachable es).inconclusive

/-! ## Nothing is retried -/

/-- A failed investigation stays failed, and no event starts another. -/
theorem failed_is_final (w : World) (e : Event) (h : Inv w) (hf : w.phase = .failed) :
    (apply w e).phase = .failed ∧ (apply w e).investigations = w.investigations := by
  obtain ⟨h1, h2, h3, h4, h5, h6⟩ := h
  have hz : w.investigations ≠ 0 := fun hz => by have := h2 hz; simp_all
  cases e <;> simp_all [apply, start, failStart]

/-- A reported investigation keeps its phase and verdict. -/
theorem reported_is_final (w : World) (e : Event) (h : Inv w) (hr : w.phase = .reported) :
    (apply w e).phase = .reported ∧ (apply w e).verdict = w.verdict := by
  obtain ⟨h1, h2, h3, h4, h5, h6⟩ := h
  have hz : w.investigations ≠ 0 := fun hz => by have := h2 hz; simp_all
  cases e with
  | policyStart linked => cases linked <;> simp_all [apply, start, failStart]
  | operatorStart => simp_all [apply, start]
  | report v p auto => simp_all [apply]
  | jobFailed => simp_all [apply]
  | accept =>
    by_cases hc : w.phase = .reported ∧ w.decision = .pending
    · simp only [apply, hc, and_self, ↓reduceIte]
      rcases hp : w.proposal with _ | ⟨_ | _ | _⟩ <;> simp_all [acceptIt]
    · simp_all [apply]
  | reject => by_cases hc : w.phase = .reported ∧ w.decision = .pending <;> simp_all [apply]

/-! ## No fix is applied without acceptance, unless the policy files it -/

theorem no_fix_without_acceptance (es : List Event) :
    0 < (run initial es).applied →
      (run initial es).decision = .accepted ∨ (run initial es).decision = .filedAutomatically :=
  (inv_reachable es).applied

/-- A fix is filed automatically only by a `product_regression` report of a fix
Job under the filing policy. -/
theorem filed_automatically_needs_policy (w : World) (e : Event)
    (h : (apply w e).decision = .filedAutomatically) :
    w.decision = .filedAutomatically ∨ e = .report .productRegression (some .fixJob) true := by
  cases e with
  | policyStart linked =>
    left
    cases linked <;> by_cases hz : w.investigations = 0 <;> simp_all [apply, start, failStart, escalate]
  | operatorStart =>
    left
    by_cases hz : w.investigations = 0 <;> simp_all [apply, start]
  | report v p auto =>
    by_cases hs : w.phase = .started
    · right
      simp only [apply, hs, ↓reduceIte] at h
      rcases p with _ | ⟨_ | _ | _⟩ <;> cases v <;> cases auto <;> simp_all [reported, escalate]
    · left; simpa [apply, hs] using h
  | jobFailed =>
    left
    by_cases hs : w.phase = .started <;> simp_all [apply, escalate]
  | accept =>
    left
    by_cases hc : w.phase = .reported ∧ w.decision = .pending
    · simp [apply, hc] at h
      rcases hp : w.proposal with _ | ⟨_ | _ | _⟩ <;> simp_all [acceptIt]
    · simpa [apply, hc] using h
  | reject =>
    left
    by_cases hc : w.phase = .reported ∧ w.decision = .pending
    · simp [apply, hc] at h
    · simpa [apply, hc] using h

/-- A decision, once made, is never changed. -/
theorem decision_final (w : World) (e : Event) (h : Inv w)
    (hd : w.decision = .accepted ∨ w.decision = .rejected ∨ w.decision = .filedAutomatically) :
    (apply w e).decision = w.decision := by
  obtain ⟨h1, h2, h3, h4, h5, h6⟩ := h
  have hr : w.phase = .reported := by
    by_cases hp : w.phase = .reported
    · exact hp
    · have := (h5 hp).1
      rcases hd with hd | hd | hd <;> simp_all
  have hz : w.investigations ≠ 0 := fun hz => by have := h2 hz; simp_all
  cases e with
  | policyStart linked => cases linked <;> simp_all [apply, start, failStart]
  | operatorStart => simp_all [apply, start]
  | report v p auto => simp_all [apply]
  | jobFailed => simp_all [apply]
  | accept => rcases hd with hd | hd | hd <;> simp_all [apply]
  | reject => rcases hd with hd | hd | hd <;> simp_all [apply]

end InvestigationEscalation
end MonitorsModel
