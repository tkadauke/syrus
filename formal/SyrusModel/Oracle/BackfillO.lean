import SyrusModel.EvidenceHold
import SyrusModel.Oracle.Protocol

/-!
# Evidence hold as an oracle model (formal/ORACLE.md)

`EvidenceHold` is a trace model: a visual review raises an evidence warning,
an operator dismisses it, a rule or a person approves the Job, an operator
overrides the landing blocker, the landing queue tries to land, a landing
fails back to the queue. An input is one trace; the answer is, after every
event, its outcome and the Job's state (how it is approved, whether a holding
warning is pending, whether it is landing), with the hold in place and
overrides tied to the warnings they were granted for (`step true true`),
which is the code today.

Outcomes name what the code reports: a rule's approval is `approved`, declined
`evidence_warning_pending` (no approval yet, a warning pending) or
`not_approvable` (already approved); a person's is `approved` or
`not_approvable`; an override `granted` or `refused`; a landing `landed`,
blocked `evidence_warning_pending`, `not_approved`, or `already_landing`; a
failed landing `deferred` (back to the queue, still approved) or
`not_landing`.

One difference from the model, on the conservative side: the model grants an
override whenever a warning is pending, but both override paths re-read the
Job's current landing blocker and refuse unless it is the hold, and refuse
while any unused override stands (even one left over for warnings since
dismissed). So the oracle grants one only then (`overrideGranted`) and treats
a refused one as no event. Every oracle trace is therefore the model's run of
the same trace without its refused overrides (`answers_are_model_runs`), so
the model's theorems hold of every answer.

The model's `dismiss` clears every pending warning: the operator dismisses each
holding warning (one dismissal per warning in the code).
-/

namespace SyrusModel
namespace Oracle
namespace EvidenceHoldOracle

open Lean
open EvidenceHold

def evTable : List (Ev × String) :=
  [(.raise, "raise"), (.dismiss, "dismiss"), (.ruleApprove, "rule_approve"),
   (.personApprove, "person_approve"), (.override, "override"), (.land, "land"),
   (.failLanding, "fail_landing")]

def evName (e : Ev) : String := ((evTable.find? (·.1 == e)).map (·.2)).getD ""

