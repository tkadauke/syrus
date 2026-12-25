/-!
# Investigations of confirmed failures

An incident has at most one investigation (`Monitors::Investigation`, one row
per incident behind a unique index). It starts running as an investigation-only
Job (`Investigations::Starter#call`) and ends in one of two ways:

* it reports (`Investigations::Report#call`): a verdict with, for a verdict
  that has a cause to fix, one proposed fix. An `inconclusive` verdict carries no
  proposal and is escalated to the operator. A `product_regression` fix Job is
  filed at once only when the monitor files such Jobs automatically
  (`product_regression_handling`); every other proposal waits for an operator;
* it fails (`JobOutcome#call`): the Job failed, was stopped or finished without a
  verdict, and the operator is asked to decide.

The operator then accepts or rejects a waiting proposal
(`Investigations::Decision#accept`, `#reject`). The investigation itself never
makes the fix: a fix is applied only by an acceptance or by the monitor's
policy.

The model is one incident's investigation and the events that reach it. A
second `start` is the operator pressing the button again or the policy firing
twice; every event that does not apply is refused and changes nothing. The
failure of the Job to be created is left out (the specs cover it).

Proved here:

* at most one investigation per incident, whatever the events
  (`at_most_one_investigation`);
* an investigation that ended is never started again (`ended_is_never_restarted`,
  `failed_stays_failed`);
* an `inconclusive` verdict and a failed investigation are escalated, and an
  escalation is never taken back (`inconclusive_escalates`,
  `failed_escalates`, `escalation_is_kept`);
* no fix is applied without an acceptance unless the policy files it
  (`filed_needs_policy`, and `accept` is the only other way to `accepted`).
-/

namespace MonitorsModel
namespace Investigations

inductive Phase where
  | absent | running | reported | failed
  deriving DecidableEq, Repr

inductive Proposal where
  | unset | proposed | accepted | rejected | filedAutomatically
  deriving DecidableEq, Repr

inductive Verdict where
  | productRegression | inconclusive
  deriving DecidableEq, Repr

structure State where
  /-- Investigations ever started for the incident. -/
  started : Nat
  phase : Phase
  verdict : Option Verdict
  escalated : Bool
  proposal : Proposal
  /-- Whether the monitor files `product_regression` fix Jobs automatically. -/
  policy : Bool
  deriving DecidableEq, Repr

inductive Event where
  | start
  | report (v : Verdict)
  | jobFailed
  | accept
  | reject
  deriving DecidableEq, Repr

def initial (policy : Bool) : State :=
  { started := 0, phase := .absent, verdict := none, escalated := false, proposal := .unset, policy := policy }

def step (s : State) : Event → State
  | .start => if s.phase = .absent then { s with started := s.started + 1, phase := .running } else s
  | .report v =>
    if s.phase = .running then
      match v with
      | .inconclusive => { s with phase := .reported, verdict := some v, escalated := true }
      | .productRegression =>
        { s with phase := .reported, verdict := some v,
                 proposal := if s.policy then .filedAutomatically else .proposed }
    else s
  | .jobFailed => if s.phase = .running then { s with phase := .failed, escalated := true } else s
  | .accept => if s.proposal = .proposed then { s with proposal := .accepted } else s
  | .reject => if s.proposal = .proposed then { s with proposal := .rejected } else s

def run (policy : Bool) (es : List Event) : State :=
  es.foldl step (initial policy)

/-- What holds after every sequence of events. -/
structure Inv (s : State) : Prop where
  count : s.started ≤ 1
  started : s.phase = .absent ↔ s.started = 0
  failedEscalated : s.phase = .failed → s.escalated = true
  inconclusiveEscalated : s.verdict = some .inconclusive → s.escalated = true ∧ s.proposal = .unset
  proposalNeedsReport : s.proposal ≠ .unset → s.phase = .reported
  verdictNeedsReport : s.verdict ≠ none → s.phase = .reported
  filedNeedsPolicy : s.proposal = .filedAutomatically → s.policy = true ∧ s.verdict = some .productRegression
  runningIsBare : s.phase = .running → s.proposal = .unset ∧ s.verdict = none ∧ s.started = 1

