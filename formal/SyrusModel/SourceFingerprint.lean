/-!
# Reported source fingerprints describe the installed tree

`SourceStore#install!` changes two filesystem paths: the installed tree and its
manifest. A marker is written before either path changes, `read_manifest`
suppresses the fingerprint while that marker exists, and the marker is removed
only after both paths hold the new version. `status` and `install!` also share a
per-session mutex, so a reader's marker/manifest/tree observations cannot be
interleaved with an install.

The model abstracts fingerprints and trees to old/new booleans. Installer and
reader operations may be scheduled in any order, one step at a time. `Owner`
models the mutex: only its owner may advance its protocol, and acquisition by
the other actor stutters. `swap` models the successful rename in `swap!`;
`writeManifest` models the atomic temp-file rename in `write_manifest`.
`failInstall` releases the mutex but retains the marker, matching an exception
at any install boundary. File assembly, validation, cleanup, and DerivedData
preservation do not change which fingerprint `status` may report.

`before_swap_then_manifest_failure_reports_stale` retains the original ordering
as a named counterexample: swapping without first suppressing reads leaves the
new tree beside the old, still-reportable manifest.
-/

namespace SyrusModel
namespace SourceFingerprint

inductive Owner | free | installer | reader
deriving DecidableEq, Repr

structure State where
  treeNew : Bool
  manifestNew : Bool
  installing : Bool
  owner : Owner
  observedManifestNew : Bool
  reported : Option Bool
deriving DecidableEq, Repr

inductive Op
  | beginInstall | swap | writeManifest | finishInstall | failInstall
  | beginRead | finishRead
deriving DecidableEq, Repr

def initial : State := ⟨false, false, false, .free, false, none⟩

def step (s : State) : Op → State
  | .beginInstall =>
      if s.owner == .free then
        { s with installing := true, owner := .installer, reported := none }
      else { s with reported := none }
  | .swap =>
      if s.owner == .installer then { s with treeNew := true, reported := none }
      else { s with reported := none }
  | .writeManifest =>
      if s.owner == .installer then { s with manifestNew := true, reported := none }
      else { s with reported := none }
  | .finishInstall =>
      if s.owner == .installer && s.treeNew == s.manifestNew then
        { s with installing := false, owner := .free, reported := none }
      else { s with reported := none }
  | .failInstall =>
      if s.owner == .installer then { s with owner := .free, reported := none }
      else { s with reported := none }
  | .beginRead =>
      if s.owner == .free then
        { s with owner := .reader, observedManifestNew := s.manifestNew, reported := none }
      else { s with reported := none }
  | .finishRead =>
      if s.owner == .reader then
        if s.installing then { s with owner := .free, reported := none }
        else { s with owner := .free, reported := some s.observedManifestNew }
      else { s with reported := none }

def run (s : State) (ops : List Op) : State := ops.foldl step s

/-- A completed status call is either suppressed or reports the installed tree. -/
def reportSafe (s : State) : Bool :=
  match s.reported with
  | none => true
  | some fingerprintNew => fingerprintNew == s.treeNew

/-- Physical consistency plus the snapshot protected by the reader's mutex. -/
def invariant (s : State) : Bool :=
  reportSafe s &&
    (s.installing || s.treeNew == s.manifestNew) &&
    (s.owner != .installer || s.installing) &&
    (s.owner != .reader || s.installing || s.observedManifestNew == s.manifestNew)

theorem step_preserves_invariant (s : State) (op : Op)
    (safe : invariant s = true) : invariant (step s op) = true := by
  cases s with
  | mk tree manifest installing owner observed reported =>
    cases tree <;> cases manifest <;> cases installing <;> cases owner <;>
      cases observed <;> cases reported <;> cases op <;>
      simp_all [invariant, reportSafe, step]

theorem run_preserves_invariant (s : State) (ops : List Op)
    (safe : invariant s = true) : invariant (run s ops) = true := by
  induction ops generalizing s with
  | nil => exact safe
  | cons op rest ih =>
    simp only [run, List.foldl_cons]
    exact ih (step s op) (step_preserves_invariant s op safe)

theorem reported_fingerprint_matches_installed_tree (ops : List Op) :
    reportSafe (run initial ops) = true := by
  have safe := run_preserves_invariant initial ops (by simp [invariant, reportSafe, initial])
  simp [invariant] at safe
  exact safe.1.1.1

def oldInterrupted : State := ⟨true, false, false, .free, false, some false⟩

theorem before_swap_then_manifest_failure_reports_stale :
    reportSafe oldInterrupted = false := by decide

end SourceFingerprint
end SyrusModel
