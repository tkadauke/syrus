/-!
# Chat turns are live by identity and execute one at a time

This models the identity recorded by `ChatSession#current_turn_message_id`, the
turn-specific lookups in `ChatTurnLiveness`, and the guarded replacement in
`ChatSession#begin_turn_for!`.  A turn's trigger kind does not affect liveness;
it is retained in the state to cover user, wakeup, pending-action, system and
coworker turns uniformly.

The stale-check domain is an in-flight, non-deleted chat whose recorded turn
message is still active.  Ruby conservatively refuses to fail a chat outside
that domain: `turn_in_flight? = false` or a missing/soft-deleted turn message
makes `confirmed_dead_turn` return false.  `begin_turn_for!` also refuses a
deleted chat or an archived message after taking its row lock.  The model abstracts each queue job and
explicitly attributed live agent to its recorded turn id.  Ruby's legacy
fallback that treats an un-attributed process started after the message as
live is outside the domain and is conservative: it can only prevent failure or
replacement.  Timestamps, queue failures, retry budgets, tool calls, process
cleanup, and database transaction isolation are not modeled.

Schedules are arbitrary finite lists of starts, identity-conditional ends,
job/agent arrivals and departures, and stale checks.  `schedule_safe` proves
that no stale check marks the current turn dead while its own job or agent
remains, for every such schedule and every input state satisfying the
invariant.

The execution protocol additionally models `ChatTurnJob#perform` and
`#finalize_turn!`. A queue job becomes live before it attempts the locked
`begin_turn_for!` compare-and-set; a claim event without its preceding live-job
event is therefore an invalid protocol event and a no-op. Only a successful
claimant may start an agent; starting consumes that invocation-local admission,
without rechecking global ownership. Finishing removes the agent and queue job
before the identity-guarded slot release. `semaphoreLapses` is deliberately a
no-op: the queue semaphore is an optimization and is not an input to the
database claim. Turn ids are unique message ids, while unique queue execution
ids distinguish duplicate delivery of one message. One model event is one
committed database operation;
process crashes, unrecorded processes, and database failures are outside this
protocol. `ChatTurnJob#perform` branches before the claim (missing/deleted or
MCP-bridge chats and lifecycle queue rerouting) cannot start an agent and are
modeled by omitting that job's later events. Every normal return and rescued
failure after a successful claim reaches the same ensure/finalize transition;
the work performed between agent start and finish is irrelevant to exclusion.
Lifecycle synchronization can only serialize more strongly and is omitted.
`execution_schedule_safe` proves for every finite event schedule that the
concrete admitted and running execution lists together have length at most one
and their member owns the recorded slot. Thus the claim/liveness protocol and
one-shot local admission prove that no two queue executions, including
duplicate delivery of one message, can run agents for the chat at once.
-/

namespace SyrusModel
namespace ChatTurns

inductive Trigger
  | user | wakeup | pendingAction | system | coworker
deriving DecidableEq, Repr

abbrev TurnId := Nat

structure Turn where
  id : TurnId
  trigger : Trigger
deriving DecidableEq, Repr

structure State where
  current : Option Turn
  jobs : List TurnId
  agents : List TurnId
  failed : List TurnId
  deleted : Bool := false
  throughId : Option TurnId := none
deriving DecidableEq, Repr

def ownJob (s : State) (turn : Turn) : Bool := turn.id ∈ s.jobs
def ownAgent (s : State) (turn : Turn) : Bool := turn.id ∈ s.agents

/-- The Ruby stale-turn decision after the age and in-flight guards: both the
recorded turn's queue job and its attributed live agent must be absent. -/
def dead (s : State) (turn : Turn) : Bool := !ownJob s turn && !ownAgent s turn

/-- A new turn may replace the recorded turn only when that turn is dead. -/
def beginTurn (s : State) (turn : Turn) : State :=
  match s.current with
  | none => { s with current := some turn }
  | some current => if dead s current then { s with current := some turn } else s

/-- Archive and restore are serialized with claims. The restore event supplies
the maximum persisted message id under the lock (none for empty history).
Ids increase and are not reused. The claim abstracts the session busy flag,
not the separate loop scheduler, search index, or workspace. -/
def archive (s : State) : State := { s with deleted := true, current := none }

def restore (s : State) (latest : Option TurnId) : State :=
  if s.deleted then { s with deleted := false, current := none, throughId := latest } else s

def beginUnlessArchived (s : State) (turn : Turn) : State :=
  if s.deleted || s.throughId.any (turn.id ≤ ·) then s else beginTurn s turn

