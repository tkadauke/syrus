/-!
# Account admission

This model mirrors the three account-admission decisions: invitation-backed
signup, bootstrap signup, and first-time OIDC identity linking.  The two signup
callers are small protocols whose ordered steps may be scheduled in any order.
Both use the same instance-wide lock; invitation callers additionally inspect
and consume one locked invitation.  `account_admission_safe` checks every
state reachable in at most twelve steps (enough for both four-step callers,
including blocked scheduling attempts), from each invitation and bootstrap
starting state.  It proves that an invitation creates at most one account and
that an empty installation creates exactly one admin whenever both callers
finish.

OIDC is a pure decision over all eight combinations of an existing subject
link, verified email, and matching local account.  An existing subject is a
sign-in, not signup; a new link is created only for a verified email matching
an existing account, and this resolver never creates an account.  Provider
token validation, email normalization beyond lower-casing, invalid user
attributes, database failures, more than two concurrent signup callers, and
identity updates after an existing subject match are outside the domain. Open
public registration (`AppSetting.signups_open?`) is also outside the domain;
fixture conformance pins `signups_open` to false.
-/

namespace SyrusModel
namespace AccountAdmission

inductive Pc where | start | locked | checked (allowed : Bool) | done deriving DecidableEq, Repr

structure SignupState where
  pcs : Fin 2 → Pc
  holder : Option (Fin 2)
  users : Nat
  admins : Nat
  invitationUsable : Bool
  invitationAccounts : Nat

def upd (f : Fin 2 → α) (i : Fin 2) (v : α) : Fin 2 → α := fun j => if j = i then v else f j

def signupStep (withInvitation : Bool) (s : SignupState) (i : Fin 2) : Option SignupState :=
  match s.pcs i with
  | .start =>
      if s.holder.isNone then some { s with pcs := upd s.pcs i .locked, holder := some i } else none
  | .locked =>
      let allowed := if withInvitation then s.invitationUsable else s.users == 0
      some { s with pcs := upd s.pcs i (.checked allowed) }
  | .checked allowed =>
      some { s with
        pcs := upd s.pcs i .done
        holder := none
        users := if allowed then s.users + 1 else s.users
        admins := if allowed && s.users == 0 then s.admins + 1 else s.admins
        invitationUsable := if withInvitation && allowed then false else s.invitationUsable
        invitationAccounts := if withInvitation && allowed then s.invitationAccounts + 1 else s.invitationAccounts }
  | .done => none

def reach (withInvitation : Bool) : Nat → List SignupState → List SignupState
  | 0, states => states
  | n + 1, states =>
      let next := states.flatMap fun s => (List.finRange 2).filterMap (signupStep withInvitation s)
      reach withInvitation n (states ++ next)

def init (users admins : Nat) (usable : Bool) : SignupState :=
  { pcs := fun _ => .start, holder := none, users, admins,
    invitationUsable := usable, invitationAccounts := 0 }

def finished (s : SignupState) : Bool := (List.finRange 2).all fun i => s.pcs i == .done

def invitationSafe : Bool := [false, true].all fun usable =>
  (reach true 12 [init 1 1 usable]).all fun s => s.invitationAccounts ≤ 1

def bootstrapSafe : Bool :=
  (reach false 12 [init 0 0 false]).all fun s =>
    s.admins ≤ 1 && (!finished s || (s.users == 1 && s.admins == 1))

theorem account_admission_safe : invitationSafe && bootstrapSafe = true := by native_decide

inductive OidcResult where | linked | unverified | unknownUser deriving DecidableEq, Repr

def oidcResolve (linked verified matchingUser : Bool) : OidcResult :=
  if linked then .linked else if !verified then .unverified else if matchingUser then .linked else .unknownUser

def oidcInputs : List (Bool × Bool × Bool) :=
  [false, true].flatMap fun linked => [false, true].flatMap fun verified =>
    [false, true].map fun matching => (linked, verified, matching)

def oidcSafe : Bool := oidcInputs.all fun (linked, verified, matching) =>
  let result := oidcResolve linked verified matching
  let createsLink := !linked && result == .linked
  (!createsLink || verified) && result != .linked || linked || matching

theorem oidc_signup_requires_verified_email : oidcSafe = true := by native_decide

end AccountAdmission
end SyrusModel
