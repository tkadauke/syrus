/-!
# CLI credential confinement decisions

The CLI attaches its bearer token only after `api.Client.newRequest` accepts a
path relative to the selected instance.  Absolute and scheme-relative paths
are rejected.  Separately, `config.DefaultCredentialsPath` accepts only plain
lower-case profile names before using one as a credentials-file suffix.

These are deliberately small decision models.  Their fixture oracle supplies
the concrete URL and profile representatives replayed by the Go suite.
-/

namespace SyrusModel
namespace CliSafety

inductive RequestPath where
  | relative
  | absolute
  | schemeRelative
  deriving DecidableEq, Repr

/-- Whether `newRequest` may construct a request and attach the token. -/
def tokenAttached : RequestPath → Bool
  | .relative => true
  | .absolute | .schemeRelative => false

/-- The ASCII alphabet accepted by Go's `validProfileName`. -/
def validProfileChar (c : Char) : Bool :=
  ('a' ≤ c && c ≤ 'z') || ('0' ≤ c && c ≤ '9') || c == '-' || c == '_'

def validProfileName (profile : String) : Bool :=
  profile.toList.all validProfileChar

theorem foreign_paths_never_receive_token :
    tokenAttached .absolute = false ∧ tokenAttached .schemeRelative = false := by
  decide

theorem before_traversal_profile_rejected : validProfileName "../outside" = false := by
  decide

end CliSafety
end SyrusModel