/-- A finishing turn clears the recorded identity only when it still owns it. -/
def endTurn (s : State) (id : TurnId) : State :=
  match s.current with
  | some current => if current.id == id then { s with current := none } else s
  | none => s

/-- The stale checker fails only the identity currently recorded by the chat. -/
def staleCheck (s : State) : State :=
  match s.current with
  | some turn =>
      if dead s turn then { s with current := none, failed := turn.id :: s.failed } else s
  | none => s

inductive Event
  | archive
  | restore (latest : Option TurnId)
  | begin (turn : Turn)
  | end (id : TurnId)
  | jobStarts (id : TurnId)
  | jobEnds (id : TurnId)
  | agentStarts (id : TurnId)
  | agentEnds (id : TurnId)
  | check
deriving DecidableEq, Repr

def without (id : TurnId) (ids : List TurnId) := ids.filter (· != id)

def step (s : State) : Event → State
  | .archive => archive s
  | .restore latest => restore s latest
  | .begin turn => beginUnlessArchived s turn
  | .end id => endTurn s id
  | .jobStarts id => { s with jobs := id :: s.jobs }
  | .jobEnds id => { s with jobs := without id s.jobs }
  | .agentStarts id => { s with agents := id :: s.agents }
  | .agentEnds id => { s with agents := without id s.agents }
  | .check => staleCheck s

def run : State → List Event → State
  | s, [] => s
  | s, event :: rest => run (step s event) rest

theorem restored_chat_rejects_old_turn (s : State) (turn : Turn) (cutoff : TurnId)
    (old : turn.id ≤ cutoff) :
    (run s [.archive, .restore (some cutoff), .begin turn]).current = none := by
  simp [run, step, archive, restore, beginUnlessArchived, Option.any, old]

theorem restored_chat_accepts_fresh_candidate (s : State) (turn : Turn) (cutoff : TurnId)
    (fresh : cutoff < turn.id) :
    (run s [.archive, .restore (some cutoff), .begin turn]).current = some turn := by
  simp [run, step, archive, restore, beginUnlessArchived, Option.any, Nat.not_le.mpr fresh, beginTurn]

theorem repeat_restore_preserves_live_state (s : State) (latest : Option TurnId)
    (live : s.deleted = false) : step s (.restore latest) = s := by
  simp [step, restore, live]

/-- The safety assertion at one stale check. -/
def Safe (s : State) : Prop :=
  ∀ turn, s.current = some turn → (ownJob s turn = true ∨ ownAgent s turn = true) →
    (staleCheck s).failed = s.failed

theorem stale_check_safe (s : State) : Safe s := by
  intro turn current live
  rcases live with job | agent
  · have hdead : dead s turn = false := by simp [dead, job]
    simp [staleCheck, current, hdead]
  · have hdead : dead s turn = false := by simp [dead, agent]
    simp [staleCheck, current, hdead]

/-- Every prefix of every finite schedule has a safe stale-turn decision. -/
theorem schedule_safe (initial : State) (schedule : List Event) : Safe (run initial schedule) := by
  exact stale_check_safe _

theorem end_own_clears (s : State) (turn : Turn) (current : s.current = some turn) :
    (endTurn s turn.id).current = none := by
  simp [endTurn, current]

theorem end_other_preserves (s : State) (turn : Turn) (id : TurnId)
    (current : s.current = some turn) (other : turn.id ≠ id) :
    endTurn s id = s := by
  simp [endTurn, current, other]

/-- Trigger kind is deliberately irrelevant to the decision. -/
theorem trigger_uniform (s : State) (id : TurnId) (a b : Trigger) :
    dead s ⟨id, a⟩ = dead s ⟨id, b⟩ := by rfl

/-! ## Exclusive execution protocol -/

noncomputable section

local instance classicalDecidable (proposition : Prop) : Decidable proposition :=
  Classical.propDecidable proposition

abbrev ExecutionId := Nat

/-- A queue execution has its own identity. Distinct executions may deliver
the same message and therefore share a turn id. -/
structure Execution where
  id : ExecutionId
  turn : TurnId
deriving DecidableEq, Repr

structure ExecutionState where
  slot : Option TurnId
  owner : Option Execution
  jobs : List Execution
  admitted : List Execution
  running : List Execution
deriving DecidableEq, Repr

def jobForTurn (s : ExecutionState) (turn : TurnId) : Prop :=
  ∃ execution ∈ s.jobs, execution.turn = turn

def runningForTurn (s : ExecutionState) (turn : TurnId) : Prop :=
  ∃ execution ∈ s.running, execution.turn = turn

