import SyrusModel.LockSafety

namespace SyrusModel.BreakGlass

/-- A block during a repair preserves the reservation for every key. -/
theorem blocked_reservation {nI nU nK : Nat} (w : World nI nU nK)
    (repair : Fin nU) (key : Fin nK) :
    (w.block repair .ordinary).holder key = w.holder key := by
  simp [World.block, World.setState, World.reactivate, World.setIntent]
  split <;> rfl

/-- Membership is sampled at planning and again at execution or retry. -/
def mayAct (active : List Nat) (subjects : List Nat) : Bool :=
  !subjects.any (fun job => active.contains job)

/-- A Run follows its optional Step to the Workflow. A Step or retry
    starts further along that same path. Project the batch onto one subject:
    direct Jobs include the representative, any Run owner and the main
    repair Job receiving a landing slot. Each resolved
    unit contributes its scope and members. Missing links contribute empty
    lists, so standalone Runs retain their direct owner. Duplicates and order
    do not affect membership. Stable database links are assumed. -/
def subjectJobs (direct : List Nat) (units : List (List Nat)) :=
  direct ++ units.flatten

theorem landing_recipient_fenced {active direct : List Nat} {units : List (List Nat)} {recipient : Nat}
    (live : recipient ∈ active) :
    mayAct active (subjectJobs (recipient :: direct) units) = false := by
  simp [mayAct, subjectJobs, live]

theorem member_fenced {active direct members : List Nat} {units : List (List Nat)} {job : Nat}
    (live : job ∈ active) (owns : members ∈ units) (member : job ∈ members) :
    mayAct active (subjectJobs direct units) = false := by
  simp [mayAct, subjectJobs]
  exact fun _ => ⟨members, owns, job, member, live⟩

/-- Acquisition reserves the Job and maintenance keys and every key surrendered by waiting
    units. A running owner prevents the transaction from committing. -/
def keys {n : Nat} (job maintenance : Fin n) (held : List (Fin n)) := job :: maintenance :: held

theorem reserved_world {nI nU nK : Nat} {w : World nI nU nK}
    (safe : w.HoldsOwnLocks) {repair other : Fin nU} {jobKey maintenance key : Fin nK}
    {held : List (Fin nK)} {active subjects : List Nat} {job : Nat}
    (live : job ∈ active) (affected : job ∈ subjects)
    (reserved : ∀ k ∈ keys jobKey maintenance held, w.holder k = some repair)
    (shared : key = jobKey ∨ key = maintenance ∨ key ∈ held)
    (distinct : other ≠ repair) (enforced : (w.unit other).enforced = true)
    (needs : w.needsKey other key = true) :
    mayAct active subjects = false ∧ (w.unit other).state ≠ .running := by
  constructor
  · simp [mayAct]
    exact ⟨job, affected, live⟩
  · exact World.reserved_exclusion safe (reserved key (by simpa [keys] using shared)) distinct enforced needs

/- One projection per affected Job and competing enforced key. The list
   represents key membership (duplicates do not matter). All waiting owners
   are represented by their union. A running owner, another repair or a
   failed unique insert prevents commit. SQL rollback and denied attempts
   stutter. While transferring, the transaction holds the lineage and the
   unique index serializes other contenders. Discovery may happen at any
   point. A retry and an executor share the same locked decision. Executors
   lock the Epic, when present, before the Job, including when an operator
   invokes reconciliation. Workspace, completion, resume and
   loop repairs take the lineage before writing artifacts or descendants.
   Grader cancellation locks queued dispatch targets before the Run. These locks
   refine the single mutation interval without changing its guard. The
   mutation includes the persisted event, but subsequent commit callbacks
   are outside this transaction and are not modelled here. A worker death
   followed by retry scheduling is two inspect/check/release sequences.
   The first release clears the prior decision, so a reservation committed
   between them prevents the second check from succeeding. Mutation
   is the interval between check and release, including skip bookkeeping
   only for unfenced work. Terminal release ends the projection. -/
inductive Phase where
  | idle | transferring | active
  deriving DecidableEq

def observable (p : Phase) : List Nat := if p == .active then [0] else []

def canTake (running repair : Bool) := !(running || repair)

-- phase, reserved keys, competing runner, discovered plan, mutation in progress
inductive Reach {n : Nat} (job maintenance key : Fin n) (held : List (Fin n)) :
    Phase → List (Fin n) → Bool → Bool → Bool → Prop where
  | initial : Reach job maintenance key held .idle [] false false false
  | inspect {p ks r d m} : Reach job maintenance key held p ks r d m →
      Reach job maintenance key held p ks r true m
  | check {p ks r} : Reach job maintenance key held p ks r true false →
      p ≠ .transferring → mayAct (observable p) [0] = true →
      Reach job maintenance key held p ks r true true
  | release {p ks r d} : Reach job maintenance key held p ks r d true →
      Reach job maintenance key held p ks r false false
  | take {r d} : Reach job maintenance key held .idle [] r d false →
      canTake r false = true →
      Reach job maintenance key held .transferring held r d false
  | commit {r d} : Reach job maintenance key held .transferring held r d false →
      Reach job maintenance key held .active (keys job maintenance held) r d false
  | rollback {r d} : Reach job maintenance key held .transferring held r d false →
      Reach job maintenance key held .idle [] r d false
  | start {p ks d m} : Reach job maintenance key held p ks false d m →
      p ≠ .transferring → key ∉ ks →
      Reach job maintenance key held p ks true d m
  | stop {p ks d m} : Reach job maintenance key held p ks true d m →
      Reach job maintenance key held p ks false d m
  | finish {ks r d m} : Reach job maintenance key held .active ks r d m →
      Reach job maintenance key held .idle [] r d m

/-- Every schedule, including inspection before a competing reservation.
    No running competitor or permitted mutation overlaps transfer or repair. -/
theorem exclusive {n : Nat} {job maintenance key : Fin n} {held ks : List (Fin n)}
    {p : Phase} {r d m : Bool}
    (trace : Reach job maintenance key held p ks r d m)
    (shared : key ∈ keys job maintenance held) :
    (p ≠ .idle → r = false ∧ m = false) ∧
    (p = .active → ks = keys job maintenance held) := by
  induction trace with
  | check h unlocked permitted ih =>
    cases ‹Phase› <;> simp_all [mayAct, observable]
  | start h unlocked free ih =>
    cases ‹Phase› <;> simp_all
  | _ => simp_all [canTake]

end SyrusModel.BreakGlass
