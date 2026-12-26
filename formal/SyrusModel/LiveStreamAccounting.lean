import Std

/-!
# Live-stream viewer accounting is safe and response bodies terminate

This models the linearization points in `LiveStream::Registry`: `reserve` and
`release` run under the registry mutex, while a channel's reservation and
viewer lists run under its monitor.  A successful reservation is therefore
visible before `Channel#add`, and the last release removes the channel before
stopping it.  A concurrent attach either reserves the old channel (so it is
not empty and cannot stop) or creates a fresh channel after the old one was
removed.  The channel collection is indexed by an arbitrary finite cardinality,
so every operation may interleave on any key without a fixed channel bound.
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

structure ChannelState where
  reserved : Nat := 0
  attached : Nat := 0
  stopped : Prop := True
  deriving Repr

structure State (channelCount : Nat) where
  total : Nat := 0
  channels : Fin channelCount → ChannelState := fun _ => {}

inductive Action where
  | reserve | add | closeReserved | closeAttached
  deriving DecidableEq, Repr

structure Op (channelCount : Nat) where
  target : Fin channelCount
  action : Action

def ChannelSafe (sessionCap : Nat) (c : ChannelState) : Prop :=
  c.reserved ≤ sessionCap ∧
  c.attached ≤ c.reserved ∧
  (c.stopped ↔ c.reserved = 0)

def setChannel {channelCount : Nat} (channels : Fin channelCount → ChannelState)
    (target : Fin channelCount) (value : ChannelState) : Fin channelCount → ChannelState :=
  fun i => if i = target then value else channels i

def reservedTotal : {channelCount : Nat} → (Fin channelCount → ChannelState) → Nat
  | 0, _ => 0
  | _ + 1, channels => (channels 0).reserved + reservedTotal (fun i => channels i.succ)

def reserveChannel (c : ChannelState) : ChannelState :=
  { c with reserved := c.reserved + 1, stopped := False }

def addChannel (c : ChannelState) : ChannelState :=
  { c with attached := c.attached + 1 }

def closeReservedChannel (c : ChannelState) : ChannelState :=
  { c with reserved := c.reserved - 1, stopped := (c.reserved = 1) }

def closeAttachedChannel (c : ChannelState) : ChannelState :=
  { c with reserved := c.reserved - 1, attached := c.attached - 1, stopped := (c.reserved = 1) }

theorem reservedTotal_setChannel {channelCount : Nat}
    (channels : Fin channelCount → ChannelState) (target : Fin channelCount)
    (value : ChannelState) :
    reservedTotal (setChannel channels target value) + (channels target).reserved =
      reservedTotal channels + value.reserved := by
  induction channelCount with
  | zero => exact Fin.elim0 target
  | succ n ih =>
    refine Fin.cases ?_ (fun i => ?_) target
    · have tail :
          (fun i : Fin n => if i.succ = (0 : Fin (n + 1)) then value else channels i.succ) =
            fun i => channels i.succ := by
          funext i
          simp [Fin.succ_ne_zero]
      simp only [reservedTotal, setChannel]
      simp only [ite_true]
      rw [tail]
      omega
    · have head : ¬(0 : Fin (n + 1)) = i.succ := by
          intro h
          exact Fin.succ_ne_zero i h.symm
      have h := ih (fun j => channels j.succ) i
      simp only [reservedTotal, setChannel]
      rw [ite_eq_right head]
      simp only [Fin.succ_inj]
      change
        ((channels 0).reserved +
            reservedTotal (setChannel (fun j => channels j.succ) i value)) +
          (channels i.succ).reserved =
        ((channels 0).reserved + reservedTotal (fun j => channels j.succ)) + value.reserved
      omega

theorem reservedTotal_default (channelCount : Nat) :
    reservedTotal (fun _ : Fin channelCount => ({} : ChannelState)) = 0 := by
  induction channelCount with
  | zero => rfl
  | succ n ih => simp [reservedTotal, ih]

theorem reservedTotal_reserve {channelCount : Nat}
    (channels : Fin channelCount → ChannelState) (target : Fin channelCount) :
    reservedTotal (setChannel channels target (reserveChannel (channels target))) =
      reservedTotal channels + 1 := by
  have h := reservedTotal_setChannel channels target (reserveChannel (channels target))
  change reservedTotal (setChannel channels target (reserveChannel (channels target))) +
      (channels target).reserved = reservedTotal channels + ((channels target).reserved + 1) at h
  omega

theorem reservedTotal_add {channelCount : Nat}
    (channels : Fin channelCount → ChannelState) (target : Fin channelCount) :
    reservedTotal (setChannel channels target (addChannel (channels target))) =
      reservedTotal channels := by
  have h := reservedTotal_setChannel channels target (addChannel (channels target))
  change reservedTotal (setChannel channels target (addChannel (channels target))) +
      (channels target).reserved = reservedTotal channels + (channels target).reserved at h
  omega

theorem reservedTotal_closeReserved {channelCount : Nat}
    (channels : Fin channelCount → ChannelState) (target : Fin channelCount)
    (positive : 0 < (channels target).reserved) :
    reservedTotal (setChannel channels target (closeReservedChannel (channels target))) =
      reservedTotal channels - 1 := by
  have h := reservedTotal_setChannel channels target (closeReservedChannel (channels target))
  change reservedTotal (setChannel channels target (closeReservedChannel (channels target))) +
      (channels target).reserved = reservedTotal channels + ((channels target).reserved - 1) at h
  omega

