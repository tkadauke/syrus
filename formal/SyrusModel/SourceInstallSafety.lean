/-!
# Installed source files are confined and content-addressed

This models the guards shared by `SourceTree.validate_path!`,
`SourceTree.excluded?`, `SourceStore#validate_manifest!`, and
`SourceStore#place_file`.  A manifest entry can be placed only after its path
is structurally valid and not excluded, its resolved parent remains below the
real staging directory, and the bytes at the destination have the manifest's
size and digest.

`SourceTree.fingerprint_for` is pinned because `SourceStore#commit` uses it as
the aggregate-manifest integrity precondition before these per-entry guards.
This model deliberately abstracts that deterministic serialization and hash:
it begins with one validated manifest entry and proves the safety of placing
that entry.  The serialization's ordering and field binding cannot change the
per-file implication after `commit` accepts the manifest; Ruby commit specs
separately check that a recomputed fingerprint mismatch rejects the commit.

No suspected bug reproduced in the mirrored Ruby.  In particular, manifest
validation runs before staging is created, `place_file` checks the real parent
after creating it (so a planted symlink cannot redirect the write), and both
copied blobs and reused files pass `matches?`.  The model keeps each guard
explicit so removing any one makes the corresponding safety conjunct false.
-/

namespace SyrusModel
namespace SourceInstallSafety

structure Candidate where
  validPath : Bool
  excluded : Bool
  parentUnderStaging : Bool
  digestMatches : Bool
deriving DecidableEq, Repr

structure Placement where
  installed : Bool
  underStaging : Bool
  allowedPath : Bool
  manifestDigest : Bool
deriving DecidableEq, Repr

/-- The successful return of `place_file`, after `validate_manifest!`. -/
def place (c : Candidate) : Placement :=
  let installed := c.validPath && !c.excluded && c.parentUnderStaging && c.digestMatches
  { installed
    underStaging := !installed || c.parentUnderStaging
    allowedPath := !installed || (c.validPath && !c.excluded)
    manifestDigest := !installed || c.digestMatches }

/-- Every installed entry has all three safety properties. -/
theorem installed_file_is_safe (c : Candidate) :
    let result := place c
    result.installed = true →
      result.underStaging = true ∧ result.allowedPath = true ∧ result.manifestDigest = true := by
  cases c with
  | mk validPath excluded parentUnderStaging digestMatches =>
    cases validPath <;> cases excluded <;> cases parentUnderStaging <;> cases digestMatches <;> simp [place]

/-- Without the resolved-parent guard, a symlinked parent escapes staging. -/
def beforeSymlinkParent : Placement :=
  { installed := true, underStaging := false, allowedPath := true, manifestDigest := true }

theorem before_symlink_parent_escapes : beforeSymlinkParent.underStaging = false := by decide

/-- Without the post-copy digest check, bytes other than the manifest digest land. -/
def beforeDigestCheck : Placement :=
  { installed := true, underStaging := true, allowedPath := true, manifestDigest := false }

theorem before_digest_check_installs_wrong_bytes : beforeDigestCheck.manifestDigest = false := by decide

end SourceInstallSafety
end SyrusModel
