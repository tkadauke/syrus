import SyrusModel.SourceSweep

/-!
# iOS source sweeping delegates to the core safety protocol

`Ios::RuntimeSessionProvider#sweep_orphaned_sources` delegates to the host's
`RuntimeSourceDelivery.sweep!`. A successful call therefore has exactly the
core model's result. A relay failure is rescued and leaves the worker source
unchanged, which is the empty schedule below. The plugin neither supplies a
live list nor performs deletion itself.
-/
namespace IosModel.SourceSweep

open SyrusModel.SourceSweep

/-- The provider's best-effort wrapper is either a completed core sweep or a
failed call that made no modeled transition. -/
def providerRun (s : State) : Option (List Op) -> State
  | some ops => run s ops
  | none => s

theorem provider_sweep_safe (s : State) (valid : Valid s) (result : Option (List Op)) :
    Safe (providerRun s result) := by
  cases result with
  | none => exact valid.1
  | some ops => exact every_schedule_safe s valid ops

end IosModel.SourceSweep
