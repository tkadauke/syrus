/-!
# Sound grader-failure acceptance

This models the acceptance decision after the grader has failed and the common
configuration/base-SHA guards have passed. `BaseEvidence.perTestSame` means
every candidate failing-test identity was observed failing on the base;
`fullCommandFailed` carries no test identity. Historical flaky evidence is
sound only when every failing test has flipped on the same commit.

The model abstracts persistence, command execution, evidence collection, and
the number of failing tests into the two universal facts supplied to this
decision: whether all candidate failures match base failures, and whether all
have a same-commit flip. Those collectors are exercised by the conformance
spec. The theorem is over every input in this domain, not a bounded schedule.
-/

namespace SyrusModel
namespace GraderFailureAcceptance

inductive BaseEvidence where
  | none
  | fullCommandFailed
  | perTestSame
  | perTestDifferent
  deriving DecidableEq, Repr

def inherited : BaseEvidence → Bool
  | .perTestSame => true
  | _ => false

def knownFlaky (sameCommitFlip : Bool) : Bool := sameCommitFlip

def accepted (base : BaseEvidence) (sameCommitFlip : Bool) : Bool :=
  inherited base || (base != .perTestDifferent && knownFlaky sameCommitFlip)

/-- The unfixed full-command rule accepted a base command failure despite the
lack of per-test evidence. This is the reachable counterexample fixed in Ruby. -/
def acceptedBefore (base : BaseEvidence) (sameCommitFlip : Bool) : Bool :=
  (base == .fullCommandFailed) || accepted base sameCommitFlip

theorem before_accepts_unsound_full_command :
    acceptedBefore .fullCommandFailed false = true := by decide

theorem accepted_only_with_sound_evidence (base : BaseEvidence) (sameCommitFlip : Bool) :
    accepted base sameCommitFlip = true →
      base = .perTestSame ∨ sameCommitFlip = true := by
  cases base <;> cases sameCommitFlip <;> simp [accepted, inherited, knownFlaky]

theorem full_command_never_inherited : inherited .fullCommandFailed = false := by rfl

end GraderFailureAcceptance
end SyrusModel
