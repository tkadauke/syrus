/-!
# Each achievement is unlocked once per owner, and an evaluation never
# loses one

`Achievements::Unlock.record!` looks up the (definition, owner) row,
returns it if present, else validates (including a uniqueness check) and
inserts. `achievements_unlocks (definition_key, owner_key)` is unique; an
insert that loses the race raises `RecordNotUnique`, rescued by returning
the winner's row. A racer whose validation runs after the winner committed
fails validation instead (`RecordInvalid`); its only caller,
`Achievements::Evaluation`, treats that as a skipped outcome, which is
correct here (the unlock exists) though it logs it as an invalid outcome.

Proved over every interleaving of two deliveries of one event, each a
look-up, a validation and an insert: exactly one unlock row exists
(`exactly_one_unlock`), exactly one delivery reports it as newly created
(`one_created`), and no delivery leaves the unlock missing
(`never_lost`). Without the unique index two rows would be possible
(`no_index_duplicates`).
-/

namespace AchievementsModel
namespace UnlockOnce

inductive Ev where | lookup (d : Fin 2) | validate (d : Fin 2) | insert (d : Fin 2) deriving DecidableEq, Repr

inductive Out where | pending | created | existing | invalid deriving DecidableEq, Repr

structure S where
  rows : Nat
  /-- Per delivery: done (found or failed) or still going. -/
  out : Fin 2 → Out

def upd (f : Fin 2 → Out) (i : Fin 2) (v : Out) : Fin 2 → Out := fun j => if j = i then v else f j

def step (indexed : Bool) (s : S) : Ev → S
  | .lookup d => if s.out d == .pending && s.rows > 0 then { s with out := upd s.out d .existing } else s
  | .validate d => if s.out d == .pending && s.rows > 0 then { s with out := upd s.out d .invalid } else s
  | .insert d =>
    if s.out d != .pending then s
    else if indexed && s.rows > 0 then { s with out := upd s.out d .existing }   -- RecordNotUnique → find
    else { s with rows := s.rows + 1, out := upd s.out d .created }

def run (indexed : Bool) (s : S) : List Ev → S
  | [] => s
  | e :: es => run indexed (step indexed s e) es

def merge : List Ev → List Ev → List (List Ev)
  | [], ys => [ys]
  | xs, [] => [xs]
  | x :: xs, y :: ys => (merge xs (y :: ys)).map (x :: ·) ++ (merge (x :: xs) ys).map (y :: ·)

def orders : List (List Ev) :=
  merge [.lookup 0, .validate 0, .insert 0] [.lookup 1, .validate 1, .insert 1]

def init : S := ⟨0, fun _ => .pending⟩

def createdCount (s : S) : Nat := (if s.out 0 == .created then 1 else 0) + (if s.out 1 == .created then 1 else 0)

theorem exactly_one_unlock : orders.all (fun es => (run true init es).rows == 1) = true := by native_decide
theorem one_created : orders.all (fun es => createdCount (run true init es) == 1) = true := by native_decide
theorem never_lost :
    orders.all (fun es => let r := run true init es; r.rows ≥ 1 && r.out 0 != .pending && r.out 1 != .pending) = true := by
  native_decide

theorem no_index_duplicates : orders.any (fun es => (run false init es).rows == 2) = true := by native_decide

end UnlockOnce
end AchievementsModel
