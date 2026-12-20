/-!
# GitHub credentials stay bound to the Job owner

Mirrors `GithubClient.for`, its installation-to-PAT fallback,
`GithubClient.for_authorship`, and `GithubAuthFallbackRecorder`.

The model distinguishes ordinary API selection from PR-authorship selection.
An App credential is shared and therefore has no human owner. A PAT is always
the captured Job owner's PAT; there is deliberately no constructor for some
other user's PAT. App failure may explicitly fall back to that PAT, and a PAT
authorship preference may explicitly fall back to the App when no owner PAT
exists. The Job's captured mode remains historical evidence after either
fallback.
-/

namespace SyrusModel
namespace GithubCredentialIdentity

inductive Mode where | app | pat deriving DecidableEq, Repr
inductive Operation where | api | authorship deriving DecidableEq, Repr
inductive Identity where | app | ownerPat | unavailable deriving DecidableEq, Repr

structure Input where
  mode : Mode
  operation : Operation
  appActive : Bool
  appSucceeds : Bool
  ownerPat : Bool

/-- `GithubClient.for`: prefer the active App, with the captured owner's PAT
as its only fallback. -/
def forApi (i : Input) : Identity :=
  if i.appActive && i.appSucceeds then .app
  else if i.ownerPat then .ownerPat else .unavailable

/-- `GithubClient.for_authorship`: a PAT-mode Job uses its owner's PAT;
App mode uses the normal App-first selection. `mode = pat` with no owner PAT
is the explicitly named App fallback for authorship. -/
def select (i : Input) : Identity :=
  match i.operation, i.mode with
  | .authorship, .pat => if i.ownerPat then .ownerPat else forApi i
  | _, _ => forApi i

/-- A successful fallback is diagnostic evidence, not a new captured mode. -/
def modeAfter (_selected : Identity) (mode : Mode) : Mode := mode

/-- The old recorder silently rewrote App to PAT after a successful fallback. -/
def modeAfterBefore (selected : Identity) (mode : Mode) : Mode :=
  if mode = .app && selected = .ownerPat then .pat else mode

theorem captured_mode_is_stable (i : Input) : modeAfter (select i) i.mode = i.mode := rfl

/-- Exhaustive over all inputs: selection can only use the shared App, the
captured owner's PAT, or fail closed. Thus another user's PAT is unreachable. -/
theorem no_other_users_pat (i : Input) :
    select i = .app ∨ select i = .ownerPat ∨ select i = .unavailable := by
  cases h : select i <;> simp

/-- Counterexample retained for the unfixed recorder: an App Job whose App
fails and whose owner PAT succeeds was silently relabelled PAT. -/
theorem before_fallback_rewrites_captured_mode :
    modeAfterBefore .ownerPat .app = .pat := by decide

end GithubCredentialIdentity
end SyrusModel
