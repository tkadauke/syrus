/-!
# A failure's handler input carries no text, and its provenance says how it was found

Syrus classifies a failure where it is raised and hands every handler a
structured carrier (`Problem`): a code, its evidence and a provenance.
Provenance is `structured` when an exit status, exception class, vendor error
field or a declared code decided it, `text_fallback` when a registered source
adapter (`FailureProblems::SourceParser`) had only text to read, and `inferred`
when a consumer worked it out later (`Problem::PROVENANCES`,
`FailureProblems.declare`, `Problem#initialize`).

This model states the rule the architecture spec
(`spec/architecture/no_text_matched_outcomes_spec.rb`) enforces on the code:

* `HandlerInput`, the only thing a handler receives, has no `String` field, so
  no handler can read the message. Two failures whose raw text differs but
  whose carriers agree are decided identically (`no_handler_reads_text`).
* Only the source side sees text, and a carrier built from it is marked
  `textFallback` (`text_source_is_visible`), so the fallback is visible and
  replaceable later.
* A provenance name outside the three is refused (`unknown_name_refused`),
  because `Problem#initialize` raises on it rather than defaulting.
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

/-- What every handler, ladder and repair decision receives. No `String`
field: the code is an index into `Problem::Kind`, the evidence is reduced to
the facts a decision may use. -/
structure HandlerInput where
  code : Nat
  retryable : Bool
  provenance : Provenance
  deriving DecidableEq, Repr

/-- A failure as it exists at its source: the raw text and the carrier built
from it. The text never leaves the source side. -/
structure Failure where
  text : String
  input : HandlerInput

/-- A handler is a function of the carrier alone. -/
abbrev Handler (α : Type) := HandlerInput → α

/-- The carrier a source adapter builds from text it had to read. -/
def declareFromText (code : Nat) (retryable : Bool) : HandlerInput :=
  { code, retryable, provenance := .textFallback }

/-- The carrier built from an exit status, class or declared code. -/
def declareStructured (code : Nat) (retryable : Bool) : HandlerInput :=
  { code, retryable, provenance := .structured }

/-- No handler reads text: failures with the same carrier get the same
answer, whatever their raw text says. -/
theorem no_handler_reads_text {α : Type} (h : Handler α) (a b : Failure)
    (same : a.input = b.input) : h a.input = h b.input := by
  rw [same]

/-- Even when the raw text differs. -/
theorem differing_text_same_decision {α : Type} (h : Handler α) (c : HandlerInput)
    (t₁ t₂ : String) :
    h ({ text := t₁, input := c } : Failure).input = h ({ text := t₂, input := c } : Failure).input :=
  rfl

/-- A carrier built from text is marked as such. -/
theorem text_source_is_visible (code : Nat) (r : Bool) :
    (declareFromText code r).provenance = .textFallback := rfl

/-- A carrier built from structure is never marked as a text fallback. -/
theorem structured_source_is_not_fallback (code : Nat) (r : Bool) :
    (declareStructured code r).provenance ≠ .textFallback := by
  simp [declareStructured]

/-- The same code found two ways stays distinguishable. -/
theorem provenance_distinguishes_sources (code : Nat) (r : Bool) :
    declareFromText code r ≠ declareStructured code r := by
  simp [declareFromText, declareStructured]

theorem known_names_accepted :
    Provenance.ofName "structured" = some .structured ∧
    Provenance.ofName "text_fallback" = some .textFallback ∧
    Provenance.ofName "inferred" = some .inferred := by
  decide

theorem unknown_name_refused : Provenance.ofName "guessed" = none := by decide

end FailureEvidence
end SyrusModel
