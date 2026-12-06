/-!
# An operator's Stop sticks, even against a tick already under way

The plugin_runtime reconciler (`ManagedDriver#reconcile`) runs once a minute.
It reads the operator holds (`Holds.all`), then ensures every desired service
that is not held; ensuring starts a stopped container. The admin page's Stop
(`Controls#stop!`) holds the service, then stops it; Start (`#start!`)
releases the hold, then ensures it.

The tick read the holds once, before ensuring. A Stop landing between that
read and the ensure (hold, then stop) was undone by the ensure that followed,
and every later tick only re-reads a held service, so it stayed running for
good while the page showed it stopped (`before_stop_undone`). Now each ensure
re-checks the hold afterwards and stops the service if it is held
(`unless_held_since`). The re-check and its stop are two calls, and an
operator's Start can land between them, so the model takes them as two
steps (`tickCheck`, `tickStop`): a Start there is stopped again, which is
what the next tick repairs.

Proved over every interleaving of one tick with an operator Stop, Start,
Stop-then-Start or Start-then-Stop, from every starting state: once both are
done, a held service is not running (`held_is_stopped`), and after the next
tick an unheld service is running (`unheld_runs_after_next_tick`), so a Start
that the fix's stop overtook is repaired within a minute.

Not modelled: the runtime manager's own asynchronous pull, which may finish
after a Stop answered "not found"; that is the manager's contract.
-/

namespace PluginRuntimeModel
namespace OperatorHold

inductive Ev where
  /-- The tick reads the holds. -/
  | readHolds
  /-- The tick ensures the service, unless its read saw a hold. -/
  | tickEnsure
  /-- Now: the tick re-checks the hold (`Holds.held?`)... -/
  | tickCheck
  /-- ...and, in a separate call, stops a service the check found newly held.
  An operator's Start can land between the two. -/
  | tickStop
  /-- Stop: hold, then stop the container. -/
  | hold
  | stop
  /-- Start: release, then ensure. -/
  | release
  | startEnsure
  deriving DecidableEq, Repr

structure S where
  running : Bool
  held : Bool
  /-- What the tick's read of the holds saw. -/
  sawHeld : Option Bool
  /-- The tick's re-check found the service newly held; its stop is due. -/
  stopping : Bool
  deriving DecidableEq, Repr

def step (fixed : Bool) (s : S) : Ev → S
  | .readHolds => { s with sawHeld := some s.held }
  | .tickEnsure => if s.sawHeld == some false then { s with running := true } else s
  | .tickCheck =>
    if fixed && s.sawHeld == some false && s.held then { s with stopping := true } else s
  | .tickStop => if s.stopping then { s with running := false, stopping := false } else s
  | .hold => { s with held := true }
  | .stop => { s with running := false }
  | .release => { s with held := false }
  | .startEnsure => { s with running := true }

def run (fixed : Bool) (s : S) : List Ev → S
  | [] => s
  | e :: es => run fixed (step fixed s e) es

def merge : List Ev → List Ev → List (List Ev)
  | [], ys => [ys]
  | xs, [] => [xs]
  | x :: xs, y :: ys => (merge xs (y :: ys)).map (x :: ·) ++ (merge (x :: xs) ys).map (y :: ·)

def tick : List Ev := [.readHolds, .tickEnsure, .tickCheck, .tickStop]

def stopOp : List Ev := [.hold, .stop]
def startOp : List Ev := [.release, .startEnsure]

def operators : List (List Ev) := [stopOp, startOp, stopOp ++ startOp, startOp ++ stopOp]

def starts : List S :=
  [true, false].flatMap fun r => [true, false].map fun h => ⟨r, h, none, false⟩

/-- A state is settled when a held service is not running. -/
def settled (s : S) : Bool := !s.held || !s.running

/-- Every start, operator sequence and interleaving with one tick. -/
def outcomes (fixed : Bool) : List S :=
  starts.flatMap fun s0 => operators.flatMap fun ops => (merge tick ops).map (run fixed s0)

theorem held_is_stopped : (outcomes true).all settled = true := by native_decide

/-- One more tick on its own (the next minute). -/
def nextTick (s : S) : S := run true { s with sawHeld := none, stopping := false } tick

theorem unheld_runs_after_next_tick :
    (outcomes true).all (fun s => let s' := nextTick s; settled s' && (s'.held || s'.running)) = true := by
  native_decide

/-- Before: the tick read no hold, the operator held and stopped, and the
tick's ensure started the service again; the next tick sees the hold and
leaves it running. -/
theorem before_stop_undone :
    let s := run false ⟨true, false, none, false⟩ [.readHolds, .hold, .stop, .tickEnsure, .tickCheck, .tickStop]
    s.held = true ∧ s.running = true ∧ (run false { s with sawHeld := none } tick).running = true := by
  decide

end OperatorHold
end PluginRuntimeModel
