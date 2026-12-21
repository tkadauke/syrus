namespace SyrusModel
namespace BuildPublication

/-!
`RuntimeImages::Builds::Runner#call` first moves its attempt from building to
verifying and then asks `Orchestrator#succeed` to publish and finish it. Lease
heartbeats and the reaper may run between any two runner actions. The fixed
`succeed` first commits a durable publication fence, then performs the external
registry write and settles ordinary success or failure. The
`DurablePublicationFence` model below covers worker loss and recovery between
those operations; this lifecycle model covers the remaining runner actions.

The domain has one request and two arbitrary attempt identities. That is
enough for the unbounded real attempt set: a violation either names one reaped
publisher or a pair of distinct publishers and projects onto these identities;
the transitions do not inspect attempt numbers. Schedules have
arbitrary length and contain arbitrary expiry, heartbeat, verification, reap,
retry, and success actions. Builder work, candidate verification internals,
cancellation before publication, provider failure before returning an image,
and the hard runtime deadline are abstracted: they cannot publish, while
deadline reaping has the same transition as lease reaping. Post-publication
verification failure is explicit and terminal. Worker death and late provider
completion are represented separately by `DurablePublicationFence`.
-/

inductive Phase
  | unused | building | verifying | reaped | failed | succeeded
  deriving DecidableEq, Repr

structure State where
  attempts : Fin 2 → Phase
  expired : Fin 2 → Bool
  requestTerminal : Bool
  published : Fin 2 → Bool

inductive Action
  | beginVerifying (attempt : Fin 2)
  | heartbeat (attempt : Fin 2)
  | expire (attempt : Fin 2)
  | reapExpired (attempt : Fin 2)
  | startRetry (attempt : Fin 2)
  | succeedAndPublish (attempt : Fin 2)
  | publishThenFail (attempt : Fin 2)
  deriving Repr

def initial : State where
  attempts := fun i => if i = 0 then .building else .unused
  expired := fun _ => false
  requestTerminal := false
  published := fun _ => false

def active : Phase → Bool
  | .building | .verifying => true
  | _ => false

def queued (s : State) : Bool :=
  !s.requestTerminal && (List.ofFn s.attempts).all (fun phase => !active phase)

def setFn {α : Type} [DecidableEq (Fin 2)] (f : Fin 2 → α) (i : Fin 2) (value : α) : Fin 2 → α :=
  fun j => if j = i then value else f j

theorem fin2_cases (i : Fin 2) : i = 0 ∨ i = 1 := by
  exact Fin.cases (Or.inl rfl) (fun j => Fin.cases (Or.inr rfl) (fun k => Fin.elim0 k) j) i

def step (s : State) : Action → State
  | .beginVerifying i =>
      if s.attempts i = .building && !s.requestTerminal then
        { s with attempts := setFn s.attempts i .verifying,
                 expired := setFn s.expired i false }
      else s
  | .heartbeat i =>
      if active (s.attempts i) then
        { s with expired := setFn s.expired i false }
      else s
  | .expire i =>
      if active (s.attempts i) then
        { s with expired := setFn s.expired i true }
      else s
  | .reapExpired i =>
      if active (s.attempts i) && s.expired i then
        { s with attempts := setFn s.attempts i .reaped }
      else s
  | .startRetry i =>
      if queued s && s.attempts i = .unused then
        { s with attempts := setFn s.attempts i .building,
                 expired := setFn s.expired i false }
      else s
  | .succeedAndPublish i =>
      if s.attempts i = .verifying && !s.requestTerminal then
        { s with attempts := setFn s.attempts i .succeeded,
                 requestTerminal := true,
                 published := setFn s.published i true }
      else s
  | .publishThenFail i =>
      if s.attempts i = .verifying && !s.requestTerminal then
        { s with attempts := setFn s.attempts i .failed,
                 requestTerminal := true,
                 published := setFn s.published i true }
      else s

def run : State → List Action → State
  | s, [] => s
  | s, action :: rest => run (step s action) rest

def Safe (s : State) : Prop :=
  (∀ i, s.attempts i = .reaped → s.published i = false) ∧
  (∀ i j, s.published i = true → s.published j = true → i = j) ∧
  (s.requestTerminal = false → ∀ i, s.published i = false) ∧
  (∀ i, active (s.attempts i) = true → s.published i = false)

theorem initial_safe : Safe initial := by
  simp [Safe, initial]

theorem step_safe (s : State) (action : Action) (h : Safe s) : Safe (step s action) := by
  rcases h with ⟨hreaped, hone, hnone, hactive⟩
  cases action with
  | beginVerifying i =>
      simp only [step]
      split <;> simp_all [Safe, setFn]
  | heartbeat i =>
      simp only [step]
      split <;> simp_all [Safe]
  | expire i =>
      simp only [step]
      split <;> simp_all [Safe]
  | reapExpired i =>
      simp only [step]
      split
      · rcases fin2_cases i with hi | hi <;> simp_all [Safe, setFn, active]
      · simp_all [Safe]
  | startRetry i =>
      simp only [step]
      split
      · rcases fin2_cases i with hi | hi <;> simp_all [Safe, setFn, queued]
      · simp_all [Safe]
  | succeedAndPublish i =>
      simp only [step]
      split
      · rcases fin2_cases i with hi | hi <;> simp_all [Safe, setFn, active]
      · simp_all [Safe]
  | publishThenFail i =>
      simp only [step]
      split
      · rcases fin2_cases i with hi | hi <;> simp_all [Safe, setFn, active]
      · simp_all [Safe]

