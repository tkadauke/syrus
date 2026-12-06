/-!
# Telegram: each inbound update becomes at most one chat message, and long
# replies split into deliverable chunks without losing text

**Inbound.** `Telegram::PollUpdatesJob#poll_once` processes each update and
advances the stored offset afterwards, so a crash or an overlapping poll can
process an update again. `InboundMessageRouter` keys a `ChatIngressReceipt`
on the platform, chat, sender and `update_id`; the receipts table is unique
on (sender, key), and the message is created under the receipt's lock only
if the receipt has none. Proved over every interleaving of two deliveries of
one update: one message, and at most one agent turn (`one_message_per_update`).

**Outbound.** `Telegram::PlatformAdapter#split_for_telegram` cuts a reply
longer than Telegram's limit at the last newline inside the limit (or at the
limit), dropping the whitespace that starts the next chunk, and posts no
piece without a visible character (whitespace before a first newline used
to post a blank first chunk, `before_blank_chunk`). Proved for every
text of up to seven characters over a three-character alphabet (letter,
space, newline) with a limit of three: every chunk has a visible character
and is within the limit (`chunks_within_limit`), and no non-whitespace character is lost
or reordered (`no_visible_text_lost`).
-/

namespace TelegramModel
namespace Delivery

/-! ## Inbound -/

structure S where
  receipts : Nat
  messages : Nat
  turns : Nat
  /-- Each delivery's view: none before it claims; `some true` if it created
  the receipt. -/
  claimed : Fin 2 → Option Bool

inductive Ev where | claim (d : Fin 2) | create (d : Fin 2) deriving DecidableEq, Repr

def upd (f : Fin 2 → Option Bool) (i : Fin 2) (v : Bool) : Fin 2 → Option Bool :=
  fun j => if j = i then some v else f j

/-- `claim_receipt!`: insert, or find the existing one (unique index).
`create`: under the receipt lock, create the message if it has none; only
the delivery that created the message triggers a turn. -/
def step (s : S) : Ev → S
  | .claim d => if s.receipts == 0 then { s with receipts := 1, claimed := upd s.claimed d true }
                else { s with claimed := upd s.claimed d false }
  | .create d => match s.claimed d with
    | none => s
    | some _ => if s.messages == 0 then { s with messages := 1, turns := s.turns + 1 } else s

def run (s : S) : List Ev → S
  | [] => s
  | e :: es => run (step s e) es

def merge : List Ev → List Ev → List (List Ev)
  | [], ys => [ys]
  | xs, [] => [xs]
  | x :: xs, y :: ys => (merge xs (y :: ys)).map (x :: ·) ++ (merge (x :: xs) ys).map (y :: ·)

def orders : List (List Ev) := merge [.claim 0, .create 0] [.claim 1, .create 1]

theorem one_message_per_update :
    orders.all (fun es => let r := run ⟨0, 0, 0, fun _ => none⟩ es; r.messages == 1 && r.turns == 1) = true := by
  native_decide

/-! ## Outbound splitting -/

inductive C where | a | sp | nl deriving DecidableEq, Repr

def isWs : C → Bool | .a => false | _ => true

def lstrip : List C → List C
  | [] => []
  | c :: cs => if isWs c then lstrip cs else c :: cs

/-- `rindex("\n")` in the first `max` characters. -/
def lastNl (xs : List C) : Option Nat :=
  ((xs.zipIdx.filter fun (c, _) => c == .nl).map Prod.snd).getLast?

def visible (xs : List C) : List C := xs.filter (! isWs ·)

/-- A chunk Telegram accepts: at least one visible character. -/
def notBlank (xs : List C) : Bool := xs.any (! isWs ·)

/-- `split_for_telegram`, with fuel. `dropBlank` is the fix: a piece with
no visible character (whitespace before the first newline) is not posted. -/
def split (dropBlank : Bool) (max : Nat) : Nat → List C → List (List C)
  | 0, _ => []
  | fuel + 1, xs =>
    if xs.length ≤ max then (if xs.isEmpty then [] else [xs])
    else
      let chunk := xs.take max
      let at_ := match lastNl chunk with
        | some i => if i > 0 then i else max
        | none => max
      let piece := xs.take at_
      let rest := split dropBlank max fuel (lstrip (xs.drop at_))
      if dropBlank && !notBlank piece then rest else piece :: rest

/-- The top level returns `[text]` when it fits, even if empty. -/
def splitTop (dropBlank : Bool) (max : Nat) (xs : List C) : List (List C) :=
  if xs.length ≤ max then [xs] else split dropBlank max xs.length xs

def texts : Nat → List (List C)
  | 0 => [[]]
  | n + 1 => [] :: (texts n).flatMap fun t => [C.a, .sp, .nl].map (· :: t)

def okChunks (xs : List C) : Bool :=
  let cs := splitTop true 3 xs
  xs.length ≤ 3 || cs.all (fun c => notBlank c && c.length ≤ 3)

theorem chunks_within_limit : (texts 7).all okChunks = true := by native_decide

theorem no_visible_text_lost :
    (texts 7).all (fun xs => visible ((splitTop true 3 xs).flatMap id) == visible xs) = true := by native_decide

/-- Before the fix a newline after leading whitespace cut a blank first
chunk, which Telegram rejects (and `deliver`'s rescue dropped the rest). -/
theorem before_blank_chunk :
    (splitTop false 3 [.sp, .nl, .a, .a]).head? = some [.sp] := by native_decide

end Delivery
end TelegramModel