/-- A queue job for `turn` other than `execution`. -/
def otherJobForTurn (s : ExecutionState) (turn : TurnId) (execution : Execution) : Prop :=
  ∃ other ∈ s.jobs, other.turn = turn ∧ other ≠ execution

/-- The liveness guard as `execution` evaluates it: the claimant's own queue
execution is not evidence that the recorded turn is still owned, or a retry of
that turn -- a new execution delivering the same message -- would always see
itself and never claim. Any other execution for the turn, including a
duplicate delivery of the same message, and any running agent still block. -/
def claimableBy (s : ExecutionState) (turn : TurnId) (execution : Execution) : Prop :=
  ¬otherJobForTurn s turn execution ∧ ¬runningForTurn s turn

/-- The locked body of `begin_turn_for!`, including its liveness guard. The
`owner` field is ghost state identifying which duplicate delivery acquired the
message-id slot. -/
noncomputable def claim (s : ExecutionState) (execution : Execution) : ExecutionState := by
  classical
  exact match s.slot with
    | none => { s with slot := some execution.turn, owner := some execution, admitted := [execution] }
    | some current =>
        if claimableBy s current execution then
          { s with slot := some execution.turn, owner := some execution, admitted := [execution] }
        else s

/-- `ChatTurnJob` invokes the agent only after that exact queue execution's
claim returned true. Admission is consumed, so repeated delivery of an
`agentStarts` event cannot start a second agent. -/
def startAgent (s : ExecutionState) (execution : Execution) : ExecutionState :=
  if execution ∈ s.admitted then
    { s with admitted := [], running := execution :: s.running }
  else s

/-- `ChatTurnJob#finalize_turn!`: the exact execution that acquired the slot
releases it after invocation returns. A duplicate execution that did not win
the claim can only make its own queue job terminal. -/
def finish (s : ExecutionState) (execution : Execution) : ExecutionState :=
  let clearedJobs := { s with
    jobs := s.jobs.filter (· != execution)
    admitted := s.admitted.filter (· != execution)
    running := s.running.filter (· != execution)
  }
  if clearedJobs.owner == some execution then
    { clearedJobs with slot := none, owner := none }
  else clearedJobs

inductive ExecutionEvent
  | jobStarts (execution : Execution)
  | claim (execution : Execution)
  | agentStarts (execution : Execution)
  | finishes (execution : Execution)
  | semaphoreLapses
deriving DecidableEq, Repr

def executionStep (s : ExecutionState) : ExecutionEvent → ExecutionState
  | .jobStarts execution => { s with jobs := execution :: s.jobs }
  | .claim execution => if execution ∈ s.jobs then claim s execution else s
  | .agentStarts execution => startAgent s execution
  | .finishes execution => finish s execution
  | .semaphoreLapses => s

def executionRun : ExecutionState → List ExecutionEvent → ExecutionState
  | s, [] => s
  | s, event :: rest => executionRun (executionStep s event) rest

/-- At most one invocation is between successful claim and finish, and every
such invocation owns the slot and still has its queue execution. -/
def ExecutionSafe (s : ExecutionState) : Prop :=
  s.admitted.length + s.running.length ≤ 1 ∧
    ∀ execution, execution ∈ s.admitted ∨ execution ∈ s.running →
      s.owner = some execution ∧ s.slot = some execution.turn ∧ execution ∈ s.jobs

theorem active_empty_of_slot_none (s : ExecutionState) (safe : ExecutionSafe s)
    (hslot : s.slot = none) : s.admitted = [] ∧ s.running = [] := by
  constructor
  · cases hadmitted : s.admitted with
    | nil => rfl
    | cons execution rest =>
        have owns := safe.2 execution (Or.inl (by simp [hadmitted]))
        simp [hslot] at owns
  · cases hrunning : s.running with
    | nil => rfl
    | cons execution rest =>
        have owns := safe.2 execution (Or.inr (by simp [hrunning]))
        simp [hslot] at owns

/-- A successful claim replaces `admitted` outright, so only the running list
must be empty: every running execution owns the slot's turn, which the guard
rules out. -/
theorem running_empty_of_claimable (s : ExecutionState) (safe : ExecutionSafe s)
    (current : TurnId) (claimant : Execution) (hslot : s.slot = some current)
    (hclaimable : claimableBy s current claimant) : s.running = [] := by
  cases hrunning : s.running with
  | nil => rfl
  | cons execution rest =>
      have owns := safe.2 execution (Or.inr (by simp [hrunning]))
      have same : execution.turn = current := by simpa [hslot] using owns.2.1.symm
      exact (hclaimable.2 ⟨execution, by simp [hrunning], same⟩).elim

