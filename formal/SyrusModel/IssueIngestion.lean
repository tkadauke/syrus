/-!
# Locked create-once protocol

An ingester snapshots existing records before creation. Re-checking the live
count under an ownership-row lock prevents overlapping ingesters from both
creating. GitHub and Linear source plugins specialize this shared protocol.
-/

namespace SyrusModel
namespace IssueIngestion

inductive Ev where
  | snapshot (p : Fin 2)
  | create (p : Fin 2)
  deriving DecidableEq, Repr

structure S where
  jobs : Nat
  seen : Fin 2 → Option Nat

def init : S := ⟨0, fun _ => none⟩

def setSeen (f : Fin 2 → Option Nat) (p : Fin 2) (v : Nat) : Fin 2 → Option Nat :=
  fun q => if q = p then some v else f q

def step (locked : Bool) (s : S) : Ev → S
  | .snapshot p => { s with seen := setSeen s.seen p s.jobs }
  | .create p =>
    match s.seen p with
    | none => s
    | some snap =>
      let isNew := if locked then s.jobs == 0 else snap == 0
      if isNew then { s with jobs := s.jobs + 1 } else s

def run (locked : Bool) (s : S) : List Ev → S
  | [] => s
  | e :: es => run locked (step locked s e) es

def interleavings : List (List Ev) :=
  let a : List Ev := [.snapshot 0, .create 0]
  let b : List Ev := [.snapshot 1, .create 1]
  let rec merge : List Ev → List Ev → List (List Ev)
    | [], ys => [ys]
    | xs, [] => [xs]
    | x :: xs, y :: ys => (merge xs (y :: ys)).map (x :: ·) ++ (merge (x :: xs) ys).map (y :: ·)
  merge a b

theorem six_interleavings : interleavings.length = 6 := by native_decide
theorem at_most_one_job : interleavings.all (fun es => (run true init es).jobs ≤ 1) = true := by native_decide
theorem issue_gets_a_job : interleavings.all (fun es => (run true init es).jobs = 1) = true := by native_decide
theorem before_duplicates : interleavings.any (fun es => (run false init es).jobs = 2) = true := by native_decide

end IssueIngestion
end SyrusModel
