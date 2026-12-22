/-!
# Credential management visibility is exactly management authority

`ManagementAuthorization#visible_scope` builds a relation for the credentials
shown on the management surface. `#can_manage_scope?` independently dispatches
to the four `ManagementScope` policies used by create, update and revoke. For a
non-admin they both admit exactly the actor's user scope, repositories where the
actor has an admin-tier direct or team grant, and teams the actor owns. An admin
may see and manage every scope; no actor may do either.

The model covers every combination of actor presence, global administration,
scope, ownership and direct/team repository roles. `teamMember` is separate
from the team grant because a grant helps only members of that team. Ruby team
owners are necessarily members, but the proof also covers the wider impossible
combination where `teamOwner` is true and `teamMember` is false. Credential
validations ensure a credential's user/repository/team id names an existing
record and instance ids are nil; missing records and malformed ids are outside
the domain. Repository membership resolution and team ownership are core host
contracts that plugin formal packages cannot mirror; fixture conformance calls
their real Ruby predicates. Read and write repository roles are represented
explicitly even though neither reaches the admin management threshold.
-/

namespace CredentialStoreModel
namespace ManagementVisibility

inductive Scope where
  | user | repository | team | instance
  deriving DecidableEq, Repr

inductive Role where
  | none | read | write | admin
  deriving DecidableEq, Repr

def adminTier : Role → Bool
  | .admin => true
  | _ => false

structure Input where
  actorPresent : Bool
  actorAdmin : Bool
  scope : Scope
  ownsUser : Bool
  directRepositoryRole : Role
  teamMember : Bool
  teamRepositoryRole : Role
  teamOwner : Bool
  deriving DecidableEq, Repr

/- `visible_scope` / `visible_relation`, reduced to membership of one valid
credential in the returned Active Record relation. -/
def visible (i : Input) : Bool :=
  if !i.actorPresent then false
  else if i.actorAdmin then true
  else match i.scope with
    | .user => i.ownsUser
    | .repository => adminTier i.directRepositoryRole ||
        (i.teamMember && adminTier i.teamRepositoryRole)
    | .team => i.teamOwner
    | .instance => false

/- `can_manage_scope?`, including each `ManagementScope#can_manage?`. Kept as
an independent definition so changes to either Ruby decision can break fixture
conformance instead of making the property true by construction. -/
def canManage (i : Input) : Bool :=
  if !i.actorPresent then false
  else if i.actorAdmin then true
  else match i.scope with
    | .user => i.ownsUser
    | .repository => adminTier i.directRepositoryRole ||
        (adminTier i.teamRepositoryRole && i.teamMember)
    | .team => i.teamOwner
    | .instance => false

theorem visible_iff_manageable (i : Input) : visible i = canManage i := by
  cases i.scope <;> simp [visible, canManage, Bool.and_comm]

/- A credential in another user's scope is never visible to a regular actor. -/
theorem no_other_user_secret_visible (i : Input)
    (regular : i.actorPresent = true ∧ i.actorAdmin = false)
    (userScope : i.scope = .user)
    (otherUser : i.ownsUser = false) :
    visible i = false := by
  rcases regular with ⟨present, admin⟩
  simp [visible, present, admin, userScope, otherUser]

end ManagementVisibility
end CredentialStoreModel