theorem execution_claim_safe (s : ExecutionState) (execution : Execution)
    (safe : ExecutionSafe s) (job : execution ∈ s.jobs) : ExecutionSafe (claim s execution) := by
  cases hslot : s.slot with
  | none =>
      obtain ⟨hadmitted, hrunning⟩ := active_empty_of_slot_none s safe hslot
      simp [claim, hslot, hrunning, ExecutionSafe, job]
  | some current =>
      by_cases hclaimable : claimableBy s current execution
      · have hrunning := running_empty_of_claimable s safe current execution hslot hclaimable
        simp [claim, hslot, hclaimable, hrunning, ExecutionSafe, job]
      · simpa [claim, hslot, hclaimable] using safe

theorem execution_start_safe (s : ExecutionState) (execution : Execution)
    (safe : ExecutionSafe s) : ExecutionSafe (startAgent s execution) := by
  by_cases admitted : execution ∈ s.admitted
  · have owns := safe.2 execution (Or.inl admitted)
    have admittedPositive : 0 < s.admitted.length := List.length_pos_of_mem admitted
    have bound := safe.1
    have runningEmpty : s.running = [] := by
      apply List.eq_nil_of_length_eq_zero
      omega
    simp [startAgent, admitted, runningEmpty, ExecutionSafe, owns]
  · simpa [startAgent, admitted] using safe

theorem execution_finish_safe (s : ExecutionState) (execution : Execution)
    (safe : ExecutionSafe s) : ExecutionSafe (finish s execution) := by
  by_cases clears : s.owner = some execution
  · have onlyExecution : ∀ active,
        active ∈ s.admitted ∨ active ∈ s.running → active = execution := by
      intro active member
      have owns := safe.2 active member
      simpa [clears] using owns.1.symm
    have admittedCleared : s.admitted.filter (· != execution) = [] := by
      simp only [List.filter_eq_nil_iff]
      intro active member
      simp [onlyExecution active (Or.inl member)]
    have runningCleared : s.running.filter (· != execution) = [] := by
      simp only [List.filter_eq_nil_iff]
      intro active member
      simp [onlyExecution active (Or.inr member)]
    simp [finish, clears, admittedCleared, runningCleared, ExecutionSafe]
  · constructor
    · have ownerFalse : (s.owner == some execution) = false := by simp [clears]
      simp only [finish, ownerFalse, Bool.false_eq_true, ↓reduceIte]
      have admittedBound := List.length_filter_le (fun active => active != execution) s.admitted
      have runningBound := List.length_filter_le (fun active => active != execution) s.running
      have bound := safe.1
      omega
    · intro active member
      have oldMember : active ∈ s.admitted ∨ active ∈ s.running := by
        have ownerFalse : (s.owner == some execution) = false := by simp [clears]
        simp [finish, ownerFalse] at member
        exact member.elim (fun left => Or.inl left.1) (fun right => Or.inr right.1)
      have owns := safe.2 active oldMember
      have different : active ≠ execution := by
        intro same
        subst active
        exact clears owns.1
      simpa [finish, clears, different] using owns

theorem execution_step_safe (s : ExecutionState) (event : ExecutionEvent)
    (safe : ExecutionSafe s) : ExecutionSafe (executionStep s event) := by
  cases event with
  | jobStarts execution =>
      constructor
      · exact safe.1
      · intro active member
        have owns := safe.2 active member
        exact ⟨owns.1, owns.2.1, by simp [executionStep, owns.2.2]⟩
  | claim execution =>
      by_cases job : execution ∈ s.jobs
      · simpa [executionStep, job] using execution_claim_safe s execution safe job
      · simpa [executionStep, job] using safe
  | agentStarts id => exact execution_start_safe s id safe
  | finishes id => exact execution_finish_safe s id safe
  | semaphoreLapses => exact safe

/-- For every interleaving, including any number of lapsed queue semaphores,
all running agents belong to the one recorded turn. -/
theorem execution_schedule_safe (initial : ExecutionState)
    (schedule : List ExecutionEvent) (safe : ExecutionSafe initial) :
    ExecutionSafe (executionRun initial schedule) := by
  induction schedule generalizing initial with
  | nil => exact safe
  | cons event rest ih =>
      exact ih (executionStep initial event) (execution_step_safe initial event safe)

def emptyExecution : ExecutionState := ⟨none, none, [], [], []⟩

/-- Every schedule from the real protocol's empty starting state is safe. -/
theorem every_execution_schedule_safe (schedule : List ExecutionEvent) :
    ExecutionSafe (executionRun emptyExecution schedule) := by
  exact execution_schedule_safe emptyExecution schedule (by simp [ExecutionSafe, emptyExecution])

