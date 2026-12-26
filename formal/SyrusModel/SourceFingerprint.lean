/-!
# Reported source fingerprints describe the installed tree

`SourceStore#install!` changes two filesystem paths: the installed tree and its
manifest. A marker is written before either path changes, `read_manifest`
suppresses the fingerprint while that marker exists, and the marker is removed
only after both paths hold the new version. Failures are stuttering transitions:
they can leave the operation at any boundary, but cannot make `status` report a
fingerprint while the paths may disagree. A later successful install converges
the paths and clears the marker.

The model abstracts fingerprints and trees to old/new booleans. `swap` models
the successful rename in `swap!`; `writeManifest` models the atomic temp-file
rename in `write_manifest`. File assembly, validation, cleanup, and DerivedData
preservation do not change which fingerprint `status` may report.

`before_swap_then_manifest_failure_reports_stale` retains the original ordering
as a named counterexample: swapping without first suppressing reads leaves the
new tree beside the old, still-reportable manifest.
-/

namespace SyrusModel
namespace SourceFingerprint

structure State where
  treeNew : Bool
  manifestNew : Bool
  installing : Bool
deriving DecidableEq, Repr

inductive Op | beginInstall | swap | writeManifest | finish | fail
deriving DecidableEq, Repr

def initial : State := ⟨false, false, false⟩

def step (s : State) : Op → State
  | .beginInstall => { s with installing := true }
  | .swap => if s.installing then { s with treeNew := true } else s
  | .writeManifest => if s.installing then { s with manifestNew := true } else s
  | .finish => if s.installing && s.treeNew == s.manifestNew then { s with installing := false } else s
  | .fail => s

def run (s : State) (ops : List Op) : State := ops.foldl step s

/-- `true` means status is suppressed or its reported manifest matches the tree. -/
def reportSafe (s : State) : Bool := s.installing || s.treeNew == s.manifestNew

theorem step_preserves_report_safety (s : State) (op : Op)
    (safe : reportSafe s = true) : reportSafe (step s op) = true := by
  cases s with
  | mk tree manifest installing =>
    cases op <;> simp_all [reportSafe, step]
    all_goals split <;> simp_all

theorem run_preserves_report_safety (s : State) (ops : List Op)
    (safe : reportSafe s = true) : reportSafe (run s ops) = true := by
  induction ops generalizing s with
  | nil => exact safe
  | cons op rest ih =>
    simp only [run, List.foldl_cons]
    exact ih (step s op) (step_preserves_report_safety s op safe)

theorem reported_fingerprint_matches_installed_tree (ops : List Op) :
    reportSafe (run initial ops) = true := by
  apply run_preserves_report_safety
  simp [reportSafe, initial]

def oldInterrupted : State := ⟨true, false, false⟩

theorem before_swap_then_manifest_failure_reports_stale :
    reportSafe oldInterrupted = false := by decide

end SourceFingerprint
end SyrusModel
