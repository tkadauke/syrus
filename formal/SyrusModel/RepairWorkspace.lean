import SyrusModel.WorkspaceCheckoutSource

/-! A repair can expose a writable checkout only after copying the failed
tree or verifying the durable recovery point. The local tree observation
includes checking the storage identity on the worker that took the Run. -/

namespace SyrusModel.WorkspaceCheckoutSource

theorem repair_writable_iff (localTree snapshotComplete durableAvailable durableMatches : Bool) :
    repair localTree snapshotComplete durableAvailable durableMatches ≠ .unavailable ↔
      (localTree = true ∧ snapshotComplete = true) ∨
      (localTree = false ∧ durableAvailable = true ∧ durableMatches = true) := by
  cases localTree <;> cases snapshotComplete <;> cases durableAvailable <;>
    cases durableMatches <;> decide

end SyrusModel.WorkspaceCheckoutSource
