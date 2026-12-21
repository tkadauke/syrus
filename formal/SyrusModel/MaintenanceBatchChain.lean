/-!
# Maintenance tasks: one live batch chain and exactly-once checkpoint windows

`MaintenanceTasks::Actions` serializes pause, resume and cancel on the task
row.  Resume advances a monotonically increasing chain token.  A runner may
claim work only while its token is current; the task stores one durable claim,
including that token and the checkpoint window.  Finishing a batch commits
only the claim that is still stored.  A newer chain waits while an older claim
owner is live, so a pause/resume cannot overlap the in-flight window.

The model exposes those row-lock transactions as atomic steps and permits an
arbitrary list of them in any order.  `safe_for_every_schedule` proves, by
induction rather than bounded enumeration, that every reachable state has at
most one live claim, no checkpoint window is processed twice, and
`completedUnits` is exactly the sum of the processed windows.

Domain limits: a window has a positive unit count; claim-owner liveness is
accurate; `perform_batch` either reaches the guarded commit once or has no
externally visible effect.  In particular, non-transactional side effects from
a process crash after `perform_batch` but before its commit are outside the
claim made here.  Successful/failed unit contents, logs and ETA arithmetic are
abstracted because they do not affect chain or checkpoint ownership; terminal
success and failure transitions themselves remain explicit.  Ruby also keeps
a dead claim when a different owner presents the same chain token, whereas the
model permits that owner to replace it.  This deliberately admits an extra
transition: displacement cannot weaken the proved uniqueness/accounting
invariants, so the model is a conservative over-approximation for this safety
property.
-/

namespace SyrusModel
namespace MaintenanceBatchChain

inductive Status where | paused | running | cancelled | failed | finished deriving DecidableEq, Repr

structure Claim where
  owner : Nat
  token : Nat
  window : Nat
  units : Nat
  deriving DecidableEq, Repr

structure State where
  status : Status
  chainToken : Nat
  nextWindow : Nat
  claim : Option Claim
  /-- Pairs of checkpoint window and units credited for its owned commit. -/
  processed : List (Nat × Nat)
  completedUnits : Nat
  liveOwners : Nat → Bool

inductive Event where
  | pause
  | resume
  | cancel
  | claim (owner token units : Nat)
  | finish (owner token : Nat) (done : Bool)
  | fail (owner token : Nat)
  | ownerStops (owner : Nat)

def setLive (f : Nat → Bool) (owner : Nat) (value : Bool) : Nat → Bool :=
  fun candidate => if candidate = owner then value else f candidate

/-- The one durable claim is the protocol's one live batch-chain head. -/
def liveClaims (s : State) : List Claim :=
  match s.claim with
  | some claim => if s.liveOwners claim.owner then [claim] else []
  | none => []

def windowProcessed (s : State) (window : Nat) : Bool :=
  s.processed.any (fun entry => entry.1 = window)

def commitBatch (s : State) (claim : Claim) (owner : Nat) (done : Bool) : State :=
  { status := if done && s.status = .running then .finished else s.status
    chainToken := s.chainToken
    nextWindow := s.nextWindow + 1
    claim := none
    processed := Prod.mk claim.window claim.units :: s.processed
    completedUnits := s.completedUnits + claim.units
    liveOwners := setLive s.liveOwners owner false }

def failBatch (s : State) (owner token : Nat) : State :=
  { status := if s.status = .running && s.chainToken = token then .failed else s.status
    chainToken := s.chainToken
    nextWindow := s.nextWindow
    claim := none
    processed := s.processed
    completedUnits := s.completedUnits
    liveOwners := setLive s.liveOwners owner false }

