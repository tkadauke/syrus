/-!
# Comparison classifier safety

Mirrors the comparison subset classifier and the runner's `test`. Values are
the conformance grid's null, numbers, strings, arrays and objects; `missing`
is represented by `Observation.found = false`.

The old classifier treated `not_equals` as covered by `exists`. The named
counterexample below preserves that bug: the runner accepts a missing path for
`not_equals`, although `exists` rejects it. The fixed classifier no longer
claims that coverage.
-/

namespace MonitorsModel
namespace ComparisonSafety

inductive Value where
  | null | zero | one | x | xy | emptyArray | xArray | emptyObject | xObject
  deriving DecidableEq, Repr

inductive Dimension where | value | length deriving DecidableEq, Repr

inductive Comparison where
  | equals (expected : Value)
  | notEquals (expected : Value)
  | contains (expected : Value)
  | exists | missing
  | interval (dimension : Dimension) (low : Int) (lowInclusive : Bool)
      (high : Int) (highInclusive : Bool)
  deriving DecidableEq, Repr

structure Observation where
  found : Bool
  value : Value
  deriving DecidableEq, Repr

def number : Value → Option Int
  | .zero => some 0 | .one => some 1 | _ => none

def length : Value → Option Int
  | .x => some 1 | .xy => some 2 | .emptyArray => some 0 | .xArray => some 1
  | .emptyObject => some 0 | .xObject => some 1 | _ => none

def contains : Value → Value → Bool
  | .x, .x | .xy, .x | .xy, .xy | .xArray, .x => true
  | _, _ => false

def inInterval (n low : Int) (lowInclusive : Bool) (high : Int) (highInclusive : Bool) : Bool :=
  (n > low || (n == low && lowInclusive)) && (n < high || (n == high && highInclusive))

/-- `runner/lib/compare.mjs#test`. -/
def test (comparison : Comparison) (observation : Observation) : Bool :=
  match comparison with
  | .exists => observation.found
  | .missing => !observation.found
  | .notEquals expected => !observation.found || observation.value != expected
  | .equals expected => observation.found && observation.value == expected
  | .contains expected => observation.found && contains observation.value expected
  | .interval dimension low li high hi =>
      observation.found && match (if dimension == .value then number observation.value else length observation.value) with
        | some n => inInterval n low li high hi
        | none => false

def coversEquals : Comparison → Value → Bool
  | .equals expected, value => value == expected
  | .notEquals expected, value => value != expected
  | .contains expected, value => contains value expected
  | .exists, _ => true
  | .interval .value low li high hi, value => (number value).any (inInterval · low li high hi)
  | _, _ => false

def coversNotEquals : Comparison → Value → Bool
  | .notEquals expected, value => value == expected
  | _, _ => false

/-- The pre-fix `Exists#covers_not_equals?` behaviour. -/
def oldCoversNotEquals : Comparison → Value → Bool
  | .exists, _ => true
  | comparison, value => coversNotEquals comparison value

def coversContains : Comparison → Value → Bool
  | .contains expected, value => expected == value || contains value expected
  | .exists, _ => true
  | _, _ => false

def coversInterval : Comparison → Dimension → Int → Bool → Int → Bool → Bool
  | .exists, _, _, _, _, _ => true
  | .interval dimension low li high hi, otherDimension, otherLow, otherLi, otherHigh, otherHi =>
      dimension == otherDimension &&
      (low < otherLow || (low == otherLow && (li || !otherLi))) &&
      (high > otherHigh || (high == otherHigh && (hi || !otherHi)))
  | _, _, _, _, _, _ => false

def subsetOfWith (notEqualsCoverage : Comparison → Value → Bool) : Comparison → Comparison → Bool
  | .equals value, old => coversEquals old value
  | .notEquals value, old => notEqualsCoverage old value
  | .contains value, old => coversContains old value
  | .exists, .exists => true
  | .missing, .missing => true
  | .interval dimension low li high hi, old => coversInterval old dimension low li high hi
  | _, _ => false

/-- `Comparison.relaxed?` after the fix. -/
def relaxed (old new : Comparison) : Bool := !subsetOfWith coversNotEquals new old

def oldRelaxed (old new : Comparison) : Bool := !subsetOfWith oldCoversNotEquals new old

def values : List Value := [.null, .zero, .one, .x, .xy, .emptyArray, .xArray, .emptyObject, .xObject]

def comparisons : List Comparison :=
  (values.flatMap fun value => [.equals value, .notEquals value]) ++
  [.contains .zero, .contains .one, .contains .x, .contains .xy] ++
  [.exists, .missing,
   .interval .value 0 true 1 true,
   .interval .value 0 true 0 true, .interval .value 1 true 1 true,
   .interval .value 0 true 2 false, .interval .value 0 false 2 false,
   .interval .value (-2) false 0 true, .interval .value (-2) false 0 false,
   .interval .length (-2) false 1 true,
   .interval .length 0 true 0 true, .interval .length 1 true 1 true,
   .interval .length 0 true 3 false, .interval .length 0 false 3 false,
   .interval .length (-2) false 0 true, .interval .length (-2) false 0 false]

def observations : List Observation :=
  [⟨false, .null⟩] ++ values.map (⟨true, ·⟩)

/-- The suspected pre-fix bug is real. -/
theorem before_exists_to_not_equals_accepts_missing :
    oldRelaxed .exists (.notEquals .x) = false ∧
    test (.notEquals .x) ⟨false, .null⟩ = true ∧ test .exists ⟨false, .null⟩ = false := by
  decide

/--
On the complete conformance grid, a non-loosening change accepts no new
observation. The finite `native_decide` search checks all 38 × 38 comparison
pairs against 10 observations, for a bound of 14,440 triples.
-/
theorem non_loosening_accepts_no_more :
    comparisons.all fun old => comparisons.all fun new => observations.all fun observation =>
      relaxed old new || !test new observation || test old observation := by
  native_decide

end ComparisonSafety
end MonitorsModel
