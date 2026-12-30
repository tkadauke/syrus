/-!
# DOC-44 plugin host: a rename never broadens authority

DOC-44: "Permission upgrades and scope migrations cannot broaden authority
unless the expansion is explicit."

A plugin may rename a capability or operation (`…@v1` to `…@v2`) and list the
old identifier in `capability_aliases` or `operation_aliases`.
`CapabilityUpgradeValidator` accepts that as the same capability, with no
widening, so no migration is needed. Stored permission rules keep the
identifier they were written with. `PolicyRule#match_status` compared those
identifiers literally, so after the rename an operator's rule for `@v1` stopped
matching `@v2` invocations. A deny then fell through to the default, which can
be allow (`rename_turned_deny_into_allow`).

After the fix (`PolicyRule#match_status` and `CapabilityDescriptor#names_*`
honour aliases), a rename that lists the old identifier as an alias changes no
decision (`rename_preserves_decisions`): for every list of stored rules that
does not name the fresh identifier, and every role default, the matching set
is the same before and after, and `PolicyEvaluator#call` decides from the
matching set alone. A rule for an identifier the descriptor never had still
does not match (`foreign_rule_ignored`).

The rename holds selectors, constraints and resource comparisons fixed.
This includes workflow and repository roles matching for the same role
and repository. These checks use no identifier being renamed, so failures
exclude the same rules on both sides.

`evaluate` follows `PolicyEvaluator#call` over the matching rules: each layer
selects one rule (a deny first, then the most specific, then deny < ask <
allow); any selected deny wins (`any_deny_wins`); otherwise the innermost
layer's selected rule decides, capped by the most restrictive non-delegable
matching rule (`ceiling_caps`); with no matching rule, the role default. An
earlier version of this model used "deny over ask over allow across all
matching rules"; that was a simplification: an inner layer's allow overrides
an outer layer's ask unless the ask is non-delegable
(`innermost_overrides_outer_ask`). Left out: enforcement off, scope
normalization and match failures (fail closed to deny), over-broad allows
(dropped before selection), essential descriptors, and the coworker
unsafe-classification downgrade to ask.
-/

namespace SyrusModel
namespace RuleAliases

inductive Policy where
  | allow | ask | deny
deriving DecidableEq, Repr

structure Rule where
  ident : Nat
  policy : Policy
  /-- Index into `PolicyEvaluator::LAYERS`; larger is innermost. -/
  layer : Nat := 0
  /-- Specificity, larger is more specific (at most 9 here). -/
  spec : Nat := 0
  delegable : Bool := true
deriving DecidableEq, Repr

/-- The descriptor an invocation is evaluated against. -/
structure Descriptor where
  canonical : Nat
  aliases : List Nat
deriving DecidableEq, Repr

def matchesBefore (d : Descriptor) (r : Rule) : Bool := r.ident == d.canonical

def matchesAfter (d : Descriptor) (r : Rule) : Bool := r.ident == d.canonical || d.aliases.contains r.ident

/-- `POLICY_RANK`. -/
def rank : Policy → Nat | .deny => 0 | .ask => 1 | .allow => 2

/-- `select_rule`'s sort key: a deny first, then most specific, then rank. -/
def key (r : Rule) : Nat := (if r.policy == .deny then 0 else 100) + (9 - r.spec) * 10 + rank r.policy

def pick (acc : Option Rule) (r : Rule) : Option Rule :=
  match acc with
  | none => some r
  | some a => if key r < key a then some r else some a

def selectIn (rs : List Rule) : Option Rule := rs.foldl pick none

/-- The most restrictive non-delegable matching policy (`select_ceiling`). -/
def ceiling (ms : List Rule) : Option Policy :=
  (ms.filter (!·.delegable)).foldl (fun acc r => match acc with
    | none => some r.policy
    | some p => if rank r.policy < rank p then some r.policy else some p) none

