import Lean.Data.Json

/-!
# The oracle protocol (formal/ORACLE.md, Part 2)

Every Lake package that checks conformance (core `formal/`, and each plugin's
`plugins/<name>/formal/`) builds one oracle executable. Each one runs
`SyrusModel.Oracle.run` over its own list of `Model`s, so they all share
one command line:

* `list`: every model's name and mode.
* `answer <name>`: one JSON input on stdin; prints `{"output": ...}`. A
  malformed input exits 2 with `{"error": ...}`.
* `answers <name>`: a JSON array of inputs on stdin; prints
  `{"outputs": [...]}`, one per input in order. A `simulator` spec collects
  every input it exported and asks once: a process start is the oracle's
  largest cost. A malformed input exits 2, naming its index.
* `fixture <name>`: the committed fixture, `{"model", "mode", "cases"}` with
  each case `{"input", "output"}`. Deterministic.
* `sample <name> <seed> <count>`: the same shape for another sample, to
  widen a `sampled` model's run locally.

A model's answer is the model's own definition run on decoded input, the
same definition its theorems are about.
-/

namespace SyrusModel
namespace Oracle

open Lean

/-- How a model's conformance is checked (formal/ORACLE.md, Part 1). Only the
modes an oracle serves; `none` and `pending` have no oracle model. -/
inductive Mode where
  | fixture
  | sampled
  | simulator
  deriving DecidableEq, Repr

def Mode.name : Mode → String
  | .fixture => "fixture"
  | .sampled => "sampled"
  | .simulator => "simulator"

instance : ToJson Mode := ⟨fun m => toJson m.name⟩

/-- SplitMix64: a small deterministic generator, so a committed sample is the
same on every machine and needs no dependency. -/
structure Rng where
  state : UInt64

namespace Rng

def ofSeed (seed : Nat) : Rng := ⟨seed.toUInt64⟩

def next (g : Rng) : UInt64 × Rng :=
  let s := g.state + 0x9E3779B97F4A7C15
  let z := (s ^^^ (s >>> 30)) * 0xBF58476D1CE4E5B9
  let z := (z ^^^ (z >>> 27)) * 0x94D049BB133111EB
  (z ^^^ (z >>> 31), ⟨s⟩)

/-- A number below `n` (0 when `n` is 0). -/
def below (g : Rng) (n : Nat) : Nat × Rng :=
  let (x, g) := g.next
  (if n == 0 then 0 else x.toNat % n, g)

def bool (g : Rng) : Bool × Rng :=
  let (x, g) := g.next
  (x &&& 1 == 1, g)

/-- `count` values drawn one after another. -/
def list {α : Type} (g : Rng) (count : Nat) (draw : Rng → α × Rng) : List α × Rng :=
  (List.range count).foldl (fun (acc, g) _ => let (a, g) := draw g; (acc ++ [a], g)) ([], g)

end Rng

/-- One model an oracle serves. -/
structure Model where
  name : String
  mode : Mode
  /-- The model's answer for one input. -/
  answer : Json → Except String Json
  /-- `fixture`: every input. `sampled`: the boundary cases. -/
  cases : List Json := []
  /-- `sampled`: `count` further inputs from `seed`. -/
  sample : (seed count : Nat) → List Json := fun _ _ => []
  /-- `sampled`: the seed and count the committed fixture uses. -/
  committed : Nat × Nat := (0, 0)

/-- A model from a typed function: inputs are decoded with `FromJson`, answers
encoded with `ToJson`. -/
def Model.ofFn {α β : Type} [FromJson α] [ToJson α] [ToJson β] (name : String) (mode : Mode) (f : α → β)
    (cases : List α := []) (sample : Nat → Nat → List α := fun _ _ => []) (committed : Nat × Nat := (0, 0)) :
    Model where
  name := name
  mode := mode
  answer j := do
    let a ← fromJson? j
    pure (toJson (f a))
  cases := cases.map toJson
  sample seed count := (sample seed count).map toJson
  committed := committed

/-- A model from a function that can reject a decodable input (an index out
of range, a plugin where core is not allowed). -/
def Model.ofPartial {α β : Type} [FromJson α] [ToJson α] [ToJson β] (name : String) (mode : Mode)
    (f : α → Except String β) (cases : List α := []) : Model where
  name := name
  mode := mode
  answer j := do
    let a ← fromJson? j
    let b ← f a
    pure (toJson b)
  cases := cases.map toJson

