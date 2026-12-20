import DiscordModel.Split
import SyrusModel.Oracle.Protocol

/-!
# The discord decisions as oracle models (formal/ORACLE.md)

Served by `discord_oracle` (`DiscordModel.Oracle`). Each model's answer is
the model's own definition; `formal/regenerate-fixtures` writes
`plugins/discord/formal/fixtures/<name>.json`, which the specs under
`plugins/discord/spec/formal/` compare with the Ruby.
-/

namespace DiscordModel
namespace Conformance

open Lean SyrusModel.Oracle
open Split (C)

structure LinkingInput where invoke : Bool deriving ToJson, FromJson
structure LinkingOutput where platform : String deriving ToJson, FromJson

def discordLinking : Model :=
  Model.ofFn "discord_linking" .fixture (fun (_ : LinkingInput) => (⟨"discord"⟩ : LinkingOutput)) [⟨true⟩]

/-! ## `discord_split`: `Discord::PlatformAdapter#deliver` and `#split_for_discord` -/

/-- `DISCORD_MAX_CHARS`. The model is parametric in the limit; the oracle
answers at the code's limit, so no case needs the constant stubbed. -/
def discordMax : Nat := 2000

/-- `count` values from `seed`, each drawn by `draw`. -/
def sampleFrom {α : Type} (seed count : Nat) (draw : Rng → α × Rng) : List α :=
  (Rng.list (Rng.ofSeed seed) count draw).1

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
  /-- The limit the model splits at: always `DISCORD_MAX_CHARS`. -/
  max : Nat
  text : Runs
  deriving ToJson, FromJson

structure SplitOutput where
  /-- Each message `deliver` posts, in order. -/
  sent : List Runs
  deriving ToJson, FromJson

/-- What `deliver` posts for a text: nothing for a blank text (`blank?`: no
visible character), else `split_for_discord`'s chunks, the model's `splitTop`
with both fixes. -/
def deliverChunks (max : Nat) (xs : List C) : List (List C) :=
  if Split.visible xs == [] then [] else Split.splitTop true true max xs

def splitAnswer (i : SplitInput) : Except String SplitOutput := do
  unless i.max > 0 do throw "the limit must be positive"
  let xs ← decode i.text
  pure { sent := (deliverChunks i.max xs).map encode }

def textOf (parts : List (C × Nat)) : List C := parts.flatMap fun (c, n) => List.replicate n c

def caseOf (parts : List (C × Nat)) : SplitInput := ⟨discordMax, encode (textOf parts)⟩

/-- The boundaries: the limit exactly and one past it, the regression (a
newline at 0), a newline at the limit's last index and just past it, a
whitespace stretch across a cut, blank texts, a newline at 1, and lines
that fit two to a chunk. -/
def splitBoundaries : List SplitInput :=
  [ caseOf [],
    caseOf [(.a, discordMax)],
    caseOf [(.a, discordMax + 1)],
    caseOf [(.nl, 1), (.a, 2500)],
    caseOf [(.a, discordMax - 1), (.nl, 1), (.a, 10)],
    caseOf [(.a, discordMax), (.nl, 1), (.a, 10)],
    caseOf [(.a, 1000), (.sp, 1500), (.a, 1)],
    caseOf [(.sp, 2500)],
    caseOf [(.nl, discordMax + 1)],
    caseOf [(.sp, 1), (.nl, 1), (.a, 2500)],
    caseOf [(.a, 700), (.nl, 1), (.a, 700), (.nl, 1), (.a, 700), (.nl, 1), (.a, 700)] ]

/-- Up to twelve runs: half of them letters of up to 1,200, the rest one to
three spaces or newlines, so texts land on both sides of the limit and cuts
fall at newlines, inside words and inside whitespace. -/
def drawSplit (g : Rng) : SplitInput × Rng :=
  let (k, g) := g.below 12
  let (parts, g) := g.list (k + 1) fun g =>
    let (kind, g) := g.below 4
    let (n, g) := g.below (if kind < 2 then 1200 else 3)
    let c := if kind < 2 then C.a else if kind == 2 then .sp else .nl
    ((c, n + 1), g)
  (caseOf parts, g)

def discordSplit : Model :=
  { Model.ofPartial "discord_split" .sampled splitAnswer splitBoundaries with
    sample := fun seed count => (sampleFrom seed count drawSplit).map toJson
    committed := (1, 120) }

/-- The discord models, in fixture order. -/
def models : List Model := [discordSplit, discordLinking]

-- The regression: a newline at 0 no longer makes an empty first chunk.
#guard deliverChunks 3 [.nl, .a, .a, .a] == [[.nl, .a, .a], [.a]]
#guard deliverChunks 3 [.sp, .nl, .nl, .sp] == []
-- Whitespace before the first newline is not posted as a blank chunk.
#guard deliverChunks 3 [.sp, .nl, .a, .a] == [[.a, .a]]
#guard (decode (encode [.a, .a, .nl, .sp, .sp])).toOption == some [.a, .a, .nl, .sp, .sp]

/-- Every committed case answers, every posted chunk has a visible character
and is within the limit, and no visible character is lost: the model's theorems, at the
code's limit. A `def` taking `Unit`, so the oracle does not run it at
start-up; `#eval` below runs it at build time. -/
def check (_ : Unit) : Bool :=
  let inputs := splitBoundaries ++ sampleFrom 1 120 drawSplit
  inputs.length == 131 && inputs.all fun i =>
    match decode i.text with
    | .error _ => false
    | .ok xs =>
      let cs := deliverChunks i.max xs
      cs.all (fun c => Split.notBlank c && c.length ≤ i.max) &&
        Split.visible (cs.flatMap id) == Split.visible xs

#guard check ()

end Conformance
end DiscordModel
