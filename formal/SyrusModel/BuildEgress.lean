/-!
# Runtime-image build egress is exactly allowlisted

This models `RuntimeImages::BuildNetwork::Policy#decide`, its `displaced?`
helper, `SourceClass::RepositoryNamespace#matches?`, and
`Resolver#resolve`. Host names and path prefixes are abstract identifiers;
`Path.safe` is the result of the Ruby `PathGuard` check and
`Path.hasPrefix` is `String#start_with?`. DNS answers are abstracted to the
three classes that affect `AddressGuard.blocked?`.

The theorems are over rule lists and DNS answer lists of every length. They
prove that successful egress has an exact host and port match, that namespace
rules additionally require an inspectable safe matching path, and that a
required internal mirror displaces every public rule in its ecosystem (or all
ecosystems when the mirror has none).
-/

namespace SyrusModel
namespace BuildEgress

inductive Source where
  | publicRegistry | exactDomain | repositoryNamespace | internalMirror
  deriving DecidableEq, Repr

structure Rule where
  source : Source
  host : Nat
  port : Nat
  ecosystem : Option Nat
  required : Bool
  deriving DecidableEq, Repr

structure Path where
  safe : Bool
  hasPrefix : Bool
  deriving DecidableEq, Repr

structure Request where
  host : Nat
  port : Nat
  path : Option Path
  deriving DecidableEq, Repr

def pathMatches (source : Source) (path : Option Path) : Bool :=
  match source with
  | .repositoryNamespace => match path with
    | some p => p.safe && p.hasPrefix
    | none => false
  | _ => true

/-- `SourceClass#matches?` and `RepositoryNamespace#matches?`. -/
def ruleMatches (rule : Rule) (request : Request) : Bool :=
  rule.host == request.host && rule.port == request.port && pathMatches rule.source request.path

def publicSource : Source → Bool
  | .publicRegistry => true
  | _ => false

def requirable : Source → Bool
  | .internalMirror => true
  | _ => false

def sameEcosystem (mirror rule : Rule) : Bool :=
  mirror.ecosystem.isNone || mirror.ecosystem == rule.ecosystem

/-- `Policy#displaced?`. -/
def displaced (rules : List Rule) (rule : Rule) : Bool :=
  publicSource rule.source && rules.any fun mirror =>
    mirror.required && requirable mirror.source && sameEcosystem mirror rule

private def decideFrom (all : List Rule) (request : Request) : List Rule → Option Rule
  | [] => none
  | rule :: rest =>
    if ruleMatches rule request && !displaced all rule then some rule
    else decideFrom all request rest

/-- The rule selected by `Policy#decide`, if any. -/
def decide (rules : List Rule) (request : Request) : Option Rule :=
  decideFrom rules request rules

inductive Address where
  | publicAddress | privateAddress | neverAddress
  deriving DecidableEq, Repr

def addressAllowed (allowPrivate : Bool) : Address → Bool
  | .publicAddress => true
  | .privateAddress => allowPrivate
  | .neverAddress => false

/-- `Resolver#resolve`: an empty answer or any forbidden answer fails closed. -/
def resolve (allowPrivate : Bool) (addresses : List Address) : Bool :=
  !addresses.isEmpty && addresses.all (addressAllowed allowPrivate)

def allowsPrivate : Source → Bool
  | .internalMirror => true
  | _ => false

/-- The proxy can connect only after both the policy and DNS checks pass. -/
def egress (rules : List Rule) (request : Request) (addresses : List Address) : Bool :=
  match decide rules request with
  | some rule => resolve (allowsPrivate rule.source) addresses
  | none => false

theorem selected_rule_matches_and_member (rules : List Rule) (request : Request) (rule : Rule)
    (h : decide rules request = some rule) : ruleMatches rule request = true ∧ rule ∈ rules := by
  have visit : ∀ remaining : List Rule, decideFrom rules request remaining = some rule →
      ruleMatches rule request = true ∧ rule ∈ remaining := by
    intro remaining
    induction remaining with
    | nil => simp [decideFrom]
    | cons head rest ih =>
      intro found
      simp only [decideFrom] at found
      split at found
      next yes =>
        simp only [Bool.and_eq_true] at yes
        have hm := yes.1
        simp only [Option.some.injEq] at found
        subst head
        exact ⟨hm, by simp⟩
      next =>
        have tail := ih found
        exact ⟨tail.1, by simp [tail.2]⟩
  exact visit rules (by simpa [decide] using h)

theorem selected_rule_matches (rules : List Rule) (request : Request) (rule : Rule)
    (h : decide rules request = some rule) : ruleMatches rule request = true :=
  (selected_rule_matches_and_member rules request rule h).1

/-- Successful egress always has an exact declared host and port. -/
theorem egress_needs_exact_host_and_port (rules : List Rule) (request : Request)
    (addresses : List Address) (h : egress rules request addresses = true) :
    ∃ rule ∈ rules, rule.host = request.host ∧ rule.port = request.port := by
  simp only [egress] at h
  split at h
  next rule hd =>
    have hm := selected_rule_matches rules request rule hd
    have hf := selected_rule_matches_and_member rules request rule hd
    simp only [ruleMatches, Bool.and_eq_true, beq_iff_eq] at hm
    exact ⟨rule, hf.2, hm.1.1, hm.1.2⟩
  next => contradiction

/-- A selected namespace rule also has a visible, safe, prefix-matching path. -/
theorem namespace_needs_safe_path (rules : List Rule) (request : Request) (rule : Rule)
    (hs : rule.source = .repositoryNamespace) (h : decide rules request = some rule) :
    ∃ path, request.path = some path ∧ path.safe = true ∧ path.hasPrefix = true := by
  have hm := selected_rule_matches rules request rule h
  simp only [ruleMatches, Bool.and_eq_true] at hm
  simp only [pathMatches, hs] at hm
  cases hp : request.path with
  | none => simp [hp] at hm
  | some path =>
    exists path
    simp_all [Bool.and_eq_true]

/-- A required mirror with the same ecosystem (or no ecosystem) displaces a
public source, independently of the other rules. -/
theorem required_mirror_displaces (rules : List Rule) (rule mirror : Rule)
    (hr : publicSource rule.source = true)
    (hm : mirror.required = true)
    (hs : mirror.source = .internalMirror)
    (he : sameEcosystem mirror rule = true)
    (hin : mirror ∈ rules) : displaced rules rule = true := by
  rw [displaced, hr]
  simp only [Bool.true_and]
  apply List.any_eq_true.mpr
  refine ⟨mirror, hin, ?_⟩
  simp [hm, hs, he, requirable]

end BuildEgress
end SyrusModel