def step (s : State) : Event → State
  | .pause => if s.status = .running then { s with status := .paused } else s
  | .resume =>
      if s.status = .paused || s.status = .failed then
        { s with status := .running, chainToken := s.chainToken + 1 }
      else s
  | .cancel =>
      if s.status = .cancelled || s.status = .finished then s else { s with status := .cancelled }
  | .ownerStops owner => { s with liveOwners := setLive s.liveOwners owner false }
  | .claim owner token units =>
      if s.status != .running || token != s.chainToken || units = 0 then s
      else match s.claim with
        | some old =>
            if old.owner = owner && old.token = token then
              { s with liveOwners := setLive s.liveOwners owner true }
            else if s.liveOwners old.owner then s
            else
              { ({ s with claim := some (Claim.mk owner token s.nextWindow units) }) with
                liveOwners := setLive s.liveOwners owner true }
        | none =>
            { ({ s with claim := some (Claim.mk owner token s.nextWindow units) }) with
              liveOwners := setLive s.liveOwners owner true }
  | .finish owner token done =>
      match s.claim with
      | some claim =>
          if claim.owner = owner && claim.token = token && s.liveOwners owner &&
              claim.window = s.nextWindow && !windowProcessed s claim.window then
            commitBatch s claim owner done
          else s
      | none => s
  | .fail owner token =>
      match s.claim with
      | some claim =>
          if claim.owner = owner && claim.token = token then
            failBatch s owner token
          else s
      | none => s

def run : State → List Event → State
  | s, [] => s
  | s, event :: rest => run (step s event) rest

def creditedUnits (s : State) : Nat := (s.processed.map Prod.snd).sum

/-- The processed list contains a window only once, and the unit counter is
    exactly the sum of units credited by successful owned finishes. -/
def Safe (s : State) : Prop :=
  (s.processed.map Prod.fst).Nodup ∧ creditedUnits s = s.completedUnits

theorem at_most_one_live_chain (s : State) : (liveClaims s).length ≤ 1 := by
  cases h : s.claim <;> simp [liveClaims, h]
  split <;> simp

theorem step_preserves_safe (s : State) (event : Event) (h : Safe s) : Safe (step s event) := by
  cases event <;> grind [step, commitBatch, failBatch, Safe, creditedUnits, windowProcessed, List.any_eq_true,
    List.nodup_cons, Nat.add_comm]

theorem run_preserves_safe (s : State) (events : List Event) (h : Safe s) : Safe (run s events) := by
  induction events generalizing s with
  | nil => exact h
  | cons event rest ih => exact ih (step s event) (step_preserves_safe s event h)

def initial : State :=
  { status := .paused, chainToken := 0, nextWindow := 0, claim := none,
    processed := [], completedUnits := 0, liveOwners := fun _ => false }

theorem initial_safe : Safe initial := by simp [Safe, initial, creditedUnits]

/-- The property holds for every finite schedule, with no bound on actors,
    windows, pause/resume cycles, cancellations, failures, or delayed runner
    events. -/
theorem safe_for_every_schedule (events : List Event) : Safe (run initial events) :=
  run_preserves_safe initial events initial_safe

/-! Before durable claims survived chain handoff, resume could let the new
chain claim window zero while the old chain still owned that same window. -/

structure Before where
  token : Nat
  nextWindow : Nat
  owners : List (Nat × Nat)
  processed : List Nat

def beforeResume (s : Before) : Before := { s with token := s.token + 1 }
def beforeClaim (s : Before) (owner token : Nat) : Before :=
  if token = s.token then { s with owners := (owner, s.nextWindow) :: s.owners } else s
def beforeFinish (s : Before) (owner : Nat) : Before :=
  match s.owners.find? (fun entry => entry.1 = owner) with
  | some entry => { s with nextWindow := s.nextWindow + 1, processed := entry.2 :: s.processed }
  | none => s

theorem before_resume_duplicates_window :
    let s0 : Before := ⟨0, 0, [], []⟩
    let s1 := beforeClaim s0 10 0
    let s2 := beforeResume s1
    let s3 := beforeClaim s2 20 1
    let s4 := beforeFinish (beforeFinish s3 10) 20
    s4.processed = [0, 0] := by decide

end MaintenanceBatchChain
end SyrusModel
