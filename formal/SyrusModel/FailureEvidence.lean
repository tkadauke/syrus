/-!
# A decision is made from a Problem's code, retryability and provenance

Syrus classifies a failure where it is raised and hands handlers a structured
carrier (`Problem`): a code, evidence and a provenance (`Problem::PROVENANCES`,
`FailureProblems.declare`, `Problem#initialize`). `structured` means an exit
status, exception class, vendor field or declared code decided it;
`text_fallback` means a registered source adapter
(`FailureProblems::SourceParser`) had only text to read; `inferred` means a
consumer worked it out later.

What is proved: `Problem` here keeps its text-bearing evidence, and a handler
that decides from `Problem.view` (code, retryable, provenance) cannot be
influenced by that evidence (`handler_ignores_evidence`). A carrier built from
text is marked `textFallback`, and an unknown provenance name is refused.

What is NOT proved: that every Ruby handler goes through that view. The
architecture spec enforces the text-matching half (no text match outside a
registered source parser; no match on `failure_reason`, `reason` or
`execution_error`), not reads of `Problem#evidence`.
-/

namespace SyrusModel
namespace FailureEvidence

inductive Provenance where
  | structured
  | textFallback
  | inferred
  deriving DecidableEq, Repr

/-- `Problem.provenance_name`: the three registered names, nothing else. -/
def Provenance.ofName : String → Option Provenance
  | "structured" => some .structured
  | "text_fallback" => some .textFallback
  | "inferred" => some .inferred
  | _ => none

/-- One value in `Problem#evidence`. Evidence is an unrestricted hash in Ruby,
and the source parsers do put text in it (`error_line`, `network_error`,
`transport_error`, `connection_error`), so the model keeps text evidence. -/
inductive EvidenceValue where
  | fact (n : Nat)
  | text (s : String)

/-- `Problem`: a code, its evidence (which may carry text) and a provenance. -/
structure Problem where
  code : Nat
  retryable : Bool
  provenance : Provenance
  evidence : List (String × EvidenceValue)

/-- What a decision may use: `Problem#code`, `#retryable?`, `#provenance`.
It has no `String` field and no evidence. -/
structure DecisionView where
  code : Nat
  retryable : Bool
  provenance : Provenance
  deriving DecidableEq, Repr

def Problem.view (p : Problem) : DecisionView :=
  { code := p.code, retryable := p.retryable, provenance := p.provenance }

/-- A handler is a function of the decision view alone. PREMISE: this is the
discipline, not something the Ruby specs prove. `no_text_matched_outcomes_spec`
forbids text matching outside registered source parsers and forbids matching
the stored `failure_reason`/`reason`/`execution_error`; it does not forbid a
consumer reading `Problem#evidence` (for example `Judgment#error` reads
`evidence[:reason]`). Narrowing those reads is later children's work. -/
abbrev Handler (α : Type) := DecisionView → α

/-- Two problems with the same code, retryability and provenance get the same
decision from any handler, whatever their evidence (text included) says. -/
theorem handler_ignores_evidence {α : Type} (h : Handler α) (a b : Problem)
    (hc : a.code = b.code) (hr : a.retryable = b.retryable)
    (hp : a.provenance = b.provenance) : h a.view = h b.view := by
  simp [Problem.view, hc, hr, hp]

/-- In particular, differing text evidence cannot change a handler's answer. -/
theorem differing_text_evidence_same_decision {α : Type} (h : Handler α) (p : Problem)
    (e₁ e₂ : List (String × EvidenceValue)) :
    h ({ p with evidence := e₁ } : Problem).view = h ({ p with evidence := e₂ } : Problem).view :=
  rfl

/-- Headline: no handler reads text. A handler's input type, `DecisionView`, has
no `String` field, so whatever text the evidence carries, two problems with the
same view get the same decision. This is a corollary of `handler_ignores_evidence`;
that every Ruby handler goes through the view remains the assumption stated
above. -/
theorem no_handler_reads_text {α : Type} (h : Handler α) (a b : Problem)
    (hv : a.view = b.view) : h a.view = h b.view := by
  rw [hv]

/-- The carrier a source adapter builds from text it had to read. -/
def declareFromText (code : Nat) (retryable : Bool) (ev : List (String × EvidenceValue)) : Problem :=
  { code, retryable, provenance := .textFallback, evidence := ev }

/-- The carrier built from an exit status, class or declared code. -/
def declareStructured (code : Nat) (retryable : Bool) (ev : List (String × EvidenceValue)) : Problem :=
  { code, retryable, provenance := .structured, evidence := ev }