/-- Both override paths grant one only while the hold is the Job's current
landing blocker (a rule's approval, a pending warning, no override for it) and
no unused override stands. -/
def overrideGranted (s : St) : Bool :=
  !s.landed && s.approved == some .rule && s.pending && s.override.isNone

/-- The model's step as shipped, except that a refused override is no event. -/
def act (s : St) (e : Ev) : St :=
  if e == .override && !overrideGranted s then s else step true true s e

def outcome (s : St) (e : Ev) : String :=
  let s' := act s e
  match e with
  | .raise => "raised"
  | .dismiss => if s.pending then "dismissed" else "nothing_pending"
  | .ruleApprove =>
    if s.approved.isSome then "not_approvable"
    else if s'.approved.isSome then "approved" else "evidence_warning_pending"
  | .personApprove => if s'.approved != s.approved then "approved" else "not_approvable"
  | .override => if overrideGranted s then "granted" else "refused"
  | .land =>
    if s.landed then "already_landing"
    else if s'.landed then "landed"
    else if s.approved.isNone then "not_approved" else "evidence_warning_pending"
  | .failLanding => if s.landed then "deferred" else "not_landing"

def viaName : Option Via → String
  | none => "none"
  | some .rule => "rule"
  | some .person => "person"

structure Input where
  /-- The trace: `raise`, `dismiss`, `rule_approve`, `person_approve`,
  `override`, `land`, `fail_landing`. -/
  events : List String
  deriving ToJson, FromJson

structure StepOut where
  event : String
  outcome : String
  /-- `none`, `rule` or `person`. -/
  approved : String
  /-- A holding warning is pending. -/
  pending : Bool
  /-- The Job is landing. -/
  landed : Bool
  deriving ToJson, FromJson, BEq

structure Output where
  steps : List StepOut
  deriving ToJson, FromJson, BEq

def answerEvents (es : List Ev) : Output :=
  let rec go (s : St) : List Ev → List StepOut
    | [] => []
    | e :: rest =>
      let s' := act s e
      { event := evName e, outcome := outcome s e, approved := viaName s'.approved,
        pending := s'.pending, landed := s'.landed } :: go s' rest
  ⟨go {} es⟩

def answer (i : Input) : Except String Output := do
  let es ← i.events.mapM fun n => enumFromJson "event" evTable (toJson n)
  pure (answerEvents es)

/-- Every trace of exactly four events (each trace's prefixes are compared
step by step), and the eight-event traces that grant an override, do one
thing, land, fail back to the queue, do one thing and land again: the
shortest that reach override, failed landing, a new warning, and landing
(`before_leftover_override`'s trace is one of them). -/
def traces : List (List Ev) :=
  let four := (List.range 4).foldl (fun acc _ => acc.flatMap fun es => evs.map (es ++ [·])) [[]]
  let long := evs.flatMap fun a => evs.map fun b =>
    [.ruleApprove, .raise, .override, a, .land, .failLanding, b, .land]
  four ++ long

def cases : List Input := traces.map fun es => ⟨es.map evName⟩

/-- The final state of an oracle trace. -/
def final (es : List Ev) : St := es.foldl act {}

/-- A refused override is dropped from the trace. -/
def granted : St → List Ev → List Ev
  | _, [] => []
  | s, e :: rest =>
    if e == .override && !overrideGranted s then granted s rest
    else e :: granted (step true true s e) rest

/-- Every answer is the model's run of its trace without refused overrides, and
no answer lands a rule-approved Job past a pending warning nobody overrode. -/
theorem answers_are_model_runs :
    traces.all (fun es => final es == EvidenceHold.run true true (granted {} es) && !(final es).unseen) = true := by
  native_decide

#guard cases.length == 2401 + 49
-- Before NY56 this landed unseen; the hold blocks it, a granted override releases it.
#guard (answerEvents [.ruleApprove, .raise, .land, .override]).steps.map (·.outcome) ==
  ["approved", "raised", "evidence_warning_pending", "granted"]
#guard (answerEvents [.ruleApprove, .raise, .override, .land]).steps.getLast?.map (·.outcome) == some "landed"
-- A rule never approves while a warning is pending; a person does.
#guard (answerEvents [.raise, .ruleApprove, .personApprove, .land]).steps.map (·.outcome) ==
  ["raised", "evidence_warning_pending", "approved", "landed"]
-- Dismissal releases a rule-approved Job.
#guard (answerEvents [.ruleApprove, .raise, .dismiss, .land]).steps.getLast?.map (·.outcome) == some "landed"
-- An override with nothing to override is refused.
#guard (answerEvents [.override, .ruleApprove, .raise, .land]).steps.map (·.outcome) ==
  ["refused", "approved", "raised", "evidence_warning_pending"]
-- The leftover override: unused after a dismissal, it does not cover a new
-- warning, and blocks granting another until it is used.
#guard (answerEvents [.ruleApprove, .raise, .override, .dismiss, .land, .failLanding, .raise, .land]).steps.map (·.outcome) ==
  ["approved", "raised", "granted", "dismissed", "landed", "deferred", "raised", "evidence_warning_pending"]
#guard (answerEvents [.ruleApprove, .raise, .override, .dismiss, .land, .failLanding, .raise, .override]).steps.getLast?.map (·.outcome) ==
  some "refused"

def model : Model := Model.ofPartial "evidence_hold" .fixture answer cases

end EvidenceHoldOracle

/-- The models of this module. -/
def backfillOModels : List Model := [EvidenceHoldOracle.model]

#guard backfillOModels.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome

end Oracle
end SyrusModel
