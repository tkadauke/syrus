import SyrusModel.WorkspaceCheckoutSource

/-! First setup of a confirmed failed-tree repair under the preparation lock.
An unexpected destination, invalid source, busy source lock or invalid local
checkout blocks selection even if a durable alternative exists. A cleaned,
missing or off-storage tree counts as absent. Copy errors count as incomplete.
Recovery supplies availability after checking lineage and recorded PR identity.
The fetched SHA must match. This models permission to install the staged tree,
assuming truthful filesystem and Git observations. Rename, artifact persistence
and later setup are outside this decision, as are confirmation, queue selection,
prompting and publication. Their callers are mirrored to detect integration drift
and exercised separately in Ruby. -/

namespace SyrusModel.WorkspaceCheckoutSource

/-- Exhausts all 32 assignments of the five Boolean observations. -/
theorem repair_writable_iff (blocked localTree snapshotComplete durableAvailable durableMatches : Bool) :
    repair blocked localTree snapshotComplete durableAvailable durableMatches ≠ .unavailable ↔
      blocked = false ∧ ((localTree = true ∧ snapshotComplete = true) ∨
      (localTree = false ∧ durableAvailable = true ∧ durableMatches = true)) := by
  cases blocked <;> cases localTree <;> cases snapshotComplete <;> cases durableAvailable <;>
    cases durableMatches <;> decide

end SyrusModel.WorkspaceCheckoutSource