theorem reservedTotal_closeAttached {channelCount : Nat}
    (channels : Fin channelCount → ChannelState) (target : Fin channelCount)
    (positive : 0 < (channels target).reserved) :
    reservedTotal (setChannel channels target (closeAttachedChannel (channels target))) =
      reservedTotal channels - 1 := by
  have h := reservedTotal_setChannel channels target (closeAttachedChannel (channels target))
  change reservedTotal (setChannel channels target (closeAttachedChannel (channels target))) +
      (channels target).reserved = reservedTotal channels + ((channels target).reserved - 1) at h
  omega

def Safe {channelCount : Nat} (globalCap sessionCap : Nat) (s : State channelCount) : Prop :=
  s.total = reservedTotal s.channels ∧
  s.total ≤ globalCap ∧
  ∀ i, ChannelSafe sessionCap (s.channels i)

def step {channelCount : Nat} (globalCap sessionCap : Nat)
    (s : State channelCount) (op : Op channelCount) : State channelCount :=
  let c := s.channels op.target
  match op.action with
  | .reserve =>
    if s.total < globalCap ∧ c.reserved < sessionCap then
      { total := s.total + 1,
        channels := setChannel s.channels op.target (reserveChannel c) }
    else s
  | .add =>
    if c.attached < c.reserved then
      { s with channels := setChannel s.channels op.target (addChannel c) }
    else s
  | .closeReserved =>
    if c.attached < c.reserved then
      { total := s.total - 1,
        channels := setChannel s.channels op.target (closeReservedChannel c) }
    else s
  | .closeAttached =>
    if 0 < c.attached then
      { total := s.total - 1,
        channels := setChannel s.channels op.target (closeAttachedChannel c) }
    else s

theorem step_safe {channelCount : Nat} (globalCap sessionCap : Nat)
    (s : State channelCount) (op : Op channelCount)
    (safe : Safe globalCap sessionCap s) :
    Safe globalCap sessionCap (step globalCap sessionCap s op) := by
  rcases op with ⟨target, action⟩
  rcases safe with ⟨total_eq, total_cap, channels_safe⟩
  cases action <;> simp only [step]
  · split
    · rename_i allowed
      rcases allowed with ⟨global_lt, session_lt⟩
      refine ⟨?_, by simp; omega, ?_⟩
      · rw [reservedTotal_reserve, total_eq]
      · intro i
        by_cases h : i = target
        · subst i
          have current := channels_safe target
          rcases current with ⟨cap, attached, stopped⟩
          simp [setChannel, reserveChannel, ChannelSafe]
          omega
        · simpa [setChannel, h] using channels_safe i
    · exact ⟨total_eq, total_cap, channels_safe⟩
  · split
    · rename_i room
      refine ⟨?_, total_cap, ?_⟩
      · rw [reservedTotal_add, total_eq]
      · intro i
        by_cases h : i = target
        · subst i
          have current := channels_safe target
          rcases current with ⟨cap, attached, stopped⟩
          simp [setChannel, addChannel, ChannelSafe, stopped]
          omega
        · simpa [setChannel, h] using channels_safe i
    · exact ⟨total_eq, total_cap, channels_safe⟩
  · split
    · rename_i releasable
      have current := channels_safe target
      have positive : 0 < (s.channels target).reserved := by omega
      refine ⟨?_, by simp; omega, ?_⟩
      · rw [reservedTotal_closeReserved s.channels target positive, total_eq]
      · intro i
        by_cases h : i = target
        · subst i
          rcases current with ⟨cap, attached, stopped⟩
          simp [setChannel, closeReservedChannel, ChannelSafe]
          omega
        · simpa [setChannel, h] using channels_safe i
    · exact ⟨total_eq, total_cap, channels_safe⟩
  · split
    · rename_i positive
      have current := channels_safe target
      have reserved_positive : 0 < (s.channels target).reserved := by
        have current_safe := current
        simp [ChannelSafe] at current_safe
        omega
      refine ⟨?_, by simp; omega, ?_⟩
      · rw [reservedTotal_closeAttached s.channels target reserved_positive, total_eq]
      · intro i
        by_cases h : i = target
        · subst i
          rcases current with ⟨cap, attached, stopped⟩
          simp [setChannel, closeAttachedChannel, ChannelSafe]
          omega
        · simpa [setChannel, h] using channels_safe i
    · exact ⟨total_eq, total_cap, channels_safe⟩

def run {channelCount : Nat} (globalCap sessionCap : Nat) :
    State channelCount → List (Op channelCount) → State channelCount
  | s, [] => s
  | s, op :: rest => run globalCap sessionCap (step globalCap sessionCap s op) rest

theorem run_safe {channelCount : Nat} (globalCap sessionCap : Nat)
    (s : State channelCount) (ops : List (Op channelCount))
    (safe : Safe globalCap sessionCap s) :
    Safe globalCap sessionCap (run globalCap sessionCap s ops) := by
  induction ops generalizing s with
  | nil => exact safe
  | cons op rest ih => exact ih _ (step_safe globalCap sessionCap s op safe)

theorem every_interleaving_safe (channelCount globalCap sessionCap : Nat)
    (ops : List (Op channelCount)) :
    Safe globalCap sessionCap (run globalCap sessionCap ({} : State channelCount) ops) :=
  run_safe globalCap sessionCap {} ops (by
    simp [Safe, ChannelSafe, reservedTotal_default])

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
