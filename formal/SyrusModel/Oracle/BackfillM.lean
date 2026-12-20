import SyrusModel.PasswordReset
import SyrusModel.Oracle.Protocol

/-!
# Password reset as an oracle model (formal/ORACLE.md)

`PasswordReset` is a property of interleavings: two resets presenting the same
token (each a resolve, then a locked re-check and write) and a validate. The
oracle fixes the interleaving. An input is one of the model's `orders`; the
answer is what each event observably did under the locked step
(`PasswordReset.step true`): a resolve saw a `valid` or `invalid` token, a
write `changed` the password, was `refused` by the locked re-check, or was
`skipped` because its resolve had already failed the request; a validate
answered `usable` or `invalid`. Also the number of password changes and
whether the token still resolves afterwards.

`fixture_answers_are_the_proofs` ties the answer to the theorems: every
fixture order changes the password at most once, and the token is dead after
a change.
-/

namespace SyrusModel
namespace Oracle
namespace PasswordResetOracle

open Lean
open PasswordReset

def evName : Ev → String
  | .resolve r => s!"resolve_{r.val}"
  | .write r => s!"write_{r.val}"
  | .validate => "validate"

def evTable : List (Ev × String) :=
  [.resolve 0, .resolve 1, .write 0, .write 1, .validate].map fun e => (e, evName e)

/-- What one event observably did, read off the state before and after it. -/
def outcome (before after : PasswordReset.S) : Ev → String
  | .resolve _ => if valid before then "valid" else "invalid"
  | .write r =>
    if !before.resolved r then "skipped"
    else if after.changes > before.changes then "changed" else "refused"
  | .validate => if valid before then "usable" else "invalid"

def outcomes (s : PasswordReset.S) : List Ev → List String
  | [] => []
  | e :: es => let s' := step true s e; outcome s s' e :: outcomes s' es

structure Input where
  /-- The interleaving, e.g. `resolve_0`, `write_1`, `validate`. -/
  events : List String
  deriving ToJson, FromJson

structure Output where
  /-- Per event: `valid`/`invalid` (resolve), `changed`/`refused`/`skipped`
  (write), `usable`/`invalid` (validate). -/
  outcomes : List String
  /-- How many times the password changed. -/
  changes : Nat
  /-- The token still resolves afterwards. -/
  token_valid : Bool
  deriving ToJson, FromJson

def answerEvents (es : List Ev) : Output :=
  let r := PasswordReset.run true init es
  { outcomes := outcomes init es, changes := r.changes, token_valid := valid r }

def answer (i : Input) : Except String Output := do
  let es ← i.events.mapM fun n => enumFromJson "event" evTable (toJson n)
  pure (answerEvents es)

def cases : List Input := orders.map fun es => ⟨es.map evName⟩

theorem fixture_answers_are_the_proofs :
    orders.all (fun es => let o := answerEvents es; o.changes ≤ 1 && (o.changes == 0 || !o.token_valid)) = true := by
  native_decide

#guard cases.length == 30
-- Both resolve before either writes: the first write wins, the second is
-- refused by the locked re-check.
#guard (answerEvents [.resolve 0, .resolve 1, .write 0, .validate, .write 1]).outcomes ==
  ["valid", "valid", "changed", "invalid", "refused"]
-- A reset that resolves after the other wrote fails at resolve and never writes.
#guard (answerEvents [.resolve 0, .write 0, .resolve 1, .write 1, .validate]).outcomes ==
  ["valid", "changed", "invalid", "skipped", "invalid"]

def model : Model := Model.ofPartial "password_reset" .fixture answer cases

end PasswordResetOracle

/-- The models of this module. -/
-- PasswordReset now has interleaving conformance against the real routes, so
-- it is no longer emitted as a fixture model. The oracle definitions remain
-- useful executable documentation for its read-only validation schedules.
def backfillMModels : List Model := []

#guard backfillMModels.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome

end Oracle
end SyrusModel
