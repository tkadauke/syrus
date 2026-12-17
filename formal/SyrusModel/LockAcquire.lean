/-!
# Lock acquisition never succeeds without a lock row

`WorkUnit#ensure_active_locks!` and `WorkUnits::Launcher#create_lock!` insert a
`WorkUnitLock` and rely on the unique index on `active_lock_key`. On a
uniqueness violation they look up the owner; if the lookup finds none they
returned as if acquisition had succeeded. The lookup finds none exactly when the
owner released the key between our failed insert and the lookup — the key is
free, and we hold nothing. The unit then runs without the lock it needs, and a
third unit can take the key: `LockSafety.HoldsOwnLocks` breaks.

Fix: after a violation with no owner, retry the insert; if that also fails,
raise `LockConflict`.

Both methods also return without a lock on purpose when another owner holds
the key and the conflict is *excused* (`excused`):

* the owner is the same runtime (`same_runtime_lock_owner?`: this unit, or a
  unit on the same Workflow) — `ensure_active_locks!` only;
* the definition does not enforce lock conflicts
  (`lock_conflicts_enforced?` false);
* the key is an advisory `epic_feedback:` key (`create_lock!`'s
  `enforce_lock_conflict?`): sibling feedback Workflows queue behind it;
* the owner holds the non-blocking main-branch-repair repository lock;
* the definition materializes behind an active lock
  (`materialize_behind_active_lock?`, `create_lock!` only): the unit is
  created queued and acquires for real in `mark_running!` →
  `ensure_active_locks!`, which has no such excuse.

So "anything but acquisition is a conflict" no longer holds as stated
(`excused_returns_without_lock`); it holds whenever the conflict is not excused
(`new_strict`). What holds unconditionally (`new_sound`) is the property the fix
was for: a return without a lock always rests on a live other owner, never on a
free key.

The environment interleaves: the key is held by another unit, it may be
released at any point, and a third unit may take a free key.
-/

namespace SyrusModel
namespace LockAcquire

inductive Holder where | none | us | other deriving DecidableEq, Repr

/-- Result of an acquisition attempt. `excused`: returned without a lock
    because a live other owner's conflict is excused by policy. -/
inductive Res where | acquired | conflict | excused | silentNoLock deriving DecidableEq, Repr

/-- One insert attempt against the current holder. -/
def insert (h : Holder) : Option Holder := if h = .none then some .us else Option.none

/-- `releaseBetween`: the other owner releases right after our failed insert. -/
def acquireOld (h : Holder) (releaseBetween : Bool) : Holder × Res :=
  match insert h with
  | some h' => (h', .acquired)
  | none =>
    let h' := if releaseBetween then Holder.none else h
    if h' = .other then (h', .conflict) else (h', .silentNoLock)

/-- `excused`: a found other owner's conflict is excused (see header). -/
def acquireNew (excused : Bool) (h : Holder) (releaseBetween : Bool) : Holder × Res :=
  match insert h with
  | some h' => (h', .acquired)
  | none =>
    let h' := if releaseBetween then Holder.none else h
    if h' = .other then (h', if excused then .excused else .conflict)
    else match insert h' with
      | some h'' => (h'', .acquired)
      | none => (h', .conflict)

/-- "Acquired" means we hold the key; an excused return means another owner
    really holds it; never a silent return on a free key. -/
def sound (r : Holder × Res) : Bool :=
  match r.2 with
  | .acquired => r.1 = .us
  | .conflict => true
  | .excused => r.1 = .other
  | .silentNoLock => false

/-- The original property: acquired with the key, or a conflict. -/
def strict (r : Holder × Res) : Bool :=
  match r.2 with
  | .acquired => r.1 = .us
  | .conflict => true
  | _ => false

theorem old_silent_no_lock : acquireOld .other true = (.none, .silentNoLock) := by decide

theorem new_sound :
    [true, false].all (fun e => [Holder.none, .us, .other].all
      (fun h => [true, false].all fun b => sound (acquireNew e h b))) = true := by
  decide

/-- Without an excuse, the original property holds. -/
theorem new_strict :
    [Holder.none, .us, .other].all (fun h => [true, false].all fun b =>
      strict (acquireNew false h b)) = true := by
  decide

/-- Deliberate: an excused conflict returns without a lock row. -/
theorem excused_returns_without_lock :
    acquireNew true .other false = (.other, .excused) ∧
      strict (acquireNew true .other false) = false := by decide

end LockAcquire
end SyrusModel
