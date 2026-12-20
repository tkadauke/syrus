import TelegramModel.Delivery
import SyrusModel.Oracle.Protocol

/-!
# The telegram decisions as oracle models (formal/ORACLE.md)

Served by `telegram_oracle` (`TelegramModel.Oracle`). Each model's answer is
the model's own definition; `formal/regenerate-fixtures` writes
`plugins/telegram/formal/fixtures/<name>.json`, which the specs under
`plugins/telegram/spec/formal/` compare with the Ruby.
-/

namespace TelegramModel
namespace Conformance

open Lean SyrusModel.Oracle
open Delivery (C)

structure LinkingInput where invoke : Bool deriving ToJson, FromJson
structure LinkingOutput where platform : String deriving ToJson, FromJson

def telegramLinking : Model :=
  Model.ofFn "telegram_linking" .fixture (fun (_ : LinkingInput) => (⟨"telegram"⟩ : LinkingOutput)) [⟨true⟩]

/-! ## `telegram_delivery`: both halves of `Delivery`

One model file, so one oracle with two kinds of case. An input with
`events` is the inbound half: one interleaving of two deliveries of one
update (`Delivery.run` from no receipt), answered with the messages and turns
it leaves. An input with `text` is the outbound half: what
`Telegram::PlatformAdapter#deliver` posts for a text at `TELEGRAM_MAX_CHARS`. -/

/-- `TELEGRAM_MAX_CHARS`. The model is parametric in the limit; the oracle
answers at the code's limit, so no case needs the constant stubbed. -/
def telegramMax : Nat := 4096

/-- `count` values from `seed`, each drawn by `draw`. -/
def sampleFrom {α : Type} (seed count : Nat) (draw : Rng → α × Rng) : List α :=
  (Rng.list (Rng.ofSeed seed) count draw).1

/-! ### Inbound -/

structure EventJson where
  event : String
  delivery : Nat
  deriving ToJson, FromJson

structure InboundInput where
  events : List EventJson
  deriving ToJson, FromJson

structure InboundOutput where
  messages : Nat
  turns : Nat
  deriving ToJson, FromJson

def decodeEvent (e : EventJson) : Except String Delivery.Ev := do
  let d ← match e.delivery with
    | 0 => pure (0 : Fin 2)
    | 1 => pure 1
    | n => throw s!"delivery {n} is not 0 or 1"
  match e.event with
  | "claim" => pure (.claim d)
  | "create" => pure (.create d)
  | other => throw s!"unknown event {other.quote}"

def encodeEvent : Delivery.Ev → EventJson
  | .claim d => ⟨"claim", d.val⟩
  | .create d => ⟨"create", d.val⟩

def initial : Delivery.S := ⟨0, 0, 0, fun _ => none⟩

def inboundAnswer (i : InboundInput) : Except String InboundOutput := do
  let es ← i.events.mapM decodeEvent
  let r := Delivery.run initial es
  pure { messages := r.messages, turns := r.turns }

/-- The six interleavings the model's theorem is about. -/
def inboundCases : List InboundInput := Delivery.orders.map fun es => ⟨es.map encodeEvent⟩

/-! ### Outbound -/

def charTable : List (C × String) := [(.a, "a"), (.sp, "sp"), (.nl, "nl")]

/-- A text as runs `[char, count]`, so a text past the limit stays readable
in the fixture. -/
abbrev Runs := List (String × Nat)

def decode (runs : Runs) : Except String (List C) :=
  runs.foldlM (fun acc (name, n) => do
    let c ← enumFromJson "character" charTable (toJson name)
    pure (acc ++ List.replicate n c)) []

/-- Consecutive equal characters as one run. -/
def encode (xs : List C) : Runs :=
  let name := fun c => (charTable.find? (·.1 == c)).map (·.2) |>.getD "?"
  (xs.foldl (fun (acc : List (C × Nat)) c =>
    match acc with
    | (d, n) :: rest => if d == c then (d, n + 1) :: rest else (c, 1) :: acc
    | [] => [(c, 1)]) []).reverse.map fun (c, n) => (name c, n)

structure SplitInput where
  /-- The limit the model splits at: always `TELEGRAM_MAX_CHARS`. -/
  max : Nat
  text : Runs
  deriving ToJson, FromJson

structure SplitOutput where
  /-- Each message `deliver` posts, in order. -/
  sent : List Runs
  deriving ToJson, FromJson

/-- What `deliver` posts for a text: nothing for a blank text (`blank?`: no
visible character), else `split_for_telegram`'s chunks, the model's
`splitTop` with the blank-piece fix. -/
def deliverChunks (max : Nat) (xs : List C) : List (List C) :=
  if Delivery.visible xs == [] then [] else Delivery.splitTop true max xs

