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

/-- The inputs of the committed fixture. A `simulator` model has none: its
inputs come from real records. -/
def Model.fixtureInputs (m : Model) : List Json :=
  match m.mode with
  | .fixture => m.cases
  | .sampled => m.cases ++ m.sample m.committed.1 m.committed.2
  | .simulator => []

/-- A fixture document for these inputs. -/
def Model.fixture (m : Model) (inputs : List Json) : Except String Json := do
  let cases ← inputs.mapM fun input => do
    let output ← m.answer input
    pure (Json.mkObj [("input", input), ("output", output)])
  pure (Json.mkObj [("model", toJson m.name), ("mode", toJson m.mode), ("cases", Json.arr cases.toArray)])

def listing (models : List Model) : Json :=
  Json.mkObj [("models", Json.arr (models.map fun m =>
    Json.mkObj [("name", toJson m.name), ("mode", toJson m.mode)]).toArray)]

def usage : String :=
  "usage: <oracle> list | answer <model> | fixture <model> | sample <model> <seed> <count>"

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

private def printFixture (m : Model) : IO UInt32 :=
  if m.mode == .simulator then emitError s!"{m.name} is a simulator model and has no fixture" 1
  else emit (m.fixture m.fixtureInputs)

private def printSample (m : Model) (seed count : String) : IO UInt32 :=
  match seed.toNat?, count.toNat? with
  | some s, some c =>
    if m.mode == .sampled then emit (m.fixture (m.cases ++ m.sample s c))
    else emitError s!"{m.name} is not a sampled model" 1
  | _, _ => emitError usage 1

/-- The command line every package's oracle executable runs. Exit 0 on
success, 1 on a usage error or unknown model, 2 when the model rejects its
input. -/
def run (models : List Model) : List String → IO UInt32
  | ["list"] => emit (.ok (listing models))
  | ["answer", name] => withModel models name answerStdin
  | ["fixture", name] => withModel models name printFixture
  | ["sample", name, seed, count] => withModel models name (printSample · seed count)
  | _ => emitError usage 1

end Oracle
end SyrusModel
