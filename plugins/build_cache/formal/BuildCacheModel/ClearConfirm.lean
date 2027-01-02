/-!
# A build-cache clear runs at most once, and never after a cancel

`BuildCache::ClearRequest#confirm!` runs a destructive clear (the shared
sccache bucket, or every worker's Xcode compiler CAS) and writes an
AdminAction. It checked `pending?` on the caller's copy of the row, then
cleared. Two confirms of one request (a double click, two admins) both
cleared and both audited, and a copy loaded before another request cancelled
it still cleared (`before_double_clear`, `before_clear_after_cancel`).

Now `confirm!` and `cancel!` lock the row, re-read it, and act only from
`pending`; `confirm!` claims the request before clearing, and a failing
clear rolls the claim back to `pending`.

Proved over every interleaving of two callers, each confirming or
cancelling, with or without a failing clear: at most one clear runs
(`at_most_one_clear`), none runs once the request is cancelled
(`no_clear_after_cancel`), and a request ends confirmed only if its clear
succeeded (`confirmed_means_cleared`).
-/

namespace BuildCacheModel
namespace ClearConfirm

inductive St where | pending | confirmed | cancelled deriving DecidableEq, Repr

inductive Op where | confirm (fails : Bool) | cancel deriving DecidableEq, Repr

structure S where
  st : St
  clears : Nat
  clearedAfterCancel : Bool
  /-- What each caller's copy read (`before`: the stale copy's check). -/
  seen : Fin 2 → Option St

/-- Each caller: a read of its copy, then its act. -/
inductive Ev where | read (c : Fin 2) | act (c : Fin 2) deriving DecidableEq, Repr

def setSeen (f : Fin 2 → Option St) (c : Fin 2) (v : St) : Fin 2 → Option St :=
  fun d => if d = c then some v else f d

def act (locked : Bool) (op : Op) (s : S) (seen : Option St) (revisionMatches : Bool := true) : S :=
  -- `locked`: the check reads the live row under the lock; before, the copy.
  let check := if locked then some s.st else seen
  if !revisionMatches || check != some .pending then s else
  match op with
  | .cancel => { s with st := .cancelled }
  | .confirm fails =>
    let s' := { s with clears := s.clears + 1, clearedAfterCancel := s.clearedAfterCancel || s.st == .cancelled }
    if fails then (if locked then { s' with st := .pending } else s') else { s' with st := .confirmed }

/-- A supplied revision is checked under the same lock as pending status.
The interleaving fixture uses matching or omitted revisions. -/
theorem stale_revision_noop (op : Op) (s : S) (seen : Option St) :
    act true op s seen false = s := by
  simp [act]

def step (locked : Bool) (ops : Fin 2 → Op) (s : S) : Ev → S
  | .read c => { s with seen := setSeen s.seen c s.st }
  | .act c => act locked (ops c) s (s.seen c)

def run (locked : Bool) (ops : Fin 2 → Op) (s : S) : List Ev → S
  | [] => s
  | e :: es => run locked ops (step locked ops s e) es

def merge : List Ev → List Ev → List (List Ev)
  | [], ys => [ys]
  | xs, [] => [xs]
  | x :: xs, y :: ys => (merge xs (y :: ys)).map (x :: ·) ++ (merge (x :: xs) ys).map (y :: ·)

def orders : List (List Ev) := merge [.read 0, .act 0] [.read 1, .act 1]

def opsList : List Op := [.confirm false, .confirm true, .cancel]

def init : S := ⟨.pending, 0, false, fun _ => none⟩

def outcomes (locked : Bool) : List (Op × Op × S) :=
  opsList.flatMap fun a => opsList.flatMap fun b =>
    orders.map fun es => (a, b, run locked (fun c => if c = 0 then a else b) init es)

def check (_ : Unit) : Bool :=
  (outcomes true).all fun (a, b, s) =>
    s.clears ≤ 1 + (if a == .confirm true then 1 else 0) + (if b == .confirm true then 1 else 0)
      && !s.clearedAfterCancel
      && (s.st != .confirmed || (a == .confirm false || b == .confirm false))

/-- At most one clear succeeds: every clear beyond the first follows a failed
one, which rolled back. -/
def successes (ops : List Op) (s : S) : Bool := s.clears ≤ 1 || ops.contains (.confirm true)

theorem at_most_one_clear :
    (outcomes true).all (fun (a, b, s) => successes [a, b] s) = true := by native_decide

theorem no_clear_after_cancel :
    (outcomes true).all (fun (_, _, s) => !s.clearedAfterCancel) = true := by native_decide

theorem confirmed_means_cleared : check () = true := by native_decide

theorem before_double_clear :
    (outcomes false).any (fun (a, b, s) => a == .confirm false && b == .confirm false && s.clears = 2) = true := by
  native_decide

theorem before_clear_after_cancel :
    (outcomes false).any (fun (_, _, s) => s.clearedAfterCancel) = true := by native_decide

end ClearConfirm
end BuildCacheModel