/-- The proved protocol invariant bounds the concrete running-execution list. -/
theorem at_most_one_running (s : ExecutionState) (safe : ExecutionSafe s) :
    s.running.length ≤ 1 := by
  have bound := safe.1
  omega

/-- The headline property for every finite execution schedule. -/
theorem every_schedule_at_most_one_running (schedule : List ExecutionEvent)
    : (executionRun emptyExecution schedule).running.length ≤ 1 := by
  exact at_most_one_running _ (every_execution_schedule_safe schedule)

/-! ## Queued-message delivery protocol -/

/-- One promotion holds the chat lock for one batch. A continuation is
another promotion, interleaved with other writers after commit. `quiet` is an
arbitrary set of ids whose live mention decision is false when delivered.
Unique ids are delivered once, so this also represents decisions made after
membership changes. The histories are ghost state. We consider ready user
rows only. Stops, plugin holds, unavailable checkouts and busy agents defer
delivery, and loop cleanup, system batches, storage and job failures are
outside this protocol. -/
structure QueueState where
  busy : Bool
  accepted : List Nat
  pending : List Nat
  delivered : List Nat
  started : List Nat
  quiet : List Nat
  resume : Bool
deriving DecidableEq, Repr

/-- Exhausting the budget on quiet messages schedules a fresh promotion
exactly when more ready rows remain. -/
def drainReady (s : QueueState) : Nat → List Nat → QueueState
  | _, [] => { s with pending := [], resume := false }
  | 0, message :: rest => { s with pending := message :: rest, resume := true }
  | fuel + 1, message :: rest =>
    let next := { s with delivered := s.delivered ++ [message] }
    if message ∈ s.quiet then drainReady next fuel rest
    else { next with busy := true, pending := rest, started := s.started ++ [message], resume := false }

def promoteHead (s : QueueState) : QueueState :=
  if s.busy then s else drainReady s 20 s.pending

/-- Persistence precedes a separate promotion call. Replayed ids are ignored. -/
def enqueueQueued (s : QueueState) (message : Nat) : QueueState :=
  if message ∈ s.accepted then s else
    { s with
      accepted := s.accepted ++ [message]
      pending := s.pending ++ [message] }

/-- Release precedes the finisher’s separate promotion call. -/
def finishQueued (s : QueueState) : QueueState :=
  { s with busy := false }

inductive QueueEvent
  | enqueue (message : Nat)
  | finish
  | promote
deriving DecidableEq, Repr

def queueStep (s : QueueState) : QueueEvent → QueueState
  | .enqueue message => enqueueQueued s message
  | .finish => finishQueued s
  | .promote => promoteHead s

def queueRun : QueueState → List QueueEvent → QueueState
  | s, [] => s
  | s, event :: rest => queueRun (queueStep s event) rest

/-- FIFO delivery, exact correspondence between addressed rows and turns. -/
def QueueOrdered (s : QueueState) : Prop :=
  s.accepted.Nodup ∧ s.delivered ++ s.pending = s.accepted ∧
    s.started = s.delivered.filter (fun id => id ∉ s.quiet)

def QueueSafe (s : QueueState) : Prop :=
  QueueOrdered s ∧ (s.busy = false → s.pending = [] ∨ s.resume = true)

theorem drain_ready_safe (fuel : Nat) (rows : List Nat) (s : QueueState) (nodup : s.accepted.Nodup)
    (order : s.delivered ++ rows = s.accepted)
    (starts : s.started = s.delivered.filter (fun id => id ∉ s.quiet)) :
    QueueSafe (drainReady s fuel rows) := by
  induction rows generalizing s fuel with
  | nil => simp only [drainReady]; exact ⟨⟨nodup, order, starts⟩, fun _ => Or.inl rfl⟩
  | cons message rest ih =>
    cases fuel with
    | zero => exact ⟨⟨nodup, order, starts⟩, fun _ => Or.inr rfl⟩
    | succ fuel =>
      by_cases quiet : message ∈ s.quiet
      · simp only [drainReady, quiet, ↓reduceIte]
        apply ih
        · exact nodup
        · simpa using order
        · simp [quiet, starts]
      · simp only [drainReady, quiet, ↓reduceIte]
        refine ⟨⟨nodup, ?_, ?_⟩, by simp⟩
        · simpa using order
        · simp [quiet, starts]

