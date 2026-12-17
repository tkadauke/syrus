/-!
# Plugin host: a worker without a plugin never fails that plugin's step early

NY17 (decided): "We need to prevent that." A worker that lacks a plugin can
claim a Run of that plugin's step kind, because a Run is routed to a queue
every worker of that OS consumes. `Steps.handler_for` then raised and the Step
failed terminally (`failed_on_first_wrong_worker`).

Mirrors `RunJob#hand_back_unknown_step_kind?` and `#step_kind_provided_here?`
(`app/jobs/run_job.rb`). After the fix, a worker that does not provide the
step's kind hands the Run back to the queue while the Step's recorded
`unknown_kind_handbacks` is below `RunJob::UNKNOWN_KIND_HANDBACK_LIMIT`, before
letting it fail as unknown. A capable worker that claims it in the meantime
runs it. The model takes the limit as a parameter; `limit` is the real value,
20. For every limit and every claim sequence by capable (`true`) or incapable
(`false`) workers:

- the Step fails only after `limit` hand-backs (`fails_only_after_budget`);
- if a capable worker claims it before the budget is spent, it runs
  (`capable_claim_runs`).

Routing by plugin (per-plugin queues) would avoid the hand-backs entirely;
that is a larger change, noted with NY17.
-/

namespace SyrusModel
namespace UnknownKindHandback

inductive Outcome where
  | ran
  | failed
  | pending
deriving DecidableEq, Repr

/-- `RunJob::UNKNOWN_KIND_HANDBACK_LIMIT`. -/
def limit : Nat := 20

/-- After: each incapable claim hands back until the budget `lim` is spent.
`n` is the recorded `unknown_kind_handbacks`. -/
def run (lim : Nat) : Nat → List Bool → Outcome
  | _, [] => .pending
  | n, capable :: rest =>
    if capable then .ran
    else if n < lim then run lim (n + 1) rest
    else .failed

/-- Before: the first claim decided. -/
def runBefore : List Bool → Outcome
  | [] => .pending
  | capable :: _ => if capable then .ran else .failed

def handbacksBeforeCapable (cs : List Bool) : Nat := (cs.takeWhile (· == false)).length

/-- A failure needs more incapable claims (from `n` on) than the budget. -/
theorem fails_only_after_budget (lim : Nat) :
    ∀ (n : Nat) (cs : List Bool), run lim n cs = .failed →
      lim < n + handbacksBeforeCapable cs := by
  intro n cs
  induction cs generalizing n with
  | nil => simp [run]
  | cons c rest ih =>
    cases c with
    | true => simp [run]
    | false =>
      have hb : handbacksBeforeCapable (false :: rest) = handbacksBeforeCapable rest + 1 := by
        simp [handbacksBeforeCapable, List.takeWhile]
      intro h
      rw [hb]
      by_cases hn : n < lim
      · simp [run, hn] at h
        have := ih (n + 1) h
        omega
      · omega

/-- A capable claim among the first `lim - n + 1` claims runs the Step. -/
theorem capable_claim_runs (lim : Nat) :
    ∀ (n : Nat) (cs : List Bool), n ≤ lim → true ∈ cs.take (lim - n + 1) →
      run lim n cs = .ran := by
  intro n cs
  induction cs generalizing n with
  | nil => simp
  | cons c rest ih =>
    cases c with
    | true => simp [run]
    | false =>
      intro hle hmem
      have htake : (false :: rest).take (lim - n + 1) = false :: rest.take (lim - n) := rfl
      rw [htake] at hmem
      have hmem' : true ∈ rest.take (lim - n) := by simpa using hmem
      have hpos : 0 < lim - n := by
        rcases Nat.eq_zero_or_pos (lim - n) with h0 | h0
        · rw [h0] at hmem'; simp at hmem'
        · exact h0
      have hn : n < lim := by omega
      have hsub : lim - (n + 1) + 1 = lim - n := by omega
      simp only [run, hn, ite_true, Bool.false_eq_true, ite_false]
      exact ih (n + 1) (by omega) (by rw [hsub]; exact hmem')

/-- Both properties at the real limit, from a fresh Step. -/
theorem fails_only_after_budget_and_capable_claim_runs (cs : List Bool) :
    (run limit 0 cs = .failed → limit < handbacksBeforeCapable cs) ∧
      (true ∈ cs.take (limit + 1) → run limit 0 cs = .ran) := by
  refine ⟨fun h => ?_, fun h => capable_claim_runs limit 0 cs (Nat.zero_le _) (by simpa using h)⟩
  have := fails_only_after_budget limit 0 cs h
  omega

theorem failed_on_first_wrong_worker :
    runBefore [false, true] = .failed ∧ run limit 0 [false, true] = .ran := by
  decide

end UnknownKindHandback
end SyrusModel
