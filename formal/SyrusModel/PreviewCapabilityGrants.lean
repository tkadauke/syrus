import Lean

/-!
# Preview capability grants authorize exactly their scope

This model mirrors the capability lookup and claim protocol used by interactive
preview panels. A once grant is useful only while live and its atomic consumed
bit permits at most one successful claim. A session grant matches one user,
panel, viewer, capability and scope. An always grant matches one user and the
repository selected by the chat's deterministic current-repository rule, or
the chat itself when it has no repository.

`expired_once_claimed_before_fix` retains the counterexample for the former
`consume!`: lookup could observe a live row, time could pass, and the claim
updated the row without rechecking expiry. The fixed claim evaluates expiry in
the same conditional database update that changes the consumed bit.
-/

namespace SyrusModel
namespace PreviewCapabilityGrants

inductive Duration where | once | session | always
  deriving DecidableEq, Repr

structure Grant where
  duration : Duration
  user : Nat
  chat : Nat
  repository : Option Nat
  panel : Nat
  viewer : Option Nat
  capability : Nat
  scope : Nat
  expiresAt : Option Nat
  consumed : Bool
  revoked : Bool
  deriving DecidableEq, Repr

structure Request where
  user : Nat
  chat : Nat
  repository : Option Nat
  panel : Nat
  viewer : Nat
  capability : Nat
  scope : Nat
  now : Nat
  deriving DecidableEq, Repr

def unexpired (grant : Grant) (now : Nat) : Bool :=
  grant.expiresAt.all (now < ·)

def commonScope (grant : Grant) (request : Request) : Bool :=
  grant.user == request.user && grant.capability == request.capability &&
    grant.scope == request.scope && !grant.revoked && unexpired grant request.now

def applicable (grant : Grant) (request : Request) : Bool :=
  commonScope grant request && match grant.duration with
  | .once => grant.panel == request.panel && grant.viewer == some request.viewer && !grant.consumed
  | .session => grant.panel == request.panel && grant.viewer == some request.viewer && !grant.consumed
  | .always =>
      match request.repository with
      | some repository => grant.repository == some repository
      | none => grant.repository.isNone && grant.chat == request.chat

/-- The fixed conditional update: success and the consumed transition use the
same current time and therefore cannot claim an expired row. -/
def consume (grant : Grant) (request : Request) : Bool × Grant :=
  if grant.duration == .once && applicable grant request then
    (true, { grant with consumed := true })
  else
    (false, grant)

theorem once_authorizes_at_most_one_use (grant : Grant) (request : Request) :
    let first := consume grant request
    let second := consume first.2 request
    !(first.1 && second.1) := by
  simp only [consume]
  split <;> simp_all [applicable]

theorem successful_once_use_is_unexpired (grant : Grant) (request : Request)
    (success : (consume grant request).1 = true) : unexpired grant request.now = true := by
  simp only [consume] at success
  split at success
  · simp_all [applicable, commonScope]
  · simp at success

theorem session_authorizes_only_exact_viewer (grant : Grant) (request : Request)
    (duration : grant.duration = .session) (allowed : applicable grant request = true) :
    grant.user = request.user ∧ grant.panel = request.panel ∧
      grant.viewer = some request.viewer := by
  simp [applicable, commonScope, duration] at allowed
  exact ⟨allowed.1.1.1.1.1, allowed.2.1.1, allowed.2.1.2⟩

theorem always_authorizes_only_selected_repository_or_chat
    (grant : Grant) (request : Request) (duration : grant.duration = .always)
    (allowed : applicable grant request = true) :
    grant.user = request.user ∧
      (grant.repository = request.repository ∧
        (request.repository.isSome ∨ grant.chat = request.chat)) := by
  cases repository : request.repository with
  | none =>
      simp [applicable, commonScope, duration, repository] at allowed ⊢
      exact ⟨allowed.1.1.1.1.1, allowed.2.1, allowed.2.2⟩
  | some repositoryId =>
      simp [applicable, commonScope, duration, repository] at allowed ⊢
      exact ⟨allowed.1.1.1.1.1, allowed.2⟩

/-- The former claim checked only consumed/revoked after lookup. The row can
expire between those two statements and still be claimed. -/
def consumeBeforeFix (grant : Grant) : Bool := !grant.consumed && !grant.revoked

theorem expired_once_claimed_before_fix :
    let grant : Grant := {
      duration := .once, user := 1, chat := 1, repository := some 1,
      panel := 1, viewer := some 1, capability := 1, scope := 1,
      expiresAt := some 10, consumed := false, revoked := false }
    consumeBeforeFix grant = true ∧ unexpired grant 10 = false := by
  decide

end PreviewCapabilityGrants
end SyrusModel
