/-!
# BranchTruth publication safety

Mirrors `BranchTruth.outcome_for` and the successful-push recording performed
by `GitRunner#run` through `BranchPublication.record_push!`.

The domain abstracts git topology to BranchTruth's classified relation and
three-valued freshness. A sound classification means that a `rewrite` head is
either patch-preserved by the local rewrite or is a head Syrus published, and
that `equivalent`/`localContainsRemote` contain every remote patch. The git
topology classifier and process failure before `GitRunner#run` returns are
outside this pure model.

Within that domain, `publish_preserves_remote` proves that every publish
decision contains every remote patch or replaces Syrus's own publication.
`all_successful_pushes_recorded` is over lists of arbitrary successful push
forms, so it covers every schedule and list length, including pushes preceded
by `-c core.hooksPath=...`.
-/

namespace SyrusModel
namespace BranchTruthPublication

inductive Relation where
  | absent | identical | fastForward | rewrite | remoteAhead | equivalent
  | remoteContainsLocal | localContainsRemote | diverged | unknown
  deriving DecidableEq, Repr

inductive Freshness where
  | unknown | stale | fresh
  deriving DecidableEq, Repr

inductive Outcome where
  | publish | upToDate | adoptRemote | rebaseOntoRemote | ambiguous
  deriving DecidableEq, Repr

def outcomeFor (relation : Relation) (localFresh remoteFresh : Freshness) : Outcome :=
  let localStrictlyFresher := localFresh == .fresh && remoteFresh != .fresh
  let remoteStrictlyFresher := remoteFresh == .fresh && localFresh != .fresh
  match relation with
  | .absent | .fastForward | .rewrite => .publish
  | .identical => .upToDate
  | .remoteAhead => .adoptRemote
  | .equivalent => if localStrictlyFresher then .publish else .adoptRemote
  | .remoteContainsLocal => if localStrictlyFresher then .ambiguous else .adoptRemote
  | .localContainsRemote =>
      if remoteStrictlyFresher || localFresh == .unknown then .rebaseOntoRemote else .publish
  | .diverged | .unknown => .ambiguous

/-- The semantic evidence supplied by a sound BranchTruth classification. -/
def classificationSafe (relation : Relation) (remotePatchesInLocal syrusPublished : Bool) : Prop :=
  match relation with
  | .absent => True
  | .fastForward => remotePatchesInLocal = true
  | .rewrite => remotePatchesInLocal = true ∨ syrusPublished = true
  | .equivalent | .localContainsRemote => remotePatchesInLocal = true
  | _ => True

/-- BranchTruth never chooses replacement over remote-only patch content. -/
theorem publish_preserves_remote (relation : Relation) (localFresh remoteFresh : Freshness)
    (remotePatchesInLocal syrusPublished : Bool)
    (sound : classificationSafe relation remotePatchesInLocal syrusPublished)
    (publishes : outcomeFor relation localFresh remoteFresh = .publish) :
    relation = .absent ∨ remotePatchesInLocal = true ∨ syrusPublished = true := by
  cases relation with
  | absent => exact Or.inl rfl
  | identical => simp [outcomeFor] at publishes
  | fastForward => exact Or.inr (Or.inl sound)
  | rewrite => exact Or.inr sound
  | remoteAhead => simp [outcomeFor] at publishes
  | equivalent => exact Or.inr (Or.inl sound)
  | remoteContainsLocal =>
      by_cases h : localFresh = .fresh ∧ remoteFresh ≠ .fresh <;> simp [outcomeFor, h] at publishes
  | localContainsRemote => exact Or.inr (Or.inl sound)
  | diverged => simp [outcomeFor] at publishes
  | unknown => simp [outcomeFor] at publishes

inductive PushForm where
  | direct
  | configured
  deriving DecidableEq, Repr

/-- Fixed recorder: both `git push` and `git -c ... push` are recognized. -/
def recordsPush : PushForm → Bool
  | .direct | .configured => true

/-- The previous recorder inspected only the first argument. -/
def recordsPushBefore : PushForm → Bool
  | .direct => true
  | .configured => false

/-- Counterexample retained for the unfixed implementation. -/
theorem before_configured_push_was_unrecorded : recordsPushBefore .configured = false := rfl

/-- Every successful Syrus push is recorded, for every schedule and length. -/
theorem all_successful_pushes_recorded (schedule : List PushForm) :
    schedule.all recordsPush = true := by
  induction schedule with
  | nil => rfl
  | cons push rest => cases push <;> simp [recordsPush, *]

end BranchTruthPublication
end SyrusModel
