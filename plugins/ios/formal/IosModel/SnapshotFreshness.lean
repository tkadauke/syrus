/-!
# Snapshot freshness for iOS input

`Snapshots.track` assigns an observation sequence to every screen read. A later
`record` may issue refs only while that observation is still current. Input
looks up a ref only when the fingerprint stored with the snapshot equals the
fingerprint of the tree it read immediately before delivery.

`before_fix_stale_record_bumps_generation_twice` preserves the pre-fix ABA: an inspect
reads fingerprint 0, input observes fingerprint 1, and the delayed inspect
records 0 as though it were new. The fixed `record` rejects that delayed
observation, so a wait cannot be satisfied by the fabricated second bump.
Fingerprints abstract the Ruby structure digest; frames and tokens are carried
only far enough to state that a delivered tap uses the frame belonging to the
matching snapshot. `Snapshots.invalidate` is mirrored but abstracted away: it
clears the token and refs after every input attempt without changing the
fingerprint, generation, or observation sequence. It can therefore prevent a
later delivery but cannot enable a stale delivery or fabricate a generation
change, so omitting it strengthens rather than weakens this safety proof.
-/

namespace IosModel
namespace SnapshotFreshness

structure State where
  fingerprint : Nat
  generation : Nat
  observation : Nat
  deriving DecidableEq, Repr

structure Observation where
  fingerprint : Nat
  generation : Nat
  sequence : Nat
  deriving DecidableEq, Repr

structure Ref where
  fingerprint : Nat
  frame : Nat
  deriving DecidableEq, Repr

def track (state : State) (fingerprint : Nat) : State × Observation :=
  let changed := state.fingerprint != fingerprint
  let next := {
    fingerprint := fingerprint
    generation := if changed then state.generation + 1 else state.generation
    observation := state.observation + 1 }
  (next, { fingerprint := fingerprint, generation := next.generation, sequence := next.observation })

def oldRecord (state : State) (fingerprint : Nat) : State :=
  (track state fingerprint).1

def record (state : State) (seen : Observation) : Option State :=
  if state.observation = seen.sequence && state.fingerprint = seen.fingerprint then some state else none

def frameFor (state : State) (screenFingerprint : Nat) (ref : Ref) : Option Nat :=
  if state.fingerprint = screenFingerprint && ref.fingerprint = state.fingerprint then some ref.frame else none

def deliversTap (state : State) (screenFingerprint : Nat) (ref : Ref) : Bool :=
  (frameFor state screenFingerprint ref).isSome

theorem before_fix_stale_record_bumps_generation_twice :
    let initial : State := { fingerprint := 0, generation := 1, observation := 1 }
    let oldRead := track initial 0
    let oldSeen := oldRead.2
    let changed := (track oldRead.1 1).1
    let stale := oldRecord changed oldSeen.fingerprint
    stale.fingerprint = 0 ∧ stale.generation = 3 := by
  decide

theorem stale_record_is_rejected (initial : State) (oldFingerprint newFingerprint : Nat)
    (different : oldFingerprint ≠ newFingerprint) :
    let oldRead := track initial oldFingerprint
    let newRead := track oldRead.1 newFingerprint
    record newRead.1 oldRead.2 = none := by
  simp [record, track, different]

theorem rejected_record_does_not_advance_generation (state : State) (seen : Observation)
    (stale : state.observation ≠ seen.sequence ∨ state.fingerprint ≠ seen.fingerprint) :
    record state seen = none := by
  rcases stale with staleSequence | staleFingerprint
  · simp [record, staleSequence]
  · by_cases sameSequence : state.observation = seen.sequence
    · simp [record, sameSequence, staleFingerprint]
    · simp [record, sameSequence]

theorem delivered_tap_uses_current_screen_frame (state : State) (screenFingerprint : Nat) (ref : Ref)
    (delivered : deliversTap state screenFingerprint ref = true) :
    ref.fingerprint = screenFingerprint ∧ frameFor state screenFingerprint ref = some ref.frame := by
  simp [deliversTap, frameFor] at delivered ⊢
  exact ⟨delivered.2.trans delivered.1, delivered⟩

end SnapshotFreshness
end IosModel