/-- A continuation always makes progress on ready rows if still idle. -/
theorem idle_batch_progress (s : QueueState) (idle : s.busy = false)
    (pending : s.pending ≠ []) :
    (promoteHead s).delivered.length > s.delivered.length := by
  have grows (fuel : Nat) (rows : List Nat) (state : QueueState) :
      state.delivered.length ≤ (drainReady state fuel rows).delivered.length := by
    induction rows generalizing state fuel with
    | nil => simp [drainReady]
    | cons head tail ih =>
      cases fuel with
      | zero => simp [drainReady]
      | succ fuel =>
        simp only [drainReady]
        split
        · exact Nat.le_trans (by simp) (ih fuel { state with delivered := state.delivered ++ [head] })
        · simp
  cases h : s.pending with
  | nil => contradiction
  | cons head tail =>
    simp only [promoteHead, idle, h, Bool.false_eq_true, ↓reduceIte, drainReady]
    split
    · have step := grows 19 tail { s with delivered := s.delivered ++ [head] }
      simp only [idle, h, List.length_append, List.length_singleton] at step
      exact step
    · simp

theorem promote_head_safe (s : QueueState) (nodup : s.accepted.Nodup)
    (order : s.delivered ++ s.pending = s.accepted)
    (starts : s.started = s.delivered.filter (fun id => id ∉ s.quiet)) :
    QueueSafe (promoteHead s) := by
  unfold promoteHead
  split
  · exact ⟨⟨nodup, order, starts⟩, by simp_all⟩
  · exact drain_ready_safe _ _ _ nodup order starts

theorem enqueue_queued_safe (s : QueueState) (message : Nat) (safe : QueueOrdered s) :
    QueueOrdered (enqueueQueued s message) := by
  by_cases old : message ∈ s.accepted
  · simpa [enqueueQueued, old] using safe
  · simp only [enqueueQueued, old, ↓reduceIte]
    rcases safe with ⟨nodup, order, starts⟩
    refine ⟨?_, ?_, starts⟩
    · simp [List.nodup_append, nodup]
      intro a member equal
      apply old
      simpa [equal] using member
    · rw [← order]
      simp [List.append_assoc]

theorem locked_promotion_safe (s : QueueState) (safe : QueueOrdered s) :
    QueueSafe (promoteHead s) :=
  promote_head_safe s safe.1 safe.2.1 safe.2.2

theorem queue_step_safe (s : QueueState) (event : QueueEvent) (safe : QueueOrdered s) :
    QueueOrdered (queueStep s event) := by
  cases event with
  | enqueue message => exact enqueue_queued_safe s message safe
  | finish => exact safe
  | promote => exact (locked_promotion_safe s safe).1

def emptyQueue (quiet : List Nat) : QueueState := ⟨false, [], [], [], [], quiet, false⟩

/-- Inserts, releases and locked promotions can interleave in any order.
A row may be pending at idle between insertion or release and promotion. -/
theorem every_queue_prefix_ordered (quiet : List Nat) (schedule : List QueueEvent) :
    QueueOrdered (queueRun (emptyQueue quiet) schedule) := by
  have general : ∀ initial, QueueOrdered initial → QueueOrdered (queueRun initial schedule) := by
    induction schedule with
    | nil => intro initial safe; exact safe
    | cons event rest ih =>
        intro initial safe
        exact ih (queueStep initial event) (queue_step_safe initial event safe)
  exact general (emptyQueue quiet) (by simp [emptyQueue, QueueOrdered])

/-- Every completed schedule ends in a promoter call because both enqueue
and finish invoke it after their mutation. Whatever the preceding steps,
idle pending work has a scheduled continuation. -/
theorem every_queue_schedule_safe (quiet : List Nat) (schedule : List QueueEvent) :
    QueueSafe (promoteHead (queueRun (emptyQueue quiet) schedule)) :=
  locked_promotion_safe _ (every_queue_prefix_ordered quiet schedule)

/-! ## Wakeup delivery protocol -/

inductive WakeupStatus
  | pending | fired | cancelled
deriving DecidableEq, Repr

/-- `queued` abstracts any scheduled or ready `ChatWakeupFireJob`. The sweep
does not need to know whether the original job was lost because duplicate fire
jobs serialize on the wakeup row and observe the same terminal state. -/
structure WakeupState where
  status : WakeupStatus
  due : Bool
  queued : Bool
  available : Bool
  deleted : Bool
  deliverySucceeds : Bool
deriving DecidableEq, Repr

def sweepWakeup (s : WakeupState) : WakeupState :=
  if s.status == .pending && s.due then { s with queued := true } else s

def fireWakeup (s : WakeupState) : WakeupState :=
  if s.status != .pending || !s.queued then s
  else if s.deleted then { s with status := .cancelled, queued := false }
  else if !s.available then { s with queued := true }
  else if s.deliverySucceeds then { s with status := .fired, queued := false }
  else { s with status := .cancelled, queued := false }

