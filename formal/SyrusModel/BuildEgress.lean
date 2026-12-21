/-!
# Build egress policy decisions

This model mirrors the decision core of `BuildNetwork::Policy#decide`, its
`#displaced?` helper, `RepositoryNamespace#matches?`, and `Resolver#resolve`.
Host names and paths are deliberately quotiented into equality and path-safety
facts: Ruby's normalization, `PathGuard` parser, and IP parser are exercised by
the conformance fixture, while the proof ranges over lists of any length and
all values of those facts.

The property is that an admitted rule exactly matches the requested host and
port, a repository namespace additionally has a safe in-prefix path, and a
required internal mirror displaces every public source in its ecosystem.
-/

namespace SyrusModel
namespace BuildEgress

inductive SourceClass
  | publicSource | ordinary | repositoryNamespace | internalMirror
  deriving DecidableEq, Repr

inductive Path
  | absent | safePrefix | safeOther | unsafePath
  deriving DecidableEq, Repr

structure Rule where
  source : SourceClass
  host : Nat
  port : Nat
  ecosystem : Option Nat := none
  required : Bool := false
  deriving DecidableEq, Repr

structure Request where
  host : Nat
  port : Nat
  path : Path
  deriving DecidableEq, Repr

def ruleMatches (rule : Rule) (request : Request) : Prop :=
  rule.host = request.host ∧ rule.port = request.port ∧
    (rule.source = .repositoryNamespace → request.path = .safePrefix)

instance (rule : Rule) (request : Request) : Decidable (ruleMatches rule request) :=
  by unfold ruleMatches; infer_instance

def mirrorCovers (mirror rule : Rule) : Prop :=
  mirror.required = true ∧ mirror.source = .internalMirror ∧
    (mirror.ecosystem = none ∨ mirror.ecosystem = rule.ecosystem)

instance (mirror rule : Rule) : Decidable (mirrorCovers mirror rule) :=
  by unfold mirrorCovers; infer_instance

def displaced (rules : List Rule) (rule : Rule) : Prop :=
  rule.source = .publicSource ∧ rules.any (fun mirror => decide (mirrorCovers mirror rule)) = true

instance (rules : List Rule) (rule : Rule) : Decidable (displaced rules rule) :=
  by unfold displaced; infer_instance

def eligible (rules : List Rule) (request : Request) (rule : Rule) : Prop :=
  rule ∈ rules ∧ ruleMatches rule request ∧ ¬ displaced rules rule

instance (rules : List Rule) (request : Request) (rule : Rule) : Decidable (eligible rules request rule) :=
  by unfold eligible; infer_instance

def allows (rules : List Rule) (request : Request) : Bool :=
  rules.any fun rule => decide (eligible rules request rule)

inductive Decision
  | allowed | mirrorRequired | denied
  deriving DecidableEq, Repr

def policyDecision (rules : List Rule) (request : Request) : Decision :=
  if allows rules request then .allowed
  else if rules.any (fun rule => decide (ruleMatches rule request)) then .mirrorRequired
  else .denied

theorem allowed_only_exact (rules : List Rule) (request : Request)
    (h : allows rules request = true) :
    ∃ rule ∈ rules, rule.host = request.host ∧ rule.port = request.port ∧
      (rule.source = .repositoryNamespace → request.path = .safePrefix) := by
  obtain ⟨rule, hrules, heligible⟩ := List.any_eq_true.mp h
  have hprop : eligible rules request rule := of_decide_eq_true heligible
  obtain ⟨_, hmatch, _⟩ := hprop
  exact ⟨rule, hrules, hmatch⟩

theorem required_mirror_displaces (rules : List Rule) (rule mirror : Rule)
    (hrule : rule.source = .publicSource) (hmirror : mirror ∈ rules)
    (hcovers : mirrorCovers mirror rule) :
    ¬ eligible rules { host := rule.host, port := rule.port, path := .safePrefix } rule := by
  intro heligible
  apply heligible.2.2
  exact ⟨hrule, List.any_eq_true.mpr ⟨mirror, hmirror, by simp [hcovers]⟩⟩

inductive AddressClass
  | publicAddress | privateAddress | neverAddress
  deriving DecidableEq, Repr

def addressAllowed (allowPrivate : Bool) : AddressClass → Bool
  | .publicAddress => true
  | .privateAddress => allowPrivate
  | .neverAddress => false

/-- A lookup succeeds exactly when it is nonempty and every returned address
is safe. This includes mixed-answer DNS rebinding attempts. -/
def resolves (addresses : List AddressClass) (allowPrivate : Bool) : Bool :=
  !addresses.isEmpty && addresses.all (addressAllowed allowPrivate)

theorem resolver_never_dials_forbidden (addresses : List AddressClass)
    (allowPrivate : Bool) (h : resolves addresses allowPrivate = true) :
    .neverAddress ∉ addresses := by
  simp only [resolves, Bool.and_eq_true, List.all_eq_true] at h
  intro hnever
  have := h.2 .neverAddress hnever
  simp [addressAllowed] at this

end BuildEgress
end SyrusModel
