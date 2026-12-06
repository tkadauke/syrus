/-!
# Discord: a long reply splits into deliverable chunks (F235)

`Discord::PlatformAdapter#split_for_discord` cuts a reply longer than
Discord's 2000-character limit at the last newline inside the limit, or at
the limit. It took `rindex("\n")` as is, so a reply whose only newline in
the first chunk was its first character was cut at 0: the first chunk was
empty, Discord rejects an empty message, and `deliver`'s rescue dropped the
whole reply (`before_empty_chunk`). A newline at 0 now cuts at the limit,
as Telegram's splitter already did (`guard`).

A newline after leading whitespace still cut a blank first chunk (`" \n"`
then the rest posted `" "`, `before_blank_chunk`), which Discord rejects
just the same. A piece with no visible character is now dropped
(`dropBlank`); only the first piece can be blank, since every later one
starts after an `lstrip`.

Proved for every text of up to seven characters over a letter, a space and
a newline, with a limit of three: every chunk has a visible character and
is within the limit (`chunks_within_limit`), and no non-whitespace
character is lost or reordered (`no_visible_text_lost`).
-/

namespace DiscordModel
namespace Split

inductive C where | a | sp | nl deriving DecidableEq, Repr

def isWs : C → Bool | .a => false | _ => true

def lstrip : List C → List C
  | [] => []
  | c :: cs => if isWs c then lstrip cs else c :: cs

def lastNl (xs : List C) : Option Nat :=
  ((xs.zipIdx.filter fun (c, _) => c == .nl).map Prod.snd).getLast?

def visible (xs : List C) : List C := xs.filter (! isWs ·)

/-- A chunk Discord accepts: at least one visible character. -/
def notBlank (xs : List C) : Bool := xs.any (! isWs ·)

/-- `split_for_discord`'s loop; `guard` is the first fix (a newline at 0
cuts at the limit), `dropBlank` the second (a piece with no visible
character is not posted). -/
def split (guard dropBlank : Bool) (max : Nat) : Nat → List C → List (List C)
  | 0, _ => []
  | fuel + 1, xs =>
    if xs.length ≤ max then (if xs.isEmpty then [] else [xs])
    else
      let at_ := match lastNl (xs.take max) with
        | some i => if guard && i == 0 then max else i
        | none => max
      let piece := xs.take at_
      let rest := split guard dropBlank max fuel (lstrip (xs.drop at_))
      if dropBlank && !notBlank piece then rest else piece :: rest

def splitTop (guard dropBlank : Bool) (max : Nat) (xs : List C) : List (List C) :=
  if xs.length ≤ max then [xs] else split guard dropBlank max xs.length xs

def texts : Nat → List (List C)
  | 0 => [[]]
  | n + 1 => [] :: (texts n).flatMap fun t => [C.a, .sp, .nl].map (· :: t)

theorem chunks_within_limit :
    (texts 7).all (fun xs => xs.length ≤ 3 || (splitTop true true 3 xs).all (fun c => notBlank c && c.length ≤ 3)) = true := by
  native_decide

theorem no_visible_text_lost :
    (texts 7).all (fun xs => visible ((splitTop true true 3 xs).flatMap id) == visible xs) = true := by native_decide

theorem before_empty_chunk :
    (splitTop false false 3 [.nl, .a, .a, .a]).head? = some [] := by native_decide

theorem before_blank_chunk :
    (splitTop true false 3 [.sp, .nl, .a, .a]).head? = some [.sp] := by native_decide

end Split
end DiscordModel
