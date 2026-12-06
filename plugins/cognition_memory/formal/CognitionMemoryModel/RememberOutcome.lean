/-!
# Syrus says "saved" only when Cognition says so (F236)

`cognition_write_memory` tells the user "Saved to Cognition." only for the
status `saved` that `CognitionMemory::Client#normalize_remember` derives
from Cognition's answer. A structured status or flag decides when present.
Without one, the status is read from the message: confirmation wording is
pending, draft wording drafted, reject wording rejected, and "saved",
"stored", "remembered" or "created" counted as saved. That last rule ignored
negation, so "The memory could not be saved." was reported as saved
(`before_negated_save`). A negated message now reads as unknown ("Cognition
did not verify that the memory was saved").

Proved over every combination of message features (confirmation, draft,
reject, negation and save wording) with no structured status: the outcome
is `saved` only for save wording with no negation, rejection, draft or
confirmation wording (`saved_only_when_affirmed`), and the tool's reply
claims a save only for `saved` (`reply_claims_save_only_when_saved`).
-/

namespace CognitionMemoryModel
namespace RememberOutcome

structure Msg where
  confirm : Bool
  draft : Bool
  reject : Bool
  negation : Bool
  saveWord : Bool
  deriving DecidableEq, Repr

inductive St where | saved | pending | drafted | rejected | unknown deriving DecidableEq, Repr

/-- The message branch of `normalize_remember`; `fix` adds the negation
rule. (Ruby's "not saved"/"not stored" check is part of `reject`.) -/
def classify (fix : Bool) (m : Msg) : St :=
  if m.confirm then .pending
  else if m.draft then .drafted
  else if m.reject then .rejected
  else if fix && m.negation then .unknown
  else if m.saveWord then .saved
  else .unknown

/-- The tool's reply claims a save. -/
def claimsSave : St → Bool | .saved => true | _ => false

def bools : List Bool := [true, false]
def msgs : List Msg :=
  bools.flatMap fun a => bools.flatMap fun b => bools.flatMap fun c => bools.flatMap fun d => bools.map fun e => ⟨a, b, c, d, e⟩

theorem saved_only_when_affirmed :
    msgs.all (fun m => classify true m != .saved ||
      (m.saveWord && !m.negation && !m.reject && !m.draft && !m.confirm)) = true := by decide

theorem reply_claims_save_only_when_saved :
    msgs.all (fun m => !claimsSave (classify true m) || classify true m == .saved) = true := by decide

theorem before_negated_save :
    classify false ⟨false, false, false, true, true⟩ = .saved := by decide

end RememberOutcome
end CognitionMemoryModel
