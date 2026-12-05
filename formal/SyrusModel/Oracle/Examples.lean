import SyrusModel.Oracle.Protocol

/-!
# Checks on the oracle protocol

Evaluated when the library builds, so `lake build` fails if the generator or
the fixture shape changes.
-/

namespace SyrusModel
namespace Oracle

open Lean

-- SplitMix64's published reference outputs for seed 0. A committed sample
-- depends on these, so a change to the generator must fail the build.
#guard
  let (a, g) := (Rng.ofSeed 0).next
  let (b, g) := g.next
  let (c, _) := g.next
  (a, b, c) == (0xE220A8397B1DCDAF, 0x6E789E6AA1B965F4, 0x06C45D188009454F)

#guard ((Rng.ofSeed 7).below 0).1 == 0
#guard ((Rng.list (Rng.ofSeed 42) 50 (·.below 6)).1.all (· < 6))
#guard (Rng.list (Rng.ofSeed 42) 5 Rng.bool).1 == (Rng.list (Rng.ofSeed 42) 5 Rng.bool).1

/-- A toy model: negation over every Bool. -/
private def negation : Model := Model.ofFn "negation" .fixture (fun b : Bool => !b) [true, false]

#guard (negation.answer (toJson true)).toOption == some (toJson false)
#guard (negation.answer (toJson "x")).toOption.isNone
#guard (negation.fixture negation.fixtureInputs).toOption == some (Json.mkObj [
  ("model", "negation"), ("mode", "fixture"),
  ("cases", Json.arr #[
    Json.mkObj [("input", true), ("output", false)],
    Json.mkObj [("input", false), ("output", true)]])])

/-- A sampled model's committed fixture is its boundary cases, then the
committed sample. -/
private def sampledSquare : Model :=
  Model.ofFn "square" .sampled (fun n : Nat => n * n) [0]
    (fun seed count => (Rng.list (Rng.ofSeed seed) count (·.below 10)).1) (3, 4)

#guard sampledSquare.fixtureInputs.length == 5
#guard sampledSquare.fixtureInputs.head? == some (toJson 0)
#guard sampledSquare.fixtureInputs == sampledSquare.fixtureInputs

-- A simulator model has no fixture inputs.
#guard ({ name := "sim", mode := .simulator, answer := pure, cases := [toJson 1] } : Model).fixtureInputs.isEmpty

end Oracle
end SyrusModel
