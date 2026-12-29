import SyrusModel.ProbeWait
import SyrusModel.Oracle.Protocol

/-!
# Conformance: the decision of a WAIT on a typed probe

One `fixture` model (formal/ORACLE.md). The answer is `ProbeWait.decide` on
decoded input; the fixture is every small input; the field names are the ones
`spec/formal/probe_wait_conformance_spec.rb` reads.

* `probe_wait`: a cap, whether the probe passed, and how long the wait has
  lasted. The answer is `hold`, `release` or `expire`.
-/

namespace SyrusModel
namespace Oracle

open Lean

structure ProbeWaitInput where
  /-- The wait's cap in seconds (`RepairLadder::WAIT_CAP`). -/
  cap : Nat
  /-- The probe's status is `passed`. -/
  passed : Bool
  /-- Seconds since the wait began. -/
  waited : Nat
  deriving ToJson, FromJson

structure ProbeWaitOutput where
  action : String
  deriving ToJson, FromJson

def probeWaitActionName : ProbeWait.Action → String
  | .hold => "hold"
  | .release => "release"
  | .expire => "expire"

def probeWaitAnswer (i : ProbeWaitInput) : Except String ProbeWaitOutput :=
  pure { action := probeWaitActionName (ProbeWait.decide i.cap i.passed i.waited) }

/-- Caps of one to four seconds, either probe status, a wait of zero to six seconds. -/
def probeWaitInputs : List ProbeWaitInput :=
  [1, 2, 3, 4].flatMap fun cap =>
    [true, false].flatMap fun passed =>
      (List.range 7).map fun waited => ⟨cap, passed, waited⟩

def probeWait : Model :=
  Model.ofPartial "probe_wait" .fixture probeWaitAnswer probeWaitInputs

#guard probeWaitInputs.length == 56
-- A passing probe always releases; a failing one holds only inside the cap.
#guard probeWaitInputs.all fun i =>
  ((probeWaitAnswer i).toOption.map fun o =>
    o.action == (if i.passed then "release" else if i.cap ≤ i.waited then "expire" else "hold")) == some true

/-- This module's models, in fixture order. -/
def probeWaitModels : List Model := [probeWait]

#guard probeWaitModels.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome

end Oracle
end SyrusModel