def splitAnswer (i : SplitInput) : Except String SplitOutput := do
  unless i.max > 0 do throw "the limit must be positive"
  let xs ← decode i.text
  pure { sent := (deliverChunks i.max xs).map encode }

def textOf (parts : List (C × Nat)) : List C := parts.flatMap fun (c, n) => List.replicate n c

def caseOf (parts : List (C × Nat)) : SplitInput := ⟨telegramMax, encode (textOf parts)⟩

/-- The boundaries: the limit exactly and one past it, a newline at 0, a
newline at the limit's last index and just past it, a whitespace stretch
across a cut, blank texts, a newline at 1, and lines that fit two to a
chunk. -/
def splitBoundaries : List SplitInput :=
  [ caseOf [],
    caseOf [(.a, telegramMax)],
    caseOf [(.a, telegramMax + 1)],
    caseOf [(.nl, 1), (.a, 5000)],
    caseOf [(.a, telegramMax - 1), (.nl, 1), (.a, 10)],
    caseOf [(.a, telegramMax), (.nl, 1), (.a, 10)],
    caseOf [(.a, 2000), (.sp, 3000), (.a, 1)],
    caseOf [(.sp, 5000)],
    caseOf [(.nl, telegramMax + 1)],
    caseOf [(.sp, 1), (.nl, 1), (.a, 5000)],
    caseOf [(.a, 1500), (.nl, 1), (.a, 1500), (.nl, 1), (.a, 1500), (.nl, 1), (.a, 1500)] ]

/-- Up to twelve runs: half of them letters of up to 2,400, the rest one to
three spaces or newlines, so texts land on both sides of the limit and cuts
fall at newlines, inside words and inside whitespace. -/
def drawSplit (g : Rng) : SplitInput × Rng :=
  let (k, g) := g.below 12
  let (parts, g) := g.list (k + 1) fun g =>
    let (kind, g) := g.below 4
    let (n, g) := g.below (if kind < 2 then 2400 else 3)
    let c := if kind < 2 then C.a else if kind == 2 then .sp else .nl
    ((c, n + 1), g)
  (caseOf parts, g)

/-! ### The model -/

def deliveryAnswer (j : Json) : Except String Json :=
  match j.getObjVal? "events" with
  | .ok _ => do
    let i : InboundInput ← fromJson? j
    pure (toJson (← inboundAnswer i))
  | .error _ => do
    let i : SplitInput ← fromJson? j
    pure (toJson (← splitAnswer i))

def telegramDelivery : Model where
  name := "telegram_delivery"
  mode := .sampled
  answer := deliveryAnswer
  cases := inboundCases.map toJson ++ splitBoundaries.map toJson
  sample seed count := (sampleFrom seed count drawSplit).map toJson
  committed := (1, 120)

/-- The telegram models, in fixture order. -/
def models : List Model := [telegramDelivery, telegramLinking]

#guard inboundCases.length == 6
#guard deliverChunks 3 [.nl, .a, .a, .a] == [[.nl, .a, .a], [.a]]
#guard deliverChunks 3 [.sp, .nl, .nl, .sp] == []
-- Whitespace before the first newline is not posted as a blank chunk.
#guard deliverChunks 3 [.sp, .nl, .a, .a] == [[.a, .a]]
#guard (decode (encode [.a, .a, .nl, .sp, .sp])).toOption == some [.a, .a, .nl, .sp, .sp]

/-- Every committed case answers; every interleaving leaves one message and
one turn (`one_message_per_update`); every posted chunk has a visible
character and is within the limit and no visible character is lost (the outbound theorems, at
the code's limit). A `def` taking `Unit`, so the oracle does not run it at
start-up. -/
def check (_ : Unit) : Bool :=
  let inputs := splitBoundaries ++ sampleFrom 1 120 drawSplit
  (telegramDelivery.fixtureCases telegramDelivery.fixtureInputs).toOption.isSome &&
  telegramDelivery.fixtureInputs.length == 137 &&
  inboundCases.all (fun i => (inboundAnswer i).toOption.map (fun o => o.messages == 1 && o.turns == 1) == some true) &&
  inputs.all fun i =>
    match decode i.text with
    | .error _ => false
    | .ok xs =>
      let cs := deliverChunks i.max xs
      cs.all (fun c => Delivery.notBlank c && c.length ≤ i.max) &&
        Delivery.visible (cs.flatMap id) == Delivery.visible xs

#guard check ()

end Conformance
end TelegramModel
