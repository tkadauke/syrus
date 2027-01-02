/-!
# A chat's busy flag always has an owner

`ChatSession#turn_in_flight` says the chat is busy. Wakeups
(`ChatWakeupFireJob`), deterministic outcome deliveries and the UI read it,
and a busy chat defers every wakeup until it clears. It is written by:

* the turn's enqueuer, which raises it and enqueues a `ChatTurnJob` for its
  message: `ChatSession::WakeupTurn#run`, `ChatQueuedMessagePromoter`, and a
  triggering user message (`ChatSession#record_message_turn_state!`);
* `ChatSession#begin_turn_for!`, which claims the turn for the job's message
  (recording `current_turn_message_id`) and keeps it raised;
* `ChatSession#end_turn_for!` / `fail_current_turn!`, which clear the claimed
  turn and lower the flag;
* `ChatTurnJob#perform` ending *without* a claim: the message was archived, the chat is an MCP bridge,
  `begin_turn_for!` refused the job, or an exception escaped before the claim
  and `discard_on StandardError` finished the job silently.

`ChatTurns.lean` proves the claimed-turn slot safe and deliberately models a
pre-claim exit as "no event", because such a job runs no agent. But the
enqueuer had already raised the flag *for* that job, so before the fix a
pre-claim exit left the flag raised with no claimed turn and no job left to
clear it (`before_strands`): a production chat stayed busy for two days and
its wakeup was retried forever. The fix (`ChatTurnJob#settle_unclaimed_turn!`
→ `ChatSession#settle_unclaimed_turn!`) lowers the flag on a pre-claim exit
unless a claimed turn or another turn job still owns it.

`Owned` -- the flag is raised only while a claimed turn or a pending turn job
exists -- holds after every finite schedule (`every_schedule_owned`). So once
no turn is claimed and every turn job has run, the flag is down
(`quiescent_flag_down`): a chat cannot be left busy by work that no longer
exists.

Abstractions: jobs are identified by ActiveJob id; a re-enqueue for admission
is one job ending and its successor being pending (`requeue`); a lost
Solid Queue row (deploy kill before execution) is outside the model, as are
database failures. The settle's check of other jobs reads Ready, Claimed and
Blocked executions (`ChatTurnLiveness#other_chat_turn_job?`).
-/

namespace SyrusModel
namespace TurnFlag

abbrev JobId := Nat

structure State where
  /-- `turn_in_flight` -/
  flag : Bool
  /-- `current_turn_message_id` is present -/
  claimed : Bool
  /-- ChatTurnJobs queued or running that have not yet claimed or exited -/
  jobs : List JobId
  deriving DecidableEq, Repr

inductive Event
  /-- An enqueuer raises the flag and enqueues `job`. -/
  | request (job : JobId)
  /-- `begin_turn_for!` succeeds for `job`. -/
  | claim (job : JobId)
  /-- `job` ends without claiming: archived message, bridge chat, refused claim, or exception. -/
  | exitUnclaimed (job : JobId)
  /-- Admission re-enqueues `job` as `next` and returns. -/
  | requeue (job next : JobId)
  /-- The claimed turn ends: `end_turn_for!` / `fail_current_turn!`. -/
  | finish
  /-- A writer that lowers the flag or sets it to the claim
  (`recalculate_turn_state!`, an untriggered promotion). -/
  | recalculate
  deriving DecidableEq, Repr

def claimJob (s : State) (job : JobId) : State :=
  if job ∈ s.jobs then { flag := true, claimed := true, jobs := s.jobs.erase job } else s

def requeueJob (s : State) (job next : JobId) : State :=
  if job ∈ s.jobs then { s with jobs := s.jobs.erase job ++ [next] } else s

/-- `ChatSession#settle_unclaimed_turn!`: lower the flag unless a claimed turn
or another pending job owns it. -/
def settle (s : State) (job : JobId) : State :=
  let rest := s.jobs.erase job
  { s with flag := s.flag && (s.claimed || !rest.isEmpty), jobs := rest }

