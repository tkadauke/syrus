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
#guard (negation.fixtureCases negation.fixtureInputs).toOption == some [
  Json.mkObj [("input", true), ("output", false)],
  Json.mkObj [("input", false), ("output", true)]]

-- The fixture text is one case per line and parses back to the document.
#guard negation.fixtureText [Json.mkObj [("input", true), ("output", false)]] ==
  "{\"model\": \"negation\", \"mode\": \"fixture\", \"cases\": [\n  {\"input\":true,\"output\":false}\n]}\n"
#guard (Json.parse (negation.fixtureText [Json.mkObj [("input", true), ("output", false)], toJson 3])).toOption ==
  some (Json.mkObj [("model", "negation"), ("mode", "fixture"),
    ("cases", Json.arr #[Json.mkObj [("input", true), ("output", false)], toJson 3])])
#guard (Json.parse (negation.fixtureText [])).toOption ==
  some (Json.mkObj [("model", "negation"), ("mode", "fixture"), ("cases", Json.arr #[])])

-- Enumerations decode only their listed names.
private def colours : List (Bool × String) := [(true, "red"), (false, "blue")]
#guard enumToJson colours false == toJson "blue"
#guard (enumFromJson "colour" colours (toJson "red")).toOption == some true
#guard (enumFromJson "colour" colours (toJson "green")).toOption.isNone

-- A partial model rejects an input it cannot answer.
private def half : Model := Model.ofPartial "half" .fixture
  (fun n : Nat => if n % 2 == 0 then .ok (n / 2) else .error "odd") [0, 2]
#guard (half.answer (toJson 4)).toOption == some (toJson 2)
#guard (half.answer (toJson 3)).toOption.isNone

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
