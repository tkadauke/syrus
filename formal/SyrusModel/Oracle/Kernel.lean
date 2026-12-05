import SyrusModel.Kernel.Json
import SyrusModel.Oracle.Protocol

/-!
# `kernel.reconcile`: the kernel as an oracle model

For one canonical world (`SyrusModel.Kernel.Json`), the answer is:

* `schema_version` and `model_version`;
* `valid`: the executable validity check (`World.validB`, proved sound
  against `World.Valid` by `validB_sound`);
* `issues`: `World.diagnose`;
* `next_state`: `World.reconcile`;
* `next_state_issues`: issues left in the next state (always empty:
  `diagnose_reconcile`), emitted so a consumer can check the claim without
  trusting it.

A `simulator` model: its inputs are worlds exported from real records
(`WorkEngine::CanonicalWorld`), so it has no fixture.
-/

namespace SyrusModel
namespace Oracle

open Lean Kernel

def kernelSchemaVersion : Nat := 1
def kernelModelVersion : String := "kernel-0.2"

def kernelReport (w : World) : Json :=
  let next := w.reconcile
  Json.mkObj [
    ("schema_version", toJson kernelSchemaVersion),
    ("model_version", toJson kernelModelVersion),
    ("valid", toJson w.validB),
    ("issues", toJson w.diagnose),
    ("next_state", toJson next),
    ("next_state_issues", toJson next.diagnose)]

def kernelModel : Model where
  name := "kernel.reconcile"
  mode := .simulator
  answer j := do
    let w ← fromJson? (α := World) j
    pure (kernelReport w)

end Oracle
end SyrusModel
