import SyrusModel.Oracle.Protocol

/-!
# DOC-44 Phase 4: a rule's scope and constraints never match a broader invocation

DOC-44: "Scope normalization cannot broaden authority."

`Permissions::PolicyRule#match_status` matches a rule against an invocation:
same capability and operation (when the rule names them), every selector matched,
every constraint satisfied, and the invocation's normalized resource scope
`equal` to or `narrower` than the rule's (`ResourceScopeSchema#compare`
normalizes both sides and fails closed on any error). A rule with no resource
scope is family-wide; an allow that broad is capped separately by the
descriptor's breadth ceiling (`PolicyEvaluator`). A `string_prefix` constraint
compares whitespace tokens, not raw text.

Model: a scope is the set of resources it covers, `compare` is set inclusion.
Proved: a matching rule covers every resource of the invocation
(`match_within_scope`), and a token-prefix constraint matches only when the
rule's tokens are a prefix of the invocation's tokens, so `git commit` does not
match `git commitfoo` (`prefix_tokens`, `no_raw_text_prefix`). The guarantee
rests on each provider's normalize and compare callbacks being correct for
their scope type. No bug found.
-/

namespace SyrusModel
namespace ScopeMatching

/-- The cross-type branch of selectors_match?. The two possible directions
    are workflow to repository and repository to workflow. The caller checks
    that the context role is registered and the context has a repository.
    Other selector keys still require exact equality, represented by others.
    Same-type comparisons use equality directly. Scope and constraint checks
    can only reject additional candidates, so they are omitted here. -/
def peerMatch (repositoryRule registered others : Bool) (role expected actual repo : Nat)
    (bound : Option Nat) : Bool :=
  registered && others && expected == role && actual == role &&
    (!repositoryRule || bound.isSome) && (bound.isNone || bound == some repo)

theorem repository_peer_bound (registered others : Bool) (role expected actual repo : Nat)
    (bound : Option Nat)
    (h : peerMatch true registered others role expected actual repo bound = true) :
    expected = role ∧ actual = role ∧ bound = some repo := by
  cases bound <;> simp [peerMatch] at h ⊢
  exact ⟨h.1.1.2, h.1.2, h.2⟩

/-- A scope as the list of resources it covers. -/
abbrev Scope := List Nat

def within (inner outer : Scope) : Bool := inner.all (outer.contains ·)

/-- `match_status` for the scope part: no rule scope matches everything. -/
def scopeMatches (rule : Option Scope) (invocation : Scope) : Bool :=
  match rule with
  | none => true
  | some s => within invocation s

theorem match_within_scope (s : Scope) (inv : Scope) (h : scopeMatches (some s) inv = true) :
    ∀ r ∈ inv, r ∈ s := by
  intro r hr
  have := List.all_eq_true.mp h r hr
  simpa using this

/-- `token_prefix?` -/
def tokenPrefix (expected actual : List String) : Bool :=
  !expected.isEmpty && !actual.isEmpty && actual.take expected.length == expected

theorem prefix_tokens (e a : List String) (h : tokenPrefix e a = true) : e <+: a := by
  simp only [tokenPrefix, Bool.and_eq_true, Bool.not_eq_true', beq_iff_eq] at h
  rw [← h.2]
  exact List.take_prefix _ _

theorem no_raw_text_prefix : tokenPrefix ["git", "commit"] ["git", "commitfoo"] = false := by decide

namespace Oracle
open Lean SyrusModel.Oracle

structure Input where
  repository_rule : Bool
  registered : Bool
  expected_matches : Bool
  actual_matches : Bool
  context_repo : Bool
  binding : Nat
  deriving ToJson, FromJson

structure Output where matches_rule : Bool deriving ToJson

/-- Zero represents an absent rule binding, one the current repository,
    two a different repository. Both sides use role one for the runtime role. -/
def answer (i : Input) : Output :=
  ⟨i.context_repo && peerMatch i.repository_rule i.registered true 1
    (if i.expected_matches then 1 else 2) (if i.actual_matches then 1 else 2) 1
    (if i.binding == 0 then none else some i.binding)⟩

/-- All 96 combinations of the five Boolean inputs and three bindings. -/
def cases : List Input := [false, true].flatMap fun direction =>
  [false, true].flatMap fun registered =>
  [false, true].flatMap fun expected =>
  [false, true].flatMap fun actual =>
  [false, true].flatMap fun repo =>
  [0, 1, 2].map fun binding => ⟨direction, registered, expected, actual, repo, binding⟩

def model : Model := Model.ofFn "scope_matching" .fixture answer cases
#guard cases.length == 96

end Oracle
end ScopeMatching
end SyrusModel
