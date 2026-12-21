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
`begin_turn_for!` compare-and-set. Only a successful claimant may start an
agent; finishing removes the agent and queue job before the identity-guarded
slot release. `semaphoreLapses` is deliberately a no-op: the queue semaphore
is an optimization and is not an input to the database claim. Turn ids are
unique message ids, and one model event is one committed database operation;
process crashes, unrecorded processes, and database failures are outside this
protocol. `ChatTurnJob#perform` branches before the claim (missing/deleted or
MCP-bridge chats and lifecycle queue rerouting) cannot start an agent and are
modeled by omitting that job's later events. Every normal return and rescued
failure after a successful claim reaches the same ensure/finalize transition;
the work performed between agent start and finish is irrelevant to exclusion.
Lifecycle synchronization can only serialize more strongly and is omitted.
`execution_schedule_safe` proves for every finite event schedule
that every running agent owns the one recorded slot, hence two distinct turns
can never run agents for the chat at once.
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

structure ExecutionState where
  slot : Option TurnId
  jobs : List TurnId
  admitted : List TurnId
  running : List TurnId
deriving DecidableEq, Repr

def executionDead (s : ExecutionState) (id : TurnId) : Bool :=
  !(id ∈ s.jobs) && !(id ∈ s.running)

/-- The locked body of `begin_turn_for!`, including its liveness guard. -/
def claim (s : ExecutionState) (id : TurnId) : ExecutionState :=
  match s.slot with
  | none => { s with slot := some id, admitted := id :: s.admitted }
  | some current =>
      if executionDead s current then
        { s with slot := some id, admitted := id :: s.admitted }
      else s

/-- `ChatTurnJob` invokes the agent only after its claim returned true. -/
def startAgent (s : ExecutionState) (id : TurnId) : ExecutionState :=
  if id ∈ s.admitted && s.slot == some id then
    { s with running := id :: s.running }
  else s

/-- `ChatTurnJob#finalize_turn!`: invocation has returned, then the owning
identity is released. The filters also model the queue execution becoming
terminal and make duplicate terminal delivery idempotent. -/
def finish (s : ExecutionState) (id : TurnId) : ExecutionState :=
  let cleared := {
    s with
      jobs := without id s.jobs
      admitted := without id s.admitted
      running := without id s.running
  }
  if cleared.slot == some id then { cleared with slot := none } else cleared

inductive ExecutionEvent
  | jobStarts (id : TurnId)
  | claim (id : TurnId)
  | agentStarts (id : TurnId)
  | finishes (id : TurnId)
  | semaphoreLapses
deriving DecidableEq, Repr

def executionStep (s : ExecutionState) : ExecutionEvent → ExecutionState
  | .jobStarts id => { s with jobs := id :: s.jobs }
  | .claim id => claim s id
  | .agentStarts id => startAgent s id
  | .finishes id => finish s id
  | .semaphoreLapses => s

def executionRun : ExecutionState → List ExecutionEvent → ExecutionState
  | s, [] => s
  | s, event :: rest => executionRun (executionStep s event) rest

/-- Every running turn owns the chat's single slot. -/
def ExecutionSafe (s : ExecutionState) : Prop :=
  ∀ id, id ∈ s.running → s.slot = some id

theorem execution_claim_safe (s : ExecutionState) (id : TurnId)
    (safe : ExecutionSafe s) : ExecutionSafe (claim s id) := by
  intro running hrunning
  cases hslot : s.slot with
  | none =>
      have impossible := safe running (by simpa [claim, hslot] using hrunning)
      simp [hslot] at impossible
  | some current =>
      by_cases hdead : executionDead s current = true
      · have old : running ∈ s.running := by simpa [claim, hslot, hdead] using hrunning
        have owns := safe running old
        have same : current = running := by simpa [hslot] using owns
        subst running
        simp [executionDead, old] at hdead
      · simpa [claim, hslot, hdead] using safe running (by
          simpa [claim, hslot, hdead] using hrunning)

theorem execution_start_safe (s : ExecutionState) (id : TurnId)
    (safe : ExecutionSafe s) : ExecutionSafe (startAgent s id) := by
  intro running hrunning
  by_cases accepted : (id ∈ s.admitted && s.slot == some id) = true
  · simp [startAgent, accepted] at hrunning
    have accepted' : id ∈ s.admitted ∧ s.slot = some id := by simpa using accepted
    rcases hrunning with rfl | old
    · simpa [startAgent, accepted] using accepted'.2
    · simpa [startAgent, accepted] using safe running old
  · simpa [startAgent, accepted] using safe running (by
      simpa [startAgent, accepted] using hrunning)

theorem execution_finish_safe (s : ExecutionState) (id : TurnId)
    (safe : ExecutionSafe s) : ExecutionSafe (finish s id) := by
  intro running hrunning
  by_cases clears : s.slot = some id
  · have kept : running ∈ s.running ∧ running ≠ id := by
      simpa [finish, clears, without] using hrunning
    have owns := safe running kept.1
    have same : running = id := by
      apply Option.some.inj
      rw [← owns]
      exact clears
    exact (kept.2 same).elim
  · have kept : running ∈ s.running ∧ running ≠ id := by
      simpa [finish, clears, without] using hrunning
    simpa [finish, clears, without] using safe running kept.1

theorem execution_step_safe (s : ExecutionState) (event : ExecutionEvent)
    (safe : ExecutionSafe s) : ExecutionSafe (executionStep s event) := by
  cases event with
  | jobStarts => exact safe
  | claim id => exact execution_claim_safe s id safe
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

def emptyExecution : ExecutionState := ⟨none, [], [], []⟩

/-- Every schedule from the real protocol's empty starting state is safe. -/
theorem every_execution_schedule_safe (schedule : List ExecutionEvent) :
    ExecutionSafe (executionRun emptyExecution schedule) := by
  exact execution_schedule_safe emptyExecution schedule (by simp [ExecutionSafe, emptyExecution])

/-- At most one distinct turn runs an agent in every reachable state. -/
theorem at_most_one_running (s : ExecutionState) (safe : ExecutionSafe s)
    (a b : TurnId) (ha : a ∈ s.running) (hb : b ∈ s.running) : a = b := by
  have ownsA := safe a ha
  have ownsB := safe b hb
  rw [ownsA] at ownsB
  exact Option.some.inj ownsB

/-- The headline property for every finite execution schedule. -/
theorem every_schedule_at_most_one_running (schedule : List ExecutionEvent)
    (a b : TurnId) (ha : a ∈ (executionRun emptyExecution schedule).running)
    (hb : b ∈ (executionRun emptyExecution schedule).running) : a = b := by
  exact at_most_one_running _ (every_execution_schedule_safe schedule) a b ha hb

end ChatTurns
end SyrusModel
