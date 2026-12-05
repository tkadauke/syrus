/-!
# approval_effect is honoured only when the tool's own card backs it (NY12, decided A; F218)

A tool marked `approval_effect` skips the generic "ask" request, because its
only mutation is creating the owner's confirmation card; policy still runs and
a deny still refuses it. For a core tool the flag comes from `McpToolRegistry`.
A plugin's tool-set definition could also set it, and nothing checked that the
tool really creates a card, so a plugin tool could declare it and run on "ask"
with no confirmation.

NY12: `AuthorizationSupport.approval_effect_backed?` honoured a plugin's flag
only when a pending action is registered under the tool's name. That check
asked only *whether* such a card exists, not whose it is (F218): a plugin
tool named after core's `approve_job` card, or after another plugin's card,
skipped the ask with no card of its own. Now the card must be the tool's own
plugin's (`PendingActions.owning_plugin`, where the card's class is defined,
against `PluginRegistry.plugin_name_for` of the tool's provider). The
Coworkers spawn tools register `spawn_coworker_chat` and `spawn_syrus_chat`
themselves, so they keep their single card.

Invariant: on "ask", a tool runs without a generic request only if its effect
is backed: a core tool, or a card its own plugin registers.
-/

namespace SyrusModel
namespace ApprovalEffectBacking

structure Tool where
  core : Bool
  claimsEffect : Bool
  /-- A pending action is registered under the tool's name. -/
  registeredCard : Bool
  /-- That card's class is defined by the tool's own plugin. -/
  ownCard : Bool
  deriving DecidableEq, Repr

/-- Originally: the claim alone. -/
def skipsBefore (t : Tool) : Bool := t.claimsEffect

/-- NY12, before F218: any registered card under the name. -/
def skipsAnyCard (t : Tool) : Bool := t.claimsEffect && (t.core || t.registeredCard)

/-- `approval_effect_backed?` now. -/
def skipsAfter (t : Tool) : Bool := t.claimsEffect && (t.core || (t.registeredCard && t.ownCard))

def backed (t : Tool) : Bool := t.core || (t.registeredCard && t.ownCard)

def tools : List Tool :=
  [true, false].flatMap fun c => [true, false].flatMap fun e => [true, false].flatMap fun r =>
    [true, false].map fun o => ⟨c, e, r, o⟩

/-- Originally: a plugin tool with a bare claim skipped the ask. -/
theorem before_bare_claim_skips :
    skipsBefore ⟨false, true, false, false⟩ = true ∧ backed ⟨false, true, false, false⟩ = false := by
  decide

/-- F218: a plugin tool named after a card it does not own skipped the ask. -/
theorem any_card_borrows :
    skipsAnyCard ⟨false, true, true, false⟩ = true ∧ backed ⟨false, true, true, false⟩ = false := by
  decide

/-- Now: the ask is skipped only for a backed effect. -/
theorem after_skip_implies_backed : ∀ t ∈ tools, skipsAfter t = true → backed t = true := by decide

/-- Now: every backed claim still skips, so the spawn tools keep one card. -/
theorem after_backed_claim_skips : ∀ t ∈ tools, t.claimsEffect = true → backed t = true → skipsAfter t = true := by
  decide

end ApprovalEffectBacking
end SyrusModel
