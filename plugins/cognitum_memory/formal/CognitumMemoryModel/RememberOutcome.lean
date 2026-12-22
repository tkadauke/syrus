/-!
# Syrus says "saved" only when Cognitum says so (F236)

`cognitum_write_memory` tells the user "Saved to Cognitum." only for the
status `saved` that `CognitumMemory::Client#normalize_remember` derives
from Cognitum's answer. Only structured fields decide it: the `status`
value (with its synonyms), or the `requires_confirmation`, `draft`, `saved`
and `rejected` flags. The message text is never read. An answer with no
recognised status is `unknown` ("Cognitum did not verify that the memory
was saved"), whatever its wording says. Before, a message such as "The
memory could not be saved." was parsed for save words and could be reported
as saved.

Proved over every kind of status value: the outcome is `saved` only for a
saved status (`saved_only_when_structured`), the tool's reply claims a save
only for `saved` (`reply_claims_save_only_when_saved`), and an absent or
unrecognised status is `unknown` (`unstructured_is_unknown`).
-/

namespace CognitumMemoryModel
namespace RememberOutcome

/-- The kind of structured status Cognitum's answer carries. -/
inductive Raw where | saved | pending | draft | rejected | absent | other
  deriving DecidableEq, Repr

inductive St where | saved | pending | drafted | rejected | unknown deriving DecidableEq, Repr

/-- `normalize_remember`: a structured status maps to its outcome; anything
else is `unknown`. -/
def classify : Raw → St
  | .saved => .saved
  | .pending => .pending
  | .draft => .drafted
  | .rejected => .rejected
  | .absent => .unknown
  | .other => .unknown

/-- The tool's reply claims a save. -/
def claimsSave : St → Bool | .saved => true | _ => false

def raws : List Raw := [.saved, .pending, .draft, .rejected, .absent, .other]

theorem saved_only_when_structured :
    raws.all (fun r => classify r != .saved || r == .saved) = true := by decide

theorem reply_claims_save_only_when_saved :
    raws.all (fun r => !claimsSave (classify r) || classify r == .saved) = true := by decide

theorem unstructured_is_unknown :
    classify .absent = .unknown ∧ classify .other = .unknown := by decide

end RememberOutcome
end CognitumMemoryModel
