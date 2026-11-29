/-!
# A failed whole-Job attempt is live only while no newer attempt replaced it

`Workflows::AutoRetrySupersession.superseded_by_later_job_attempt?`: a failed
`retry`-kind Workflow is superseded by any newer, non-cancelled whole-Job
attempt, except one still in flight that was launched for that very source
(the retry answering it). Planning (reconciler), execution (`AutoRetryJob`,
`AutoRetryAttempt#stale_pending_reason`), the repair executor and cleanup
(`CancelStaleAutoRetryWorkflow`) all ask this one predicate.

Attempts on one Job are indexed by creation order. Whole-Job attempts are
serialized by the Job's WorkUnit lock, so an attempt created later than
another was created after it finished: the model's "later" is the code's
`created_at > finished_at`.

Proved:
- at most one failed attempt is live at a time, so the retry planner can never
  re-run an older attempt beside a newer one (the production shape: an older
  retry's failure planned again once a newer attempt implemented the Job);
- the retry answering a source never supersedes it while in flight (a retry
  never cancels itself as stale), and does once it finishes;
- the old rule (only a later *succeeded validating* Workflow supersedes) kept
  the older failure live after a non-validating resume finished the Job.
-/

namespace SyrusModel
namespace AttemptSupersession

inductive St | failed | succeeded | cancelled | inflight
  deriving DecidableEq, Repr

structure A where
  st : St
  /-- index of the source this attempt is an auto-retry for -/
  answers : Option Nat
  /-- graders ran in this attempt (a checkpoint resume of prepare + pr_open does not) -/
  validating : Bool := true
  deriving DecidableEq, Repr

/-- `j` replaces `i`: later, not cancelled, and not the in-flight answer to `i`. -/
def replaces (as : List A) (i j : Nat) : Prop :=
  i < j ∧ ∃ a, as[j]? = some a ∧ a.st ≠ .cancelled ∧ ¬ (a.st = .inflight ∧ a.answers = some i)

def live (as : List A) (i : Nat) : Prop :=
  (∃ a, as[i]? = some a ∧ a.st = .failed) ∧ ∀ j, ¬ replaces as i j

theorem at_most_one_live (as : List A) (i k : Nat) (hi : live as i) (hk : live as k) : i = k := by
  rcases Nat.lt_trichotomy i k with h | h | h
  · exfalso
    obtain ⟨⟨a, ha, hf⟩, _⟩ := hk
    exact hi.2 k ⟨h, a, ha, by simp [hf], by simp [hf]⟩
  · exact h
  · exfalso
    obtain ⟨⟨a, ha, hf⟩, _⟩ := hi
    exact hk.2 i ⟨h, a, ha, by simp [hf], by simp [hf]⟩

/-- The answering retry, while in flight, does not replace its source. -/
theorem answer_in_flight_keeps_source (as : List A) (i j : Nat) (a : A)
    (ha : as[j]? = some a) (hs : a.st = .inflight) (hans : a.answers = some i) :
    ¬ ∃ b, as[j]? = some b ∧ b.st ≠ .cancelled ∧ ¬ (b.st = .inflight ∧ b.answers = some i) := by
  rintro ⟨b, hb, _, hn⟩
  rw [ha] at hb; cases hb
  exact hn ⟨hs, hans⟩

/-- Once it finished (either way), it does. -/
theorem finished_answer_replaces (as : List A) (i j : Nat) (a : A) (hij : i < j)
    (ha : as[j]? = some a) (hfin : a.st = .failed ∨ a.st = .succeeded) : replaces as i j := by
  refine ⟨hij, a, ha, ?_, ?_⟩ <;> rcases hfin with h | h <;> simp [h]

/-- The old rule: only a later succeeded validating attempt supersedes. -/
def oldLive (as : List A) (i : Nat) : Bool :=
  (as[i]?.map (·.st == .failed)).getD false &&
    !((as.drop (i + 1)).any fun a => a.st == .succeeded && a.validating)

/-- The incident: retry 0 failed; retry 1 graded but failed at pr_open; its
    checkpoint resume (attempt 2, no grader) implemented the Job. -/
def incident : List A :=
  [⟨.failed, none, true⟩, ⟨.failed, some 0, true⟩, ⟨.succeeded, none, false⟩]

theorem old_rule_kept_older_failure_live : oldLive incident 0 = true := by decide

theorem new_rule_supersedes_it : ¬ live incident 0 := by
  rintro ⟨_, h⟩
  exact h 2 ⟨by decide, ⟨.succeeded, none, false⟩, rfl, by decide, by decide⟩

end AttemptSupersession
end SyrusModel
