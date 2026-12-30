import SyrusModel.BreakGlassEffects
import SyrusModel.BreakGlassFence

/-!
# Break-glass placement and budget checkpoints

The decision starts after Enqueuer validates the request and selects a workflow.
Its validation, artifact writes, audit, manual chain construction, checkpoint
publication, summary, push and GitHub outcome verification are tracked for
drift because they carry the repair kind. They cannot decide worker membership
or the budget at a checkpoint, so their side effects and failures are excluded.

`repair` is the dedicated step registry binding (role and worker class), even
on retry. Other roles, including the execution gate's candidate and fallback,
are equivalent here because none activates this budget. `workflow` is the
template's class requirement. `distributed` is the existing immutable target
decision. Queue subscription, affinity, liveness, platform compatibility,
drain and version checks are assumed satisfied for the candidate under test.
`healthy` means no blocking smoke or observed gap for that step, including
the Ruby policy for missing reports. Only explicit broker membership counts.

Elapsed time is whole seconds since the recorded start (or initialization
when absent), since ceil(deadline - now) <= 0 exactly at expiry. Calls are
persisted plus newly reported tool_call events. We assume a nondecreasing
clock and count. The stop predicate describes one agent process poll. The
failure decision describes preflight and normal provider return, including
a provider timeout. Exceptions bypass return checking. Event delivery, polling
latency, termination, cleanup and external effects are outside these decisions.
-/
namespace SyrusModel.BreakGlass

def needsBroker (distributed repair workflow : Bool) :=
  !distributed && (repair || workflow)

def eligible (required broker healthy : Bool) := (!required || broker) && healthy

def remaining (elapsed calls : Nat) : Bool := elapsed < 900 && calls < 100

def stop (requested : Bool) (elapsed calls : Nat) :=
  !remaining elapsed calls || requested

def failure (timedOut : Bool) (elapsed calls : Nat) : String :=
  if timedOut || elapsed >= 900 then "time"
  else if calls >= 100 then "tool_calls" else "none"

theorem independent_target (repair workflow : Bool) :
    needsBroker true repair workflow = false := by simp [needsBroker]

theorem repair_requires_broker (workflow broker healthy : Bool)
    (h : eligible (needsBroker false true workflow) broker healthy) :
    broker = true ∧ healthy = true := by simpa [needsBroker, eligible] using h

theorem workspace_requires_broker (repair broker healthy : Bool)
    (h : eligible (needsBroker false repair true) broker healthy) :
    broker = true ∧ healthy = true := by simpa [needsBroker, eligible] using h

theorem bounded (elapsed calls : Nat) (requested : Bool)
    (h : stop requested elapsed calls = false) :
    elapsed < 900 ∧ calls < 100 := by
  simp [stop, remaining] at h
  exact h.1

theorem clean_return (elapsed calls : Nat) (timedOut : Bool)
    (h : failure timedOut elapsed calls = "none") :
    timedOut = false ∧ remaining elapsed calls = true := by
  unfold failure at h
  split at h
  · contradiction
  · split at h
    · contradiction
    · simp_all [remaining]

theorem exhaustion_persists (t n dt dn : Nat) (h : remaining t n = false) :
    remaining (t + dt) (n + dn) = false := by
  simp [remaining] at *
  omega

structure Validation where
  legalPairs : Bool
  runningHoldsLocks : Bool
  kernelClean : Bool
  terminalCleanup : Bool
  reviewHead : Bool
  terminalJobIdle : Bool

def Validation.valid (v : Validation) : Bool :=
  v.legalPairs && v.runningHoldsLocks && v.kernelClean && v.terminalCleanup &&
    v.reviewHead && v.terminalJobIdle

inductive Outcome where
  | reconcile
  | held (attempted : List Nat) (complete : Bool)
  deriving DecidableEq

/-- Journal ids arrive in commit order. Remote refusals are recorded and
    keep the Job held even when only part of the undo succeeded. -/
def finish (v : Validation) (success : Bool) (journal failed : List Nat) : Outcome :=
  if success && v.valid then .reconcile else .held journal.reverse failed.isEmpty

theorem revalidated_or_reverted (v : Validation) (success : Bool) (journal failed : List Nat) :
    (finish v success journal failed = .reconcile ∧ success = true ∧ v.valid = true) ∨
    (finish v success journal failed = .held journal.reverse failed.isEmpty ∧
      (success = false ∨ v.valid = false)) := by
  cases success <;> cases h : v.valid <;> simp [finish, h]

/-- An entry's inverse is correct for the state immediately before the write.
    This assumption holds for recorded column projections and successful
    remote inverses. Refusals instead yield an incomplete held outcome. -/
structure Effect (α : Type) where
  write : α → α
  undo : α → α

def journalValid {α : Type} : List (Effect α) → α → Prop
  | [], _ => True
  | e :: es, s => e.undo (e.write s) = s ∧ journalValid es (e.write s)

theorem reverse_replay_restores {α : Type} (journal : List (Effect α)) (initial : α)
    (valid : journalValid journal initial) :
    journal.reverse.foldl (fun s e => e.undo s)
      (journal.foldl (fun s e => e.write s) initial) = initial := by
  induction journal generalizing initial with
  | nil => rfl
  | cons e es ih =>
    simp only [journalValid] at valid
    simp only [List.reverse_cons, List.foldl_append, List.foldl_cons, List.foldl_nil]
    rw [ih _ valid.2, valid.1]

def offer (pending : Bool) (remaining : List Bool) : Bool :=
  !pending && !(remaining.any id)

def mayLaunch (confirmed pending : Bool) (remaining : List Bool) : Bool :=
  confirmed && offer pending remaining

theorem terminal_rung (pending : Bool) (remaining : List Bool) :
    mayLaunch false pending remaining = false ∧
    (mayLaunch true pending remaining = true →
      pending = false ∧ ∀ b ∈ remaining, b = false) := by
  simp [mayLaunch, offer]

end SyrusModel.BreakGlass
