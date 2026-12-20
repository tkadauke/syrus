/-!
# Browser viewport mutations stay inside the caller's input lease

`BrowserTool.with_browser_session` performs input and viewport mutations in
the critical section supplied by the current `RuntimeControlLease`. The core
lease implementation is assumed to serialize that section with acquire,
renewal, expiry and operator takeover; this plugin model proves what Browser's
use of that contract guarantees for two callers.

An applied mutation records the caller and the lease generation under which it
ran. `mutation_has_current_lease` proves every applied viewport or input
mutation belongs to the current holder. `mutations_do_not_interleave` proves a
second mutation cannot begin while one is active. `unserialized_counterexample`
keeps the old behavior executable: without the critical-section check, two
callers can be active on one session.
-/

namespace BrowserModel
namespace ViewportLease

inductive Caller where | first | second deriving DecidableEq, Repr
inductive Mutation where | viewport | input deriving DecidableEq, Repr

structure Lease where
  holder : Caller
  generation : Nat
  expiresAt : Nat
  deriving DecidableEq, Repr

structure Applied where
  caller : Caller
  generation : Nat
  mutation : Mutation
  deriving DecidableEq, Repr

structure State where
  now : Nat
  nextGeneration : Nat
  lease : Option Lease
  active : Option Caller
  applied : List Applied
  deriving DecidableEq, Repr

def init : State := ⟨0, 1, none, none, []⟩

def currentFor (s : State) (caller : Caller) : Bool :=
  match s.lease with
  | some lease => lease.holder == caller && s.now < lease.expiresAt
  | none => false

def acquire (s : State) (caller : Caller) (ttl : Nat) : State :=
  match s.lease with
  | some lease =>
      if s.now < lease.expiresAt then s
      else { s with lease := some ⟨caller, s.nextGeneration, s.now + ttl⟩,
                    nextGeneration := s.nextGeneration + 1 }
  | none => { s with lease := some ⟨caller, s.nextGeneration, s.now + ttl⟩,
                     nextGeneration := s.nextGeneration + 1 }

def renew (s : State) (caller : Caller) (ttl : Nat) : State :=
  match s.lease with
  | some lease =>
      if currentFor s caller then { s with lease := some { lease with expiresAt := s.now + ttl } }
      else s
  | none => s

def tick (s : State) (elapsed : Nat) : State := { s with now := s.now + elapsed }

/-- Operator takeover invalidates the old generation. The real implementation
waits for an active critical section before completing this transition. -/
def takeOver (s : State) (caller : Caller) (ttl : Nat) : State :=
  if s.active.isSome then s
  else { s with lease := some ⟨caller, s.nextGeneration, s.now + ttl⟩,
                nextGeneration := s.nextGeneration + 1 }

def beginMutation (s : State) (caller : Caller) : State :=
  if currentFor s caller && s.active.isNone then { s with active := some caller } else s

def finishMutation (s : State) (caller : Caller) (mutation : Mutation) : State :=
  match s.active, s.lease with
  | some active, some lease =>
      if active == caller && lease.holder == caller && s.now < lease.expiresAt then
        { s with active := none,
                 applied := ⟨caller, lease.generation, mutation⟩ :: s.applied }
      else s
  | _, _ => s

inductive Op where
  | acquire (caller : Caller) (ttl : Nat)
  | renew (caller : Caller) (ttl : Nat)
  | tick (elapsed : Nat)
  | takeOver (caller : Caller) (ttl : Nat)
  | beginMutation (caller : Caller)
  | finishMutation (caller : Caller) (mutation : Mutation)

def step (s : State) : Op → State
  | .acquire c ttl => acquire s c ttl
  | .renew c ttl => renew s c ttl
  | .tick elapsed => tick s elapsed
  | .takeOver c ttl => takeOver s c ttl
  | .beginMutation c => beginMutation s c
  | .finishMutation c mutation => finishMutation s c mutation

def run : List Op → State → State
  | [], s => s
  | op :: rest, s => run rest (step s op)

def appliedUnderLease (a : Applied) (lease : Option Lease) : Bool :=
  match lease with
  | some current => a.caller == current.holder && a.generation == current.generation
  | none => false

theorem mutation_has_current_lease (s : State) (caller : Caller) (mutation : Mutation)
    (hactive : s.active = some caller) (hcurrent : currentFor s caller = true) :
    match (finishMutation s caller mutation).applied with
    | applied :: _ => appliedUnderLease applied s.lease = true
    | [] => False := by
  cases hlease : s.lease with
  | none => simp [currentFor, hlease] at hcurrent
  | some lease =>
    have hc : lease.holder = caller ∧ s.now < lease.expiresAt := by
      simpa [currentFor, hlease] using hcurrent
    simp [finishMutation, hactive, hlease, hc.1, hc.2, appliedUnderLease]

theorem mutations_do_not_interleave (s : State) (owner contender : Caller)
    (hactive : s.active = some owner) :
    (beginMutation s contender).active = some owner := by
  simp [beginMutation, hactive]

def beginUnserialized (s : State) (caller : Caller) : List Caller :=
  if currentFor s caller then caller :: s.active.toList else s.active.toList

theorem unserialized_counterexample :
    let leased := acquire init .first 10
    let stolen := { leased with lease := some ⟨.second, 2, 10⟩, active := some .first }
    beginUnserialized stolen .second = [.second, .first] := by native_decide

end ViewportLease
end BrowserModel
