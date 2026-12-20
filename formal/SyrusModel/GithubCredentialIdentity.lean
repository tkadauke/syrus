/-!
# GitHub credentials stay bound to the Job owner

Mirrors `GithubClient.for`, its installation-to-PAT fallback,
`GithubClient.for_authorship`, and `GithubAuthFallbackRecorder`.

The model distinguishes ordinary API selection from PR-authorship selection.
An App credential is shared and therefore has no human owner. A PAT is always
the captured Job owner's PAT; there is deliberately no constructor for some
other user's PAT. Each result names whether it used the captured identity or
one of the two explicit deviations in the Ruby policy: App-to-owner-PAT
fallback, or the ordinary API path's App preference for a PAT-mode Job. A
PAT-mode authorship call whose owner later removes their PAT fails closed. The
Job's captured mode remains historical evidence after every selection.
-/

namespace SyrusModel
namespace GithubCredentialIdentity

inductive Mode where | app | pat deriving DecidableEq, Repr
inductive Operation where | api | authorship deriving DecidableEq, Repr
inductive Identity where | app | ownerPat | unavailable deriving DecidableEq, Repr
inductive Route where
  | capturedApp
  | capturedOwnerPat
  | appToOwnerPatFallback
  | patApiAppPreference
  | unavailable
  deriving DecidableEq, Repr

structure Selection where
  identity : Identity
  route : Route
  deriving DecidableEq, Repr

structure Input where
  mode : Mode
  operation : Operation
  appActive : Bool
  appSucceeds : Bool
  ownerPat : Bool

/-- `GithubClient.for`: ordinary API calls prefer an active App even for a
PAT-mode Job. App failure can fall back only to the captured owner's PAT. -/
def forApi (i : Input) : Selection :=
  if i.appActive && i.appSucceeds then
    if i.mode = .app then ⟨.app, .capturedApp⟩ else ⟨.app, .patApiAppPreference⟩
  else if i.ownerPat then
    if i.mode = .pat then ⟨.ownerPat, .capturedOwnerPat⟩
    else ⟨.ownerPat, .appToOwnerPatFallback⟩
  else ⟨.unavailable, .unavailable⟩

/-- `GithubClient.for_authorship`: a PAT-mode Job uses its owner's PAT and
fails closed if that PAT was removed after capture. App mode uses the normal
App-first selection. -/
def select (i : Input) : Selection :=
  match i.operation, i.mode with
  | .authorship, .pat =>
      if i.ownerPat then ⟨.ownerPat, .capturedOwnerPat⟩
      else ⟨.unavailable, .unavailable⟩
  | _, _ => forApi i

/-- A successful fallback is diagnostic evidence, not a new captured mode. -/
def modeAfter (_selected : Selection) (mode : Mode) : Mode := mode

/-- The old recorder silently rewrote App to PAT after a successful fallback. -/
def modeAfterBefore (selected : Identity) (mode : Mode) : Mode :=
  if mode = .app && selected = .ownerPat then .pat else mode

theorem captured_mode_is_stable (i : Input) : modeAfter (select i) i.mode = i.mode := rfl

/-- For every input, the route is the captured mode, one of the two explicitly
named policy deviations, or fail-closed. The only PAT-bearing routes are the
captured owner's PAT and App-to-that-same-owner fallback; another user's PAT
has no representable route. -/
theorem captured_mode_or_named_fallback (i : Input) :
    (i.mode = .app →
      (select i).route = .capturedApp ∨
      (select i).route = .appToOwnerPatFallback ∨
      (select i).route = .unavailable) ∧
    (i.mode = .pat →
      (select i).route = .capturedOwnerPat ∨
      (select i).route = .patApiAppPreference ∨
      (select i).route = .unavailable) := by
  cases i with
  | mk mode operation appActive appSucceeds ownerPat =>
    cases mode <;> cases operation <;> cases appActive <;>
      cases appSucceeds <;> cases ownerPat <;> simp [select, forApi]

/-- Every PAT result is explicitly either the captured owner's PAT or the
App-to-captured-owner fallback. -/
theorem no_other_users_pat (i : Input) :
    (select i).identity = .ownerPat →
      (select i).route = .capturedOwnerPat ∨
      (select i).route = .appToOwnerPatFallback := by
  cases i with
  | mk mode operation appActive appSucceeds ownerPat =>
    cases mode <;> cases operation <;> cases appActive <;>
      cases appSucceeds <;> cases ownerPat <;> simp [select, forApi]

/-- Counterexample retained for the unfixed recorder: an App Job whose App
fails and whose owner PAT succeeds was silently relabelled PAT. -/
theorem before_fallback_rewrites_captured_mode :
    modeAfterBefore .ownerPat .app = .pat := by decide

end GithubCredentialIdentity
end SyrusModel