/-- A carrier built from text is marked as such. -/
theorem text_source_is_visible (code : Nat) (r : Bool) (ev) :
    (declareFromText code r ev).provenance = .textFallback := rfl

/-- A carrier built from structure is never marked as a text fallback. -/
theorem structured_source_is_not_fallback (code : Nat) (r : Bool) (ev) :
    (declareStructured code r ev).provenance ≠ .textFallback := by
  simp [declareStructured]

/-- The same code found two ways stays distinguishable. -/
theorem provenance_distinguishes_sources (code : Nat) (r : Bool) (ev) :
    (declareFromText code r ev).view ≠ (declareStructured code r ev).view := by
  simp [declareFromText, declareStructured, Problem.view]

theorem known_names_accepted :
    Provenance.ofName "structured" = some .structured ∧
    Provenance.ofName "text_fallback" = some .textFallback ∧
    Provenance.ofName "inferred" = some .inferred := by
  decide

theorem unknown_name_refused : Provenance.ofName "guessed" = none := by decide

/-- A transition to failed. A site that knows why declares its carrier; the
`fail` event fills in an `inferred` `application_error` for a site that did
not (`Workflow::FailureCarrier#ensure_failure_problem`,
`Step::FailureCarrier#ensure_failure_problem`). -/
def failTransition (appError : Nat) (declared : Option Problem) : Problem :=
  match declared with
  | some p => p
  | none => { code := appError, retryable := false, provenance := .inferred, evidence := [] }

/-- Headline: every fail transition ends with a typed carrier. A declared one
is kept untouched, and an undeclared one is marked `inferred`, so a backstop is
never mistaken for a classification made where the failure happened. PREMISE:
the Ruby `fail` events run that backstop before saving, and the architecture
spec (`fail_sites_carry_a_problem_spec`) enumerates the call sites; the Lean
model does not see the call sites themselves. -/
theorem every_fail_transition_typed (appError : Nat) (declared : Option Problem) :
    (∀ p, declared = some p → failTransition appError declared = p) ∧
    (declared = none → (failTransition appError declared).provenance = .inferred) := by
  cases declared <;> simp [failTransition]

/-- A raise site that knows why it failed (`fail_with!`, or an exception's
`declared_problem`) builds its carrier from the value it holds, so the carrier
is structured and keeps exactly the evidence the site passed. This is what
`Steps::Base#fail_with!`, `Steps::MergeTrainStep#rebuild_required!`,
`FailureProblems::Provider.for_code` and the `declared_problem` of
`WorkflowWorkspace::RequiredBranchUnavailable` do. PREMISE: each site passes a
code it chose, which `declared_problems_are_known_spec` checks is in the
vocabulary; the model does not see the sites. -/
theorem raise_site_declaration_is_structured (code : Nat) (r : Bool) (ev) :
    (declareStructured code r ev).provenance = .structured ∧
    (declareStructured code r ev).evidence = ev := ⟨rfl, rfl⟩

/-- A raise-site declaration and the same code read back from text differ only
in provenance, so moving a site from text to a declared code changes no
decision except through the provenance the handler can see. -/
theorem raise_site_replaces_text_fallback (code : Nat) (r : Bool) (ev) :
    (declareStructured code r ev).code = (declareFromText code r ev).code ∧
    (declareStructured code r ev).retryable = (declareFromText code r ev).retryable := ⟨rfl, rfl⟩


/-- `RunFailureClassifier.persist!`: the row a classification writes. `pruned`
means the RunDiagnostic that carried the declaration no longer exists, so the
re-derivation (`derived`) can only be inferred. A declared row (structured or
text_fallback) is kept untouched in that case
(`declared_survives_pruned_diagnostic?`); otherwise the derived answer wins. -/
def Provenance.declared : Provenance → Bool
  | .structured => true
  | .textFallback => true
  | .inferred => false

def persist (stored derived : Problem) (pruned : Bool) : Problem :=
  if stored.provenance.declared && derived.provenance = .inferred && pruned then stored else derived

/-- Headline (Z1): once the diagnostic is pruned, an inferred re-derivation
never downgrades a declared code. PREMISE: the Ruby guard reads `run_diagnostic.nil?`
for `pruned` and `record.declared?` for the stored provenance. -/
theorem declared_never_downgraded (stored derived : Problem)
    (hd : stored.provenance.declared = true) (hi : derived.provenance = .inferred) :
    persist stored derived true = stored := by
  simp [persist, hd, hi]

/-- A re-derivation that declares again still replaces the stored row. -/
theorem redeclaration_wins (stored derived : Problem) (hd : derived.provenance ≠ .inferred) :
    persist stored derived true = derived := by
  simp [persist, hd]

end FailureEvidence
end SyrusModel
