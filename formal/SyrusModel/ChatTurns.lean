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
deleted chat after taking its row lock.  The model abstracts each queue job and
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
  | .begin turn => beginTurn s turn
  | .end id => endTurn s id
  | .jobStarts id => { s with jobs := id :: s.jobs }
  | .jobEnds id => { s with jobs := without id s.jobs }
  | .agentStarts id => { s with agents := id :: s.agents }
  | .agentEnds id => { s with agents := without id s.agents }
  | .check => staleCheck s

def run : State → List Event → State
  | s, [] => s
  | s, event :: rest => run (step s event) rest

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

def executionDead (s : ExecutionState) (turn : TurnId) : Prop :=
  ¬jobForTurn s turn ∧ ¬runningForTurn s turn

/-- The locked body of `begin_turn_for!`, including its liveness guard. The
`owner` field is ghost state identifying which duplicate delivery acquired the
message-id slot. -/
noncomputable def claim (s : ExecutionState) (execution : Execution) : ExecutionState := by
  classical
  exact match s.slot with
    | none => { s with slot := some execution.turn, owner := some execution, admitted := [execution] }
    | some current =>
        if executionDead s current then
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

theorem active_empty_of_dead (s : ExecutionState) (safe : ExecutionSafe s)
    (current : TurnId) (hslot : s.slot = some current)
    (hdead : executionDead s current) : s.admitted = [] ∧ s.running = [] := by
  constructor
  · cases hadmitted : s.admitted with
    | nil => rfl
    | cons execution rest =>
        have owns := safe.2 execution (Or.inl (by simp [hadmitted]))
        have same : execution.turn = current := by simpa [hslot] using owns.2.1.symm
        exact (hdead.1 ⟨execution, owns.2.2, same⟩).elim
  · cases hrunning : s.running with
    | nil => rfl
    | cons execution rest =>
        have owns := safe.2 execution (Or.inr (by simp [hrunning]))
        have same : execution.turn = current := by simpa [hslot] using owns.2.1.symm
        exact (hdead.2 ⟨execution, by simp [hrunning], same⟩).elim

theorem execution_claim_safe (s : ExecutionState) (execution : Execution)
    (safe : ExecutionSafe s) (job : execution ∈ s.jobs) : ExecutionSafe (claim s execution) := by
  cases hslot : s.slot with
  | none =>
      obtain ⟨hadmitted, hrunning⟩ := active_empty_of_slot_none s safe hslot
      simp [claim, hslot, hrunning, ExecutionSafe, job]
  | some current =>
      by_cases hdead : executionDead s current
      · obtain ⟨hadmitted, hrunning⟩ := active_empty_of_dead s safe current hslot hdead
        simp [claim, hslot, hdead, hrunning, ExecutionSafe, job]
      · simpa [claim, hslot, hdead] using safe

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

end
end ChatTurns
end SyrusModel