/-- JSON for a finite enumeration, as a table of names. -/
def enumToJson {α : Type} [BEq α] (table : List (α × String)) (a : α) : Json :=
  match table.find? (·.1 == a) with
  | some (_, name) => toJson name
  | none => Json.null

def enumFromJson {α : Type} (what : String) (table : List (α × String)) (j : Json) : Except String α := do
  let name ← j.getStr?
  match table.find? (·.2 == name) with
  | some (a, _) => pure a
  | none => throw s!"unknown {what} {name.quote}; known: {table.map (·.2)}"

/-- The inputs of the committed fixture. A `simulator` model has none: its
inputs come from real records. -/
def Model.fixtureInputs (m : Model) : List Json :=
  match m.mode with
  | .fixture => m.cases
  | .sampled => m.cases ++ m.sample m.committed.1 m.committed.2
  | .simulator => []

/-- One `{"input", "output"}` case per input. -/
def Model.fixtureCases (m : Model) (inputs : List Json) : Except String (List Json) :=
  inputs.mapM fun input => do
    let output ← m.answer input
    pure (Json.mkObj [("input", input), ("output", output)])

/-- The fixture document: `model`, `mode` and `cases`, one compact case per
line so a model change shows as a readable diff. -/
def Model.fixtureText (m : Model) (cases : List Json) : String :=
  let header := "{\"model\": " ++ (toJson m.name).compress ++ ", \"mode\": " ++ (toJson m.mode).compress ++ ", \"cases\": ["
  let body := ",\n".intercalate (cases.map fun c => "  " ++ c.compress)
  if cases.isEmpty then header ++ "]}\n" else header ++ "\n" ++ body ++ "\n]}\n"

def listing (models : List Model) : Json :=
  Json.mkObj [("models", Json.arr (models.map fun m =>
    Json.mkObj [("name", toJson m.name), ("mode", toJson m.mode)]).toArray)]

def usage : String :=
  "usage: <oracle> list | answer <model> | answers <model> | fixture <model> | sample <model> <seed> <count>"

private def emitError (message : String) (code : UInt32) : IO UInt32 := do
  IO.println (Json.mkObj [("error", toJson message)]).compress
  return code

private def emit (result : Except String Json) : IO UInt32 :=
  match result with
  | .ok json => do IO.println json.pretty; return 0
  | .error e => emitError e 2

private def withModel (models : List Model) (name : String) (k : Model → IO UInt32) : IO UInt32 :=
  match models.find? (·.name == name) with
  | some m => k m
  | none => emitError s!"unknown model {name}; known: {models.map (·.name)}" 1

private def answerStdin (m : Model) : IO UInt32 := do
  let input ← (← IO.getStdin).readToEnd
  emit (do
    let out ← Json.parse input >>= m.answer
    pure (Json.mkObj [("output", out)]))

private def answersStdin (m : Model) : IO UInt32 := do
  let input ← (← IO.getStdin).readToEnd
  emit (do
    let inputs ← Json.parse input >>= (·.getArr?)
    let outputs ← (List.range inputs.size).mapM fun k =>
      match m.answer inputs[k]! with
      | .ok out => pure out
      | .error e => throw s!"input {k}: {e}"
    pure (Json.mkObj [("outputs", Json.arr outputs.toArray)]))

private def emitFixture (m : Model) (inputs : List Json) : IO UInt32 :=
  match m.fixtureCases inputs with
  | .ok cases => do IO.print (m.fixtureText cases); return 0
  | .error e => emitError e 2

private def printFixture (m : Model) : IO UInt32 :=
  if m.mode == .simulator then emitError s!"{m.name} is a simulator model and has no fixture" 1
  else emitFixture m m.fixtureInputs

private def printSample (m : Model) (seed count : String) : IO UInt32 :=
  match seed.toNat?, count.toNat? with
  | some s, some c =>
    if m.mode == .sampled then emitFixture m (m.cases ++ m.sample s c)
    else emitError s!"{m.name} is not a sampled model" 1
  | _, _ => emitError usage 1

/-- The command line every package's oracle executable runs. Exit 0 on
success, 1 on a usage error or unknown model, 2 when the model rejects its
input. -/
def run (models : List Model) : List String → IO UInt32
  | ["list"] => emit (.ok (listing models))
  | ["answer", name] => withModel models name answerStdin
  | ["answers", name] => withModel models name answersStdin
  | ["fixture", name] => withModel models name printFixture
  | ["sample", name, seed, count] => withModel models name (printSample · seed count)
  | _ => emitError usage 1

end Oracle
end SyrusModel