/-- For every finite interleaving in the model's domain, no reaped attempt
publishes and at most one attempt publishes for the request. -/
theorem every_schedule_safe (schedule : List Action) : Safe (run initial schedule) := by
  have run_safe (s : State) (actions : List Action) (h : Safe s) : Safe (run s actions) := by
    induction actions generalizing s with
    | nil => exact h
    | cons action rest ih =>
        exact ih (step s action) (step_safe s action h)
  exact run_safe initial schedule initial_safe

/-- The fixed five-action trace used below reaches the pre-fix publication
window: a reaper retires attempt zero and a retry starts verification. -/
def beforeSchedule : List Action :=
  [ .beginVerifying 0, .expire 0, .reapExpired 0,
    .startRetry 1, .beginVerifying 1 ]

def oldPublish (s : State) (i : Fin 2) : State :=
  { s with published := setFn s.published i true }

/-- Native evaluation of the fixed five-action trace shows that the old,
unlocked publications could let the reaped attempt and its retry both publish. -/
theorem before_reaped_attempt_and_retry_both_publish :
    let before := run initial beforeSchedule
    let after := oldPublish (oldPublish before 0) 1
    after.attempts 0 = .reaped ∧ after.published 0 = true ∧ after.published 1 = true := by
  native_decide

end BuildPublication

namespace DurablePublicationFence

/-!
The external registry cannot participate in the database transaction. The
Ruby code therefore commits one attempt identity as the request's publication
owner before calling the provider. That owner is never cleared: normal
completion makes the request terminal, and recovery of an expired owner also
makes it terminal instead of creating a retry. The worker holds the request
lock during the provider call, so recovery ordered before that call prevents
publication, while recovery ordered after it observes the durable owner.
-/

structure State where
  owner : Option (Fin 2)
  terminal : Bool
  published : Fin 2 → Bool
  reaped : Fin 2 → Bool

inductive Action
  | fence (attempt : Fin 2)
  | publish (attempt : Fin 2)
  | reap (attempt : Fin 2)
  deriving Repr

def initial : State where
  owner := none
  terminal := false
  published := fun _ => false
  reaped := fun _ => false

def step (s : State) : Action → State
  | .fence i =>
      if !s.terminal && s.owner = none && !s.reaped i then
        { s with owner := some i }
      else s
  | .publish i =>
      if !s.terminal && s.owner = some i then
        { s with published := BuildPublication.setFn s.published i true }
      else s
  | .reap i =>
      if s.owner = some i then
        { s with terminal := true }
      else
        { s with reaped := BuildPublication.setFn s.reaped i true }

def run : State → List Action → State
  | s, [] => s
  | s, action :: rest => run (step s action) rest

def Safe (s : State) : Prop :=
  (∀ i, s.reaped i = true → s.published i = false) ∧
  (∀ i j, s.published i = true → s.published j = true → i = j) ∧
  (∀ i, s.published i = true → s.owner = some i) ∧
  (∀ i, s.owner = some i → s.reaped i = false)

theorem initial_safe : Safe initial := by
  simp [Safe, initial]

theorem step_safe (s : State) (action : Action) (h : Safe s) : Safe (step s action) := by
  rcases h with ⟨hreaped, hone, howner, hnotreaped⟩
  cases action with
  | fence i =>
      simp only [step]
      split <;> simp_all [Safe]
  | publish i =>
      simp only [step]
      split
      · rcases BuildPublication.fin2_cases i with hi | hi <;>
          simp_all [Safe, BuildPublication.setFn]
      · simp_all [Safe]
  | reap i =>
      simp only [step]
      split
      · simp_all [Safe]
      · rcases BuildPublication.fin2_cases i with hi | hi <;>
          simp_all [Safe, BuildPublication.setFn]

/-- The fixed two-action prefix below models the former unlocked window in
which recovery could finish before the provider returned. -/
def beforeLatePublicationSchedule : List Action :=
  [ .fence 0, .reap 0 ]

def oldLatePublish (s : State) (i : Fin 2) : State :=
  if s.owner = some i then
    { s with published := BuildPublication.setFn s.published i true }
  else s

/-- Native evaluation of the fixed two-action prefix and one late provider
completion shows that the former protocol could publish after recovery. -/
theorem before_reap_then_late_provider_completion_publishes :
    let before := run initial beforeLatePublicationSchedule
    let after := oldLatePublish before 0
    before.terminal = true ∧ after.published 0 = true := by
  native_decide

/-- Every finite ordering of fence, external publish, and worker-loss recovery
has one publisher at most, and recovery ordered before publication prevents
that attempt from publishing. -/
theorem every_schedule_safe (schedule : List Action) : Safe (run initial schedule) := by
  have run_safe (s : State) (actions : List Action) (h : Safe s) : Safe (run s actions) := by
    induction actions generalizing s with
    | nil => exact h
    | cons action rest ih => exact ih (step s action) (step_safe s action h)
  exact run_safe initial schedule initial_safe

end DurablePublicationFence
end SyrusModel
