/-!
# Accepting an insight creates its Job or memory once, and only when pending

An insight suggestion is accepted through its proposal
(`AgentInsights::Proposals::Base.for(suggestion).accept!`). A create-job
proposal locks the suggestion, re-checks `pending?`, creates the Job and
accepts in one transaction. A save-memory proposal created the memory
first, then accepted, and raised `ActiveRecord::Rollback` when that failed,
outside any transaction: a repeated accept, or one of a suggestion dismissed
meanwhile, left an extra memory behind and answered 500
(`before_orphan_memory`). It now does what create-job does.

Proved over every interleaving of two accepts (and a dismiss) from a pending
or dismissed suggestion: at most one Job or memory is created
(`at_most_one_effect`), none for a suggestion that was not pending when its
accept took the lock (`no_effect_unless_pending`), and an effect exists
exactly when the suggestion ends accepted (`effect_iff_accepted`).
-/

namespace AgentInsightsModel
namespace AcceptOnce

inductive St where | pending | accepted | dismissed deriving DecidableEq, Repr

structure S where
  st : St
  effects : Nat
  /-- An effect created while the suggestion was not pending. -/
  stray : Bool
  deriving DecidableEq, Repr

inductive Op where | accept | dismiss deriving DecidableEq, Repr

/-- One caller's whole request. `locked`: check, effect and accept are one
step under the lock (now); otherwise the effect is created first, then
accept is tried (before). -/
def act (locked : Bool) (s : S) : Op → S
  | .dismiss => if s.st == .pending then { s with st := .dismissed } else s
  | .accept =>
    if locked then
      if s.st == .pending then { s with st := .accepted, effects := s.effects + 1 } else s
    else
      let s' := { s with effects := s.effects + 1, stray := s.stray || s.st != .pending }
      if s.st == .pending then { s' with st := .accepted } else s'

def run (locked : Bool) (s : S) : List Op → S
  | [] => s
  | o :: os => run locked (act locked s o) os

def seqs : List (List Op) :=
  let ops := [Op.accept, .dismiss]
  [[]] ++ ops.map (fun a => [a]) ++ (ops.flatMap fun a => ops.map fun b => [a, b]) ++
    (ops.flatMap fun a => ops.flatMap fun b => ops.map fun c => [a, b, c])

def starts : List S := [⟨.pending, 0, false⟩, ⟨.dismissed, 0, false⟩]

theorem at_most_one_effect :
    starts.all (fun s => seqs.all fun os => (run true s os).effects ≤ 1) = true := by decide

theorem no_effect_unless_pending :
    starts.all (fun s => seqs.all fun os => !(run true s os).stray) = true := by decide

theorem effect_iff_accepted :
    starts.all (fun s => seqs.all fun os =>
      let r := run true s os
      (r.effects == 1) == (r.st == .accepted)) = true := by decide

theorem before_orphan_memory :
    (run false ⟨.dismissed, 0, false⟩ [.accept]).effects = 1 ∧
    (run false ⟨.pending, 0, false⟩ [.accept, .accept]).effects = 2 := by decide

end AcceptOnce
end AgentInsightsModel
