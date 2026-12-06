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
  with the overridable `evidence_warning_pending` key, whose parameters are
  the pending warnings' ids (`WorkflowWarning.holding_automation_ids`).

Before a rule approves, a person may approve the Job themselves (a person's
approval is not held). Once a rule has approved it, only dismissing the
warning or a landing-blocker override releases it: the approve endpoint
refuses an approved Job.

An override is a decision about one blocker instance, and it is consumed only
when a landing applies it. One granted, then left unused because the warning
was dismissed, stays on the Job; if that landing later fails back to the
queue and a new warning is raised, an override keyed only by the blocker name
let the Job land past the new warning unseen (`before_leftover_override`).
The warning ids in the parameters make the new warning a new instance.

Proved over every sequence of up to six events (raise, dismiss, rule
approval, person approval, override, landing, failed landing): a Job lands on
a rule's approval only if no holding warning is pending or an override for
exactly the pending warnings was granted (`rule_landing_needs_person`); no
rule approves while a warning is pending (`no_rule_approval_while_pending`);
and the hold is never permanent: dismissal releases a rule-approved Job and a
person's approval an unapproved one (`dismissal_releases`,
`person_approval_releases`).
-/

namespace SyrusModel
namespace EvidenceHold

inductive Via where | rule | person deriving DecidableEq, Repr

inductive Ev where
  /-- A visual review records a warning (a new instance of the blocker). -/
  | raise
  /-- An operator dismisses the pending warnings. -/
  | dismiss
  /-- A rule tries to approve. -/
  | ruleApprove
  /-- A person approves (refused once the Job is approved). -/
  | personApprove
  /-- An operator overrides the blocker as currently shown. -/
  | override
  /-- The landing queue tries to land. -/
  | land
  /-- A landing fails and the Job goes back to the queue, still approved. -/
  | failLanding
  deriving DecidableEq, Repr

structure St where
  pending : Bool := false
  /-- Which warning instance is current; raising one makes a new instance. -/
  gen : Nat := 0
  approved : Option Via := none
  /-- The unused override, with the instance it was granted for. -/
  override : Option Nat := none
  landed : Bool := false
  /-- A landing happened on a rule's approval past a pending warning nobody overrode. -/
  unseen : Bool := false
  deriving DecidableEq, Repr

/-- Whether an override applies; `instances := false` is the name-only match. -/
def overrideApplies (instances : Bool) (s : St) : Bool :=
  match s.override with
  | none => false
  | some g => !instances || g == s.gen

/-- Whether the landing queue lets the Job land now; `hold := false` is the
code before NY56. -/
def landable (hold instances : Bool) (s : St) : Bool :=
  match s.approved with
  | none => false
  | some .person => true
  | some .rule => !hold || !s.pending || overrideApplies instances s

def step (hold instances : Bool) (s : St) : Ev → St
  | .raise => { s with pending := true, gen := s.gen + 1 }
  | .dismiss => { s with pending := false }
  | .ruleApprove =>
    if s.approved.isNone && (!hold || !s.pending) then { s with approved := some .rule } else s
  | .personApprove => if s.approved.isNone then { s with approved := some .person } else s
  | .override => if s.pending then { s with override := some s.gen } else s
  | .land =>
    if s.landed || !landable hold instances s then s
    else
      let held := s.approved == some .rule && s.pending
      let applied := held && overrideApplies instances s
      { s with landed := true,
               override := if applied then none else s.override,
               unseen := s.unseen || (held && !overrideApplies true s) }
  | .failLanding => { s with landed := false }

def run (hold instances : Bool) (es : List Ev) : St := es.foldl (step hold instances) {}

def evs : List Ev := [.raise, .dismiss, .ruleApprove, .personApprove, .override, .land, .failLanding]

def seqs : Nat → List (List Ev)
  | 0 => [[]]
  | n + 1 => [[]] ++ evs.flatMap fun e => (seqs n).map (e :: ·)

/-- Every landing on a rule's approval saw no pending warning, or an override
for exactly the pending warnings. -/
theorem rule_landing_needs_person : (seqs 6).all (fun es => !(run true true es).unseen) = true := by
  native_decide

/-- A rule never approves while a holding warning is pending. -/
theorem no_rule_approval_while_pending :
    (seqs 5).all (fun es =>
      let s := run true true es
      !(s.pending && s.approved.isNone) || (step true true s .ruleApprove).approved.isNone) = true := by
  native_decide

/-- Dismissing the warning releases a rule-approved Job. -/
theorem dismissal_releases :
    (seqs 5).all (fun es =>
      let s := run true true es
      !(s.approved == some .rule && !s.landed) || (run true true (es ++ [.dismiss, .land])).landed) = true := by
  native_decide

/-- A person's approval of an unapproved Job is never held. -/
theorem person_approval_releases :
    (seqs 5).all (fun es =>
      let s := run true true es
      !(s.approved.isNone && !s.landed) || (run true true (es ++ [.personApprove, .land])).landed) = true := by
  native_decide

/-- A rule-approved Job cannot be released by a person approving it. -/
theorem person_cannot_reapprove :
    (seqs 5).all (fun es =>
      let s := run true true es
      !(s.approved == some .rule) || (step true true s .personApprove).approved == some .rule) = true := by
  native_decide

/-- Before NY56: the rule approves past the warning and the Job lands unseen. -/
theorem before_rule_lands_unseen : (run false true [.raise, .ruleApprove, .land]).unseen = true := by
  decide

/-- With an override matched by name only: granted for one warning, left
unused after a dismissal, it lets the Job land past a later warning. -/
theorem before_leftover_override :
    (run true false [.ruleApprove, .raise, .override, .dismiss, .land, .failLanding, .raise, .land]).unseen = true := by
  decide

end EvidenceHold
end SyrusModel
