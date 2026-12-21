/-!
# A chat turn is dead only after its own job and agent are gone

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

end ChatTurns
end SyrusModel
