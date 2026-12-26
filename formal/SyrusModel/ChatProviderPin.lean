/-!
# A new chat pins only an explicit, usable routed, or default provider

Mirrors `ProviderRouting::ChatSelector#call`, `#routed_selection`, and
`#default_selection`. An explicit provider wins. Otherwise a routing rule may
pin a candidate only when the rule matches, is neither a hold nor a panel, the
candidate is available and is a registered chat provider, and an
account-specific candidate names an enabled account belonging to the chat's
user. Every other result, including a routing exception, is the user's default.

`ChatSelector#routed_selection` also checks `decision.held?` after it has
already rejected `resolution.held?`. The model abstracts away that second
guard because `AvailabilitySelector::Decision#held?` delegates to the same
`routing_resolution.held?`; therefore it is always false on every path that
reaches the decision guard. The earlier `hold` input models both observations
of that single routing-resolution state.

The suspected repository-rule account bug does not reproduce. Although such a
rule is owned and validated against the repository owner,
`AvailabilitySelector#select_account` resolves its `account_id` through the
chat user's `enabled_provider_accounts`. An account owned only by the
repository owner therefore exhausts that candidate, and `ChatSelector` uses
the default. `before_repository_account_from_another_user_falls_back` records that
case explicitly.
-/

namespace SyrusModel
namespace ChatProviderPin

inductive Provider where
  | claude
  | codex
  | nonChat
deriving DecidableEq, Repr

inductive Source where
  | explicit
  | routingRule
  | default
deriving DecidableEq, Repr

structure Input where
  explicit : Option Provider
  validContext : Bool
  matchingRule : Bool
  hold : Bool
  panel : Bool
  candidate : Provider
  candidateAvailable : Bool
  accountAllowed : Bool
  routingError : Bool
  defaultProvider : Provider
deriving DecidableEq, Repr

structure Selection where
  provider : Provider
  source : Source
deriving DecidableEq, Repr

def chatProvider : Provider → Bool
  | .claude | .codex => true
  | .nonChat => false

def routedUsable (i : Input) : Bool :=
  i.validContext && i.matchingRule && !i.hold && !i.panel &&
    i.candidateAvailable && i.accountAllowed && chatProvider i.candidate &&
    !i.routingError

def select (i : Input) : Selection :=
  match i.explicit with
  | some provider => ⟨provider, .explicit⟩
  | none =>
    if routedUsable i then ⟨i.candidate, .routingRule⟩
    else ⟨i.defaultProvider, .default⟩

theorem pin_is_explicit_usable_route_or_default (i : Input) :
    (i.explicit.isSome ∧ (select i).source = .explicit ∧
      (select i).provider = i.explicit.getD .claude) ∨
    (i.explicit.isNone ∧ routedUsable i ∧ (select i).source = .routingRule ∧
      (select i).provider = i.candidate) ∨
    (i.explicit.isNone ∧ !routedUsable i ∧ (select i).source = .default ∧
      (select i).provider = i.defaultProvider) := by
  cases h : i.explicit with
  | some provider => simp [select, h]
  | none =>
    simp only [select, h]
    by_cases usable : routedUsable i
    · simp [usable]
    · simp [usable]

theorem routing_error_never_blocks (i : Input) (h : i.routingError = true) :
    (select { i with explicit := none }).source = .default := by
  simp [select, routedUsable, h]

theorem before_repository_account_from_another_user_falls_back :
    select {
      explicit := none
      validContext := true
      matchingRule := true
      hold := false
      panel := false
      candidate := .claude
      candidateAvailable := true
      accountAllowed := false
      routingError := false
      defaultProvider := .codex
    } = ⟨.codex, .default⟩ := by
  decide

end ChatProviderPin
end SyrusModel
