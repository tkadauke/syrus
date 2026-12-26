/-!
# Live-stream viewer accounting is safe and response bodies terminate

This models the linearization points in `LiveStream::Registry`: `reserve` and
`release` run under the registry mutex, while a channel's reservation and
viewer lists run under its monitor.  A successful reservation is therefore
visible before `Channel#add`, and the last release removes the channel before
stopping it.  A concurrent attach either reserves the old channel (so it is
not empty and cannot stop) or creates a fresh channel after the old one was
removed.  Two independently scheduled channel keys make cross-channel global
accounting explicit; every operation may interleave on either key.
`Viewer#close` contributes at most one release.

No suspected accounting bug reproduces in the real implementation: the two
locks make each modeled transition atomic, and the interleaving spec exercises
the cap and last-viewer races against the real registry.  The response-body
liveness proof explicitly assumes monotonic time eventually advances by the
configured finite duration.  Thread starvation, a frozen/broken monotonic
clock, and a non-returning codec, database query, or block supplied to `each`
are outside the model.
-/

namespace SyrusModel
namespace LiveStreamAccounting

structure State where
  total : Nat := 0
  /-- Reservations and attachments for one channel key. -/
  reserved : Nat := 0
  attached : Nat := 0
  stopped : Prop := True
  /-- Reservations and attachments for an independently scheduled channel key. -/
  otherReserved : Nat := 0
  otherAttached : Nat := 0
  otherStopped : Prop := True

inductive Op where
  | reserve | add | closeReserved | closeAttached
  | reserveOther | addOther | closeReservedOther | closeAttachedOther
  deriving DecidableEq, Repr

def Safe (globalCap sessionCap : Nat) (s : State) : Prop :=
  s.total = s.otherReserved + s.reserved ∧
  s.total ≤ globalCap ∧
  s.reserved ≤ sessionCap ∧
  s.attached ≤ s.reserved ∧
  (s.stopped ↔ s.reserved = 0) ∧
  s.otherReserved ≤ sessionCap ∧
  s.otherAttached ≤ s.otherReserved ∧
  (s.otherStopped ↔ s.otherReserved = 0)

def step (globalCap sessionCap : Nat) (s : State) : Op → State
  | .reserve =>
    if s.total < globalCap ∧ s.reserved < sessionCap then
      { s with total := s.total + 1, reserved := s.reserved + 1, stopped := False }
    else s
  | .add =>
    if s.attached < s.reserved then { s with attached := s.attached + 1 } else s
  | .closeReserved =>
    if s.attached < s.reserved then
      { s with total := s.total - 1, reserved := s.reserved - 1, stopped := (s.reserved = 1) }
    else s
  | .closeAttached =>
    if 0 < s.attached then
      { s with total := s.total - 1, reserved := s.reserved - 1, attached := s.attached - 1, stopped := (s.reserved = 1) }
    else s
  | .reserveOther =>
    if s.total < globalCap ∧ s.otherReserved < sessionCap then
      { s with total := s.total + 1, otherReserved := s.otherReserved + 1, otherStopped := False }
    else s
  | .addOther =>
    if s.otherAttached < s.otherReserved then
      { s with otherAttached := s.otherAttached + 1 }
    else s
  | .closeReservedOther =>
    if s.otherAttached < s.otherReserved then
      { s with total := s.total - 1, otherReserved := s.otherReserved - 1, otherStopped := (s.otherReserved = 1) }
    else s
  | .closeAttachedOther =>
    if 0 < s.otherAttached then
      { s with total := s.total - 1, otherReserved := s.otherReserved - 1, otherAttached := s.otherAttached - 1, otherStopped := (s.otherReserved = 1) }
    else s

theorem step_safe (globalCap sessionCap : Nat) (s : State) (op : Op)
    (safe : Safe globalCap sessionCap s) :
    Safe globalCap sessionCap (step globalCap sessionCap s op) := by
  cases op <;> simp only [step] <;> split <;> simp_all [Safe] <;> omega

def run (globalCap sessionCap : Nat) : State → List Op → State
  | s, [] => s
  | s, op :: rest => run globalCap sessionCap (step globalCap sessionCap s op) rest

theorem run_safe (globalCap sessionCap : Nat) (s : State) (ops : List Op)
    (safe : Safe globalCap sessionCap s) :
    Safe globalCap sessionCap (run globalCap sessionCap s ops) := by
  induction ops generalizing s with
  | nil => exact safe
  | cons op rest ih => exact ih _ (step_safe globalCap sessionCap s op safe)

theorem every_interleaving_safe (globalCap sessionCap : Nat) (ops : List Op) :
    Safe globalCap sessionCap (run globalCap sessionCap {} ops) :=
  run_safe globalCap sessionCap {} ops (by simp [Safe])

structure BodyState where
  /-- Monotonic-clock progress quanta until `MAX_DURATION` is exceeded. -/
  durationRemaining : Nat
  /-- Progress quanta until `IDLE_TIMEOUT` is exceeded without a frame. -/
  idleRemaining : Nat
  sessionActive : Bool := true
  frameAvailable : Bool := false
  terminated : Bool := false
  deriving DecidableEq, Repr

/- One abstract `Body#each` iteration. Calls to the codec, response block,
`next_frame`, and `session_active?` are assumed finite. Each recursive call
represents enough monotonic-clock progress to consume one duration quantum;
a received frame resets the idle budget, while a quiet iteration consumes it.
The real strict `>` timeout comparison is represented by including its final
boundary iteration in `durationRemaining` and `idleRemaining`. -/
def bodyRun (idleLimit : Nat) : Nat → BodyState → BodyState
  | 0, s => { s with durationRemaining := 0, terminated := true }
  | n + 1, s =>
    if s.terminated || !s.sessionActive || s.idleRemaining = 0 then
      { s with terminated := true }
    else
      bodyRun idleLimit n
        { s with
          durationRemaining := n
          idleRemaining := if s.frameAvailable then idleLimit else s.idleRemaining - 1 }

/-- Under finite per-iteration work and eventual monotonic-clock progress,
`MAX_DURATION` is a ranking function and every modeled `Body#each` ends. -/
theorem body_each_terminates (idleLimit : Nat) (s : BodyState) :
    (bodyRun idleLimit s.durationRemaining s).terminated = true := by
  induction s.durationRemaining generalizing s with
  | zero => rfl
  | succ n ih =>
    simp only [bodyRun]
    split
    · rfl
    · exact ih _

end LiveStreamAccounting
end SyrusModel