theorem inv_initial (p : Bool) : Inv (initial p) := by
  refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;> simp [initial]

theorem inv_step (s : State) (e : Event) (h : Inv s) : Inv (step s e) := by
  obtain ⟨c, st, fe, ie, pr, vr, fp, rb⟩ := h
  cases e with
  | start =>
    by_cases hp : s.phase = .absent
    · have h0 := st.mp hp
      simp only [step, hp, ite_true]
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;> simp_all
    · simp only [step, hp, ite_false]
      exact ⟨c, st, fe, ie, pr, vr, fp, rb⟩
  | report v =>
    by_cases hp : s.phase = .running
    · obtain ⟨hu, hv, hs⟩ := rb hp
      cases v <;> simp only [step, hp, ite_true] <;>
        first
        | (refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;> simp_all)
        | (split <;> refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;> simp_all)
    · simp only [step, hp, ite_false]
      exact ⟨c, st, fe, ie, pr, vr, fp, rb⟩
  | jobFailed =>
    by_cases hp : s.phase = .running
    · obtain ⟨hu, hv, hs⟩ := rb hp
      simp only [step, hp, ite_true]
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;> simp_all
    · simp only [step, hp, ite_false]
      exact ⟨c, st, fe, ie, pr, vr, fp, rb⟩
  | accept =>
    by_cases hp : s.proposal = .proposed
    · simp only [step, hp, ite_true]
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;> simp_all
    · simp only [step, hp, ite_false]
      exact ⟨c, st, fe, ie, pr, vr, fp, rb⟩
  | reject =>
    by_cases hp : s.proposal = .proposed
    · simp only [step, hp, ite_true]
      refine ⟨?_, ?_, ?_, ?_, ?_, ?_, ?_, ?_⟩ <;> simp_all
    · simp only [step, hp, ite_false]
      exact ⟨c, st, fe, ie, pr, vr, fp, rb⟩

theorem inv_run (p : Bool) (es : List Event) : Inv (run p es) := by
  unfold run
  suffices ∀ (s : State), Inv s → Inv (es.foldl step s) from this _ (inv_initial p)
  induction es with
  | nil => intro s h; exact h
  | cons e rest ih => intro s h; exact ih _ (inv_step s e h)

/-- At most one investigation per incident, whatever the events. -/
theorem at_most_one_investigation (p : Bool) (es : List Event) : (run p es).started ≤ 1 :=
  (inv_run p es).count

/-- An investigation that was started is never started again. -/
theorem ended_is_never_restarted (s : State) (h : s.phase ≠ .absent) :
    step s .start = s := by
  simp [step, h]

/-- A failed investigation stays failed whatever follows. -/
theorem failed_stays_failed (s : State) (e : Event) (h : s.phase = .failed) :
    (step s e).phase = .failed := by
  cases e <;> simp [step, h] <;> split <;> simp_all

theorem inconclusive_escalates (p : Bool) (es : List Event)
    (h : (run p es).verdict = some .inconclusive) :
    (run p es).escalated = true ∧ (run p es).proposal = .unset :=
  (inv_run p es).inconclusiveEscalated h

theorem failed_escalates (p : Bool) (es : List Event) (h : (run p es).phase = .failed) :
    (run p es).escalated = true :=
  (inv_run p es).failedEscalated h

/-- An escalation is never taken back. -/
theorem escalation_is_kept (s : State) (e : Event) (h : s.escalated = true) :
    (step s e).escalated = true := by
  cases e with
  | report v => cases v <;> simp [step, h] <;> split <;> simp_all
  | _ => simp [step, h] <;> split <;> simp_all

/-- A fix filed by the policy needs the policy and a regression verdict. -/
theorem filed_needs_policy (p : Bool) (es : List Event)
    (h : (run p es).proposal = .filedAutomatically) :
    (run p es).policy = true ∧ (run p es).verdict = some .productRegression :=
  (inv_run p es).filedNeedsPolicy h

end Investigations
end MonitorsModel
