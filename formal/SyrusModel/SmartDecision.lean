import SyrusModel.Oracle.Protocol

/-!
# SmartDecision never offers authority beyond its request or catalog

This models `Permissions::SmartDecision#breadths`, `#candidate_durations`, and
`#permitted?`.  An input represents one breadth/duration pair considered by
`eligible`; `catalogAllows` is the result of the real draft preview being valid
and warning-free (and therefore within the descriptor's breadth ceiling).

The domain is arbitrary combinations of the three breadths, three durable
durations, and the Boolean facts those methods inspect.  It abstracts the
contents of resource constraints to `resourceNamed`, a Job origin or a Run with a parent Job to
`originJob`, and preview validation to `catalogAllows`; those are inputs to the
mirrored methods rather than decisions made by them.  `supported?`, prefix
editing, invocation-only approval, and applying an option are outside the
property: they do not add an option to `options`.
-/

namespace SyrusModel
namespace SmartDecision

inductive Breadth where | resource | tool | family
  deriving DecidableEq, Repr, BEq

inductive Duration where | chatSession | job | permanent
  deriving DecidableEq, Repr, BEq

def rank : Duration → Nat
  | .chatSession => 0
  | .job => 1
  | .permanent => 2

structure Input where
  breadth : Breadth
  duration : Duration
  resourceNamed : Bool
  permissionAction : Bool
  coworkerRole : Bool
  durationRequested : Bool
  requestMaximum : Duration
  originJob : Bool
  chatPresent : Bool
  subjectAgent : Bool
  catalogAllows : Bool
  deriving DecidableEq, Repr

/-- `breadths`: family breadth is forbidden only for a coworker permission
request, while resource breadth exists only for a named resource/constraint. -/
def breadthAllowed (i : Input) : Bool :=
  match i.breadth with
  | .resource => i.resourceNamed
  | .tool => true
  | .family => !(i.permissionAction && i.coworkerRole)

/-- `candidate_durations`, including membership in the catalog-produced
`requested_durations`, the request's own maximum, and contextual leases. -/
def durationAllowed (i : Input) : Bool :=
  i.durationRequested &&
    (!i.permissionAction || rank i.duration ≤ rank i.requestMaximum) &&
    (match i.duration with
     | .job => i.originJob
     | .chatSession => i.chatPresent
     | .permanent => true)

/-- `permitted?`: a coworker permanent rule must remain agent-scoped. -/
def subjectAllowed (i : Input) : Bool :=
  match i.duration with
  | .permanent => !i.permissionAction || !i.coworkerRole || i.subjectAgent
  | .job | .chatSession => true

/-- One pair appears in `options` exactly when all three mirrored filters and
the catalog-backed preview accept it. -/
def offered (i : Input) : Bool :=
  breadthAllowed i && durationAllowed i && i.catalogAllows && subjectAllowed i

/-- The authority ceilings whose conjunction is the requested property. -/
def withinAuthority (i : Input) : Prop :=
  i.catalogAllows = true ∧
  i.durationRequested = true ∧
  (i.duration = .job → i.originJob = true) ∧
  (i.permissionAction = true → rank i.duration ≤ rank i.requestMaximum) ∧
  (i.permissionAction = true → i.coworkerRole = true → i.breadth ≠ .family) ∧
  (i.breadth = .resource → i.resourceNamed = true) ∧
  (i.duration = .permanent → i.permissionAction = true →
    i.coworkerRole = true → i.subjectAgent = true)

/-- For every input in the model's domain, an offered option is no broader or
longer than the request permits, passes the catalog preview, and respects the
coworker subject restriction. -/
theorem offered_within_authority (i : Input) : offered i = true → withinAuthority i := by
  rcases i with ⟨breadth, duration, resource, action, coworker, requested,
    maximum, job, chat, agent, catalog⟩
  intro h
  simp only [offered, Bool.and_eq_true] at h
  rcases h with ⟨⟨⟨breadthOk, durationOk⟩, catalogOk⟩, subjectOk⟩
  cases breadth <;> cases duration <;> cases action <;> cases coworker <;> cases maximum <;>
    simp_all [breadthAllowed, durationAllowed, subjectAllowed,
      withinAuthority, rank]

namespace Oracle

open Lean SyrusModel.Oracle

def breadthTable : List (Breadth × String) :=
  [(.resource, "resource"), (.tool, "tool"), (.family, "family")]
def durationTable : List (Duration × String) :=
  [(.chatSession, "chat_session"), (.job, "job"), (.permanent, "permanent")]

instance : ToJson Breadth := ⟨enumToJson breadthTable⟩
instance : FromJson Breadth := ⟨enumFromJson "breadth" breadthTable⟩
instance : ToJson Duration := ⟨enumToJson durationTable⟩
instance : FromJson Duration := ⟨enumFromJson "duration" durationTable⟩

structure FixtureInput where
  breadth : Breadth
  duration : Duration
  resource_named : Bool
  permission_action : Bool
  coworker_role : Bool
  duration_requested : Bool
  request_maximum : Duration
  origin_job : Bool
  chat_present : Bool
  subject_agent : Bool
  catalog_allows : Bool
  deriving ToJson, FromJson

structure FixtureOutput where offered : Bool deriving ToJson

def toInput (i : FixtureInput) : Input :=
  ⟨i.breadth, i.duration, i.resource_named, i.permission_action,
   i.coworker_role, i.duration_requested, i.request_maximum, i.origin_job,
   i.chat_present, i.subject_agent, i.catalog_allows⟩

def bit (mask position : Nat) : Bool := (mask / (2 ^ position)) % 2 == 1

/-- Every combination in the documented finite conformance domain: 6,912
cases (three breadths, three candidate durations, three request maxima, and
eight independent Boolean facts).  The theorem above is not bounded by this
enumeration. -/
def cases : List FixtureInput :=
  (List.range 6912).map fun n =>
    let mask := n % 256
    ⟨(breadthTable.getD (n / 2304) (.resource, "resource")).1,
     (durationTable.getD ((n / 768) % 3) (.chatSession, "chat_session")).1,
     bit mask 0, bit mask 1, bit mask 2, bit mask 3,
     (durationTable.getD ((n / 256) % 3) (.chatSession, "chat_session")).1,
     bit mask 4, bit mask 5, bit mask 6, bit mask 7⟩

def model : Model := Model.ofFn "smart_decision" .fixture
  (fun i : FixtureInput => ({ offered := SmartDecision.offered (toInput i) } : FixtureOutput)) cases

#guard cases.length == 6912

end Oracle
end SmartDecision
end SyrusModel