inductive WakeupEvent
  | originalSchedules | schedulerJobLost | sweep | cancel | chatAvailable | fire | tick
deriving DecidableEq, Repr

def wakeupStep (s : WakeupState) : WakeupEvent → WakeupState
  | .originalSchedules => if s.status == .pending then { s with queued := true } else s
  | .schedulerJobLost => { s with queued := false }
  | .sweep => sweepWakeup s
  | .cancel => if s.status == .pending then { s with status := .cancelled, queued := false } else s
  | .chatAvailable => { s with available := true }
  | .fire => fireWakeup s
  | .tick => s

def wakeupRun : WakeupState → List WakeupEvent → WakeupState
  | s, [] => s
  | s, event :: rest => wakeupRun (wakeupStep s event) rest

theorem wakeupRun_append (s : WakeupState) (first second : List WakeupEvent) :
    wakeupRun s (first ++ second) = wakeupRun (wakeupRun s first) second := by
  induction first generalizing s with
  | nil => rfl
  | cons event rest ih => simp [wakeupRun, ih]

def WakeupTerminal (s : WakeupState) : Prop :=
  s.status = .fired ∨ s.status = .cancelled

/-- Counterexample for the unfixed protocol: after the only scheduler job is
lost, arbitrarily many ordinary ticks leave the wakeup pending. -/
theorem before_sweep_lost_job_stays_pending (ticks : Nat) :
    let initial : WakeupState := ⟨.pending, true, true, true, false, true⟩
    (wakeupRun initial (.schedulerJobLost :: List.replicate ticks .tick)).status = .pending := by
  induction ticks with
  | zero => rfl
  | succ n ih => simpa [List.replicate_succ, wakeupRun, wakeupStep] using ih

def NoJobLoss (schedule : List WakeupEvent) : Prop :=
  ∀ event ∈ schedule, event ≠ .schedulerJobLost

def QueuedOrTerminal (s : WakeupState) : Prop :=
  WakeupTerminal s ∨ (s.status = .pending ∧ s.queued = true)

/-- A fair finite recovery schedule may contain arbitrary events before and
after the useful events, and arbitrary non-loss events between them. Fairness
requires a sweep after the last lost job, a subsequent fire-job execution, and
that the chat is available by then (unless it is deleted). This is the finite
witness supplied by the corresponding fairness assumptions on an infinite
execution. -/
def FairRecovery (initial : WakeupState) (schedule : List WakeupEvent) : Prop :=
  ∃ beforeSweep beforeFire afterFire,
    schedule = beforeSweep ++ [.sweep] ++ beforeFire ++ [.fire] ++ afterFire ∧
    NoJobLoss beforeFire ∧
    let ready := wakeupRun initial (beforeSweep ++ [.sweep] ++ beforeFire)
    ready.available = true ∨ ready.deleted = true

theorem wakeup_terminal_step (s : WakeupState) (event : WakeupEvent)
    (terminal : WakeupTerminal s) : WakeupTerminal (wakeupStep s event) := by
  rcases terminal with fired | cancelled <;>
    cases event <;>
    simp_all [WakeupTerminal, wakeupStep, sweepWakeup, fireWakeup]

theorem wakeup_terminal_run (s : WakeupState) (schedule : List WakeupEvent)
    (terminal : WakeupTerminal s) : WakeupTerminal (wakeupRun s schedule) := by
  induction schedule generalizing s with
  | nil => exact terminal
  | cons event rest ih =>
      exact ih (wakeupStep s event) (wakeup_terminal_step s event terminal)

theorem due_preserved (s : WakeupState) (schedule : List WakeupEvent) :
    (wakeupRun s schedule).due = s.due := by
  induction schedule generalizing s with
  | nil => rfl
  | cons event rest ih =>
      rw [wakeupRun]
      rw [ih]
      cases event <;> simp [wakeupStep, sweepWakeup, fireWakeup] <;>
        repeat' first | split | simp_all

theorem queued_or_terminal_step_without_loss (s : WakeupState) (event : WakeupEvent)
    (ready : QueuedOrTerminal s) (notLost : event ≠ .schedulerJobLost) :
    QueuedOrTerminal (wakeupStep s event) := by
  rcases ready with terminal | ⟨pending, queued⟩
  · exact Or.inl (wakeup_terminal_step s event terminal)
  · cases event <;>
      simp_all [QueuedOrTerminal, WakeupTerminal, wakeupStep, sweepWakeup, fireWakeup] <;>
      repeat' first | split | simp_all