def common (s : State) : Event → Option State
  | .request job => some { s with flag := true, jobs := s.jobs ++ [job] }
  | .claim job => some (claimJob s job)
  | .requeue job next => some (requeueJob s job next)
  | .finish => some { s with flag := false, claimed := false }
  | .recalculate => some { s with flag := s.claimed }
  | .exitUnclaimed _ => none

/-- The code as it was: a pre-claim exit only drops the job. -/
def stepBefore (s : State) (e : Event) : State :=
  match e with
  | .exitUnclaimed job => { s with jobs := s.jobs.erase job }
  | e => (common s e).getD s

/-- The code as it is: a pre-claim exit settles the flag. -/
def step (s : State) (e : Event) : State :=
  match e with
  | .exitUnclaimed job => settle s job
  | e => (common s e).getD s

def run (s : State) (events : List Event) : State := events.foldl step s
def runBefore (s : State) (events : List Event) : State := events.foldl stepBefore s

def Owned (s : State) : Prop := s.flag = true → s.claimed = true ∨ s.jobs ≠ []

def idle : State := ⟨false, false, []⟩

theorem idle_owned : Owned idle := by simp [Owned, idle]

/-- Counterexample to the old code: a wakeup's job exits before its claim and
the chat stays busy with no turn and no job. -/
theorem before_strands :
    runBefore idle [.request 0, .exitUnclaimed 0] = ⟨true, false, []⟩ ∧
      ¬ Owned (runBefore idle [.request 0, .exitUnclaimed 0]) := by
  have state : runBefore idle [.request 0, .exitUnclaimed 0] = ⟨true, false, []⟩ := by decide
  refine ⟨state, ?_⟩
  rw [state]
  simp [Owned]

theorem step_owned (s : State) (e : Event) (h : Owned s) : Owned (step s e) := by
  cases e with
  | request job => simp [step, common, Owned]
  | claim job =>
      simp only [step, common, Option.getD_some, claimJob]
      split <;> simp_all [Owned]
  | exitUnclaimed job =>
      simp only [step, settle, Owned]
      intro hf
      simp only [Bool.and_eq_true, Bool.or_eq_true, Bool.not_eq_true'] at hf
      rcases hf.2 with c | r
      · exact Or.inl c
      · right
        intro empty
        simp [empty] at r
  | requeue job next =>
      simp only [step, common, Option.getD_some, requeueJob]
      split <;> simp_all [Owned]
  | finish => simp [step, common, Owned]
  | recalculate =>
      simp only [step, common, Option.getD_some, Owned]
      intro hf
      exact Or.inl hf

theorem run_owned (s : State) (events : List Event) (h : Owned s) : Owned (run s events) := by
  induction events generalizing s with
  | nil => simpa [run] using h
  | cons e rest ih => exact ih (step s e) (step_owned s e h)

/-- Every finite schedule from an idle chat keeps the flag owned. -/
theorem every_schedule_owned (events : List Event) : Owned (run idle events) :=
  run_owned idle events idle_owned

/-- With no claimed turn and no pending turn job, the flag is down. -/
theorem quiescent_flag_down (events : List Event)
    (unclaimed : (run idle events).claimed = false) (drained : (run idle events).jobs = []) :
    (run idle events).flag = false := by
  have h := every_schedule_owned events
  cases hf : (run idle events).flag with
  | false => rfl
  | true =>
      rcases h hf with c | j
      · simp [unclaimed] at c
      · exact absurd drained j

/-- The settle never lowers a flag that a claimed turn or another job owns. -/
theorem settle_keeps_owned_flag (s : State) (job : JobId)
    (flag : s.flag = true) (owner : s.claimed = true ∨ s.jobs.erase job ≠ []) :
    (settle s job).flag = true := by
  rcases owner with c | r
  · simp [settle, flag, c]
  · cases hr : s.jobs.erase job with
    | nil => exact absurd hr r
    | cons _ _ => simp [settle, flag, hr]

/-- One pre-claim exit as `ChatTurnJob` sees it, for the conformance fixture. -/
def settledFlag (claimed otherJob : Bool) : Bool :=
  (settle ⟨true, claimed, if otherJob then [0, 1] else [0]⟩ 0).flag

#guard settledFlag false false = false
#guard settledFlag true false = true
#guard settledFlag false true = true

end TurnFlag
end SyrusModel