/-- `PolicyEvaluator#call` over the matching rules `ms`. -/
def evaluate (dflt : Policy) (ms : List Rule) : Policy :=
  let top := ms.foldl (fun m r => max m r.layer) 0
  let selected := (List.range (top + 1)).filterMap fun l => selectIn (ms.filter (·.layer == l))
  if selected.any (·.policy == .deny) then .deny
  else match selected.getLast? with
    | none => dflt
    | some eff => match ceiling ms with
      | some c => if rank c < rank eff.policy then c else eff.policy
      | none => eff.policy

def decide' (hits : Rule → Bool) (dflt : Policy) (rules : List Rule) : Policy :=
  evaluate dflt (rules.filter hits)

/-- Before the rename the operation is `0`; after, it is `1` with alias `0`.
    Identifier `2` belongs to some other operation. Rules stored before the
    rename cannot name `1`: it is fresh, and the validator forbids reusing a
    retired identifier. Holds for every rule list and every evaluator that
    decides from the matching set. -/
theorem rename_preserves_decisions (rs : List Rule) (hfresh : ∀ r ∈ rs, r.ident ≠ 1)
    (dflt : Policy) :
    decide' (matchesAfter ⟨1, [0]⟩) dflt rs = decide' (matchesBefore ⟨0, []⟩) dflt rs := by
  unfold decide'
  congr 1
  apply List.filter_congr
  intro r hr
  have h1 : (r.ident == 1) = false := by simpa using hfresh r hr
  simp only [matchesAfter, matchesBefore, h1, Bool.false_or, List.contains_cons,
    List.contains_nil, Bool.or_false]

/-- Before the fix: a stored deny for `@v1` stops applying to `@v2`, and the
    allow default decides. -/
theorem rename_turned_deny_into_allow :
    decide' (matchesBefore ⟨0, []⟩) .allow [{ ident := 0, policy := .deny }] = .deny ∧
      decide' (matchesBefore ⟨1, [0]⟩) .allow [{ ident := 0, policy := .deny }] = .allow := by
  decide

theorem foreign_rule_ignored :
    decide' (matchesAfter ⟨1, [0]⟩) .allow [{ ident := 2, policy := .deny }] = .allow := by
  decide

/-! Evaluator properties, checked over every matching list of up to three
    rules across two layers, two specificities, both delegabilities and every
    policy, and every role default. -/

def policies : List Policy := [.allow, .ask, .deny]

def evalRules : List Rule :=
  policies.flatMap fun p => [0, 1].flatMap fun l => [0, 1].flatMap fun s =>
    [true, false].map fun d => { ident := 0, policy := p, layer := l, spec := s, delegable := d }

def ruleLists : Nat → List (List Rule)
  | 0 => [[]]
  | k + 1 => [] :: (ruleLists k).flatMap (fun rs => evalRules.map (fun r => r :: rs))

/-- Any matching deny, in any layer, decides. -/
theorem any_deny_wins :
    (ruleLists 3).all (fun ms => policies.all fun dflt =>
      !ms.any (·.policy == .deny) || evaluate dflt ms == .deny) = true := by native_decide

/-- No matching non-delegable rule is exceeded: the decision is never
    more permissive than any matching non-delegable rule. -/
theorem ceiling_caps :
    (ruleLists 3).all (fun ms => policies.all fun dflt =>
      ms.all fun r => r.delegable || rank (evaluate dflt ms) ≤ rank r.policy) = true := by native_decide

/-- With no matching rule the role default decides. -/
theorem no_match_default (dflt : Policy) : evaluate dflt [] = dflt := by
  cases dflt <;> rfl

/-- The old "deny over ask over allow" was a simplification: an inner
    layer's allow overrides an outer layer's ask, unless that ask is
    non-delegable. -/
theorem innermost_overrides_outer_ask :
    evaluate .deny [{ ident := 0, policy := .ask, layer := 0 },
      { ident := 0, policy := .allow, layer := 1 }] = .allow ∧
    evaluate .deny [{ ident := 0, policy := .ask, layer := 0, delegable := false },
      { ident := 0, policy := .allow, layer := 1 }] = .ask := by decide

end RuleAliases
end SyrusModel
