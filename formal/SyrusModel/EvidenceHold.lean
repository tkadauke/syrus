/-!
# A pending evidence warning holds automatic approval and landing (NY56 B)

`VisualReviewEvidence.lean` proves that a visual review approving without
usable screenshots always raises a `visual_review_blocked_evidence` warning.
The warning was soft: nothing read it, so an auto-approval rule approved the
Job and the landing queue landed it with no person ever looking
(`before_rule_lands_unseen`).

The operator chose (NY56 B) to keep the warning soft for the step but to hold
automation while it stands:

* `AutoApprovalRule#approve_after_grader_success!` and
  `MainBranchRepairAutoApprover#call` decline with `evidence_warning_pending`
  while `WorkflowWarning.holds_automation?(job)`;
* `LandingQueueProcessor#blockage_for` blocks a Job approved `via: auto_rule`
  with the overridable `evidence_warning_pending` key.

A person releases the Job by approving it themselves (approval via
`operator`, `bulk` or `github_review` is not held), by dismissing the warning,
or by a landing-blocker override.

Proved over every sequence of up to six events: a Job lands with a rule's
approval only if, at that moment, no holding warning is pending or an
operator override was granted (`rule_landing_needs_person`); no rule approves
while a warning is pending (`no_rule_approval_while_pending`); and the hold is
never permanent: dismissal or a person's approval lets the Job land
(`dismissal_releases`, `person_approval_releases`).
-/

namespace SyrusModel
namespace EvidenceHold

inductive Via where | rule | person deriving DecidableEq, Repr

inductive Ev where
  /-- A visual review records the warning. -/
  | raise
  /-- An operator dismisses it. -/
  | dismiss
  /-- A rule tries to approve. -/
  | ruleApprove
  /-- A person approves. -/
  | personApprove
  /-- An operator overrides the landing blocker (consumed by the next landing). -/
  | override
  /-- The landing queue tries to land. -/
  | land
  deriving DecidableEq, Repr

structure St where
  pending : Bool := false
  approved : Option Via := none
  override : Bool := false
  landed : Bool := false
  /-- A landing happened on a rule's approval with a warning pending and no override. -/
  unseen : Bool := false
  deriving DecidableEq, Repr

/-- Whether the landing queue lets the Job land now. -/
def landable (hold : Bool) (s : St) : Bool :=
  match s.approved with
  | none => false
  | some .person => true
  | some .rule => !hold || !s.pending || s.override

/-- One event; `hold` selects the NY56 rule (`false`: before). -/
def step (hold : Bool) (s : St) : Ev → St
  | .raise => { s with pending := true }
  | .dismiss => { s with pending := false }
  | .ruleApprove =>
    if s.approved.isNone && (!hold || !s.pending) then { s with approved := some .rule } else s
  | .personApprove => if s.approved.isNone then { s with approved := some .person } else s
  | .override => { s with override := true }
  | .land =>
    if s.landed || !landable hold s then s
    else
      { s with landed := true, override := false,
               unseen := s.unseen || (s.approved == some .rule && s.pending && !s.override) }

def run (hold : Bool) (es : List Ev) : St := es.foldl (step hold) {}

def evs : List Ev := [.raise, .dismiss, .ruleApprove, .personApprove, .override, .land]

def seqs : Nat → List (List Ev)
  | 0 => [[]]
  | n + 1 => [[]] ++ evs.flatMap fun e => (seqs n).map (e :: ·)

/-- Every reachable landing on a rule's approval saw no pending warning or an override. -/
theorem rule_landing_needs_person : (seqs 6).all (fun es => !(run true es).unseen) = true := by
  native_decide

/-- A rule never approves while a holding warning is pending. -/
theorem no_rule_approval_while_pending :
    (seqs 5).all (fun es =>
      let s := run true es
      !(s.pending && s.approved.isNone) || (step true s .ruleApprove).approved.isNone) = true := by
  native_decide

/-- Dismissing the warning releases a rule-approved Job. -/
theorem dismissal_releases :
    (seqs 5).all (fun es =>
      let s := run true es
      !(s.approved == some .rule && !s.landed) || (run true (es ++ [.dismiss, .land])).landed) = true := by
  native_decide

/-- A person's approval is never held. -/
theorem person_approval_releases :
    (seqs 5).all (fun es =>
      let s := run true es
      !(s.approved.isNone && !s.landed) || (run true (es ++ [.personApprove, .land])).landed) = true := by
  native_decide

/-- Before: the rule approves past the warning and the Job lands unseen. -/
theorem before_rule_lands_unseen : (run false [.raise, .ruleApprove, .land]).unseen = true := by
  decide

end EvidenceHold
end SyrusModel