theorem queued_or_terminal_run_without_loss (s : WakeupState)
    (schedule : List WakeupEvent) (ready : QueuedOrTerminal s)
    (noLoss : NoJobLoss schedule) : QueuedOrTerminal (wakeupRun s schedule) := by
  induction schedule generalizing s with
  | nil => exact ready
  | cons event rest ih =>
      apply ih (wakeupStep s event)
      · exact queued_or_terminal_step_without_loss s event ready
          (noLoss event (by simp))
      · intro later member
        exact noLoss later (by simp [member])

theorem fire_ready_deliverable_terminal (s : WakeupState)
    (ready : QueuedOrTerminal s) (deliverable : s.available = true ∨ s.deleted = true) :
    WakeupTerminal (wakeupStep s .fire) := by
  rcases ready with terminal | ⟨pending, queued⟩
  · exact wakeup_terminal_step s .fire terminal
  · rcases deliverable with available | deleted
    · by_cases deleted : s.deleted = true
      · simp [wakeupStep, fireWakeup, pending, queued, available, deleted, WakeupTerminal]
      · by_cases succeeds : s.deliverySucceeds = true
        · simp [wakeupStep, fireWakeup, pending, queued, available, deleted, succeeds,
            WakeupTerminal]
        · simp [wakeupStep, fireWakeup, pending, queued, available, deleted, succeeds,
            WakeupTerminal]
    · simp [wakeupStep, fireWakeup, pending, queued, deleted, WakeupTerminal]

/-- Every fair recovery schedule, not merely one selected trace, terminalizes
a pending due wakeup. Events may interleave anywhere; the only excluded window
is another scheduler-job loss after the fairness-provided sweep and before the
fairness-provided fire execution. Cancellation or an earlier successful fire
also satisfies the property and terminal states remain terminal thereafter. -/
theorem every_fair_wakeup_schedule_eventually_terminal (initial : WakeupState)
    (schedule : List WakeupEvent) (_pending : initial.status = .pending)
    (due : initial.due = true) (fair : FairRecovery initial schedule) :
    WakeupTerminal (wakeupRun initial schedule) := by
  rcases fair with ⟨beforeSweep, beforeFire, afterFire, shape, noLoss, deliverable⟩
  subst schedule
  rw [wakeupRun_append]
  let before := wakeupRun initial beforeSweep
  have beforeDue : before.due = true := by simpa [before] using (due_preserved initial beforeSweep).trans due
  have afterSweepReady : QueuedOrTerminal (wakeupStep before .sweep) := by
    cases status : before.status with
    | pending =>
        exact Or.inr ⟨by simp [wakeupStep, sweepWakeup, status, beforeDue],
          by simp [wakeupStep, sweepWakeup, status, beforeDue]⟩
    | fired =>
        exact Or.inl (wakeup_terminal_step before .sweep (by simp [WakeupTerminal, status]))
    | cancelled =>
        exact Or.inl (wakeup_terminal_step before .sweep (by simp [WakeupTerminal, status]))
  have beforeFireReady := queued_or_terminal_run_without_loss
    (wakeupStep before .sweep) beforeFire afterSweepReady noLoss
  have beforeFireDeliverable :
      (wakeupRun (wakeupStep before .sweep) beforeFire).available = true ∨
        (wakeupRun (wakeupStep before .sweep) beforeFire).deleted = true := by
    simpa [before, wakeupRun_append, wakeupRun] using deliverable
  have fired := fire_ready_deliverable_terminal
    (wakeupRun (wakeupStep before .sweep) beforeFire) beforeFireReady beforeFireDeliverable
  simpa [before, wakeupRun, wakeupRun_append] using
    wakeup_terminal_run
      (wakeupStep (wakeupRun (wakeupStep before .sweep) beforeFire) .fire) afterFire fired

end
/-- Progress for a crash retry: the slot still records the crashed turn, and
a new queue execution delivering the same message is its only job with no
agent running. Its claim succeeds. -/
theorem retry_claims_crashed_turn (retry : Execution) :
    (executionStep ⟨some retry.turn, none, [retry], [], []⟩ (.claim retry)).admitted = [retry] := by
  simp [executionStep, claim, claimableBy, otherJobForTurn, runningForTurn]

/-- A duplicate delivery of the same message still cannot claim while the
other execution's queue job is live. -/
theorem duplicate_delivery_cannot_claim (first second : Execution)
    (sameTurn : first.turn = second.turn) (distinct : first ≠ second) :
    (executionStep ⟨some second.turn, none, [first, second], [], []⟩ (.claim second)).admitted = [] := by
  simp [executionStep, claim, claimableBy, otherJobForTurn, runningForTurn, sameTurn, distinct]

end ChatTurns
end SyrusModel
