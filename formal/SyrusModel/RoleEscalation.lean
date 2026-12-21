import SyrusModel.RepositoryRoles

/-!
# Repository role escalation authority

The three controller mutation families that can raise a user's effective
repository role are modelled as one transition. Direct repository membership
and team-repository grant changes require repository-admin authority. Team
membership changes require team-owner authority; their effect is capped by
the team's existing repository grant.

`authorized_rise` proves the property for every individual input.
`all_schedules_preserve_authority` lifts it to every finite ordering of
accepted or rejected requests. Authority is the fact established by the
controller immediately before its write; revocation between separate requests
is represented by choosing a different fact on the next action.
-/

namespace SyrusModel
namespace RoleEscalation

open RepositoryRoles

inductive Surface where
  | directMembership | teamMembership | teamGrant
  deriving DecidableEq, Repr, Lean.ToJson, Lean.FromJson

structure State where
  direct : Option Role
  teamMember : Bool
  teamGrant : Option Role
  deriving DecidableEq, Repr

structure Action where
  surface : Surface
  repositoryAdmin : Bool
  teamOwner : Bool
  requestedRole : Option Role := none
  requestedMembership : Bool := false
  deriving DecidableEq, Repr

def effectiveRole (state : State) : Option Role :=
  effective false state.direct (if state.teamMember then state.teamGrant else none)

def authorized (action : Action) : Bool :=
  match action.surface with
  | .directMembership | .teamGrant => action.repositoryAdmin
  | .teamMembership => action.teamOwner

def apply (state : State) (action : Action) : State :=
  if !authorized action then state else
    match action.surface with
    | .directMembership => { state with direct := action.requestedRole }
    | .teamMembership => { state with teamMember := action.requestedMembership }
    | .teamGrant => { state with teamGrant := action.requestedRole }

def rose (before after : State) : Bool :=
  accessRank (effectiveRole before) < accessRank (effectiveRole after)

/-- A team-owner delegation stays within the team's pre-existing grant. -/
def withinTeamGrant (before after : State) (action : Action) : Bool :=
  action.surface == .teamMembership && action.teamOwner &&
    after.teamGrant == before.teamGrant

/-- Every effective-role increase is authorized by a repository admin, or is
the result of a team owner changing membership within the team's own grant. -/
theorem authorized_rise (before : State) (action : Action) :
    rose before (apply before action) = true →
      action.repositoryAdmin = true ∨ withinTeamGrant before (apply before action) action = true := by
  intro h
  cases hs : action.surface <;> cases hra : action.repositoryAdmin <;>
    cases hto : action.teamOwner <;> cases hd : before.direct <;>
    cases hm : before.teamMember <;> cases hg : before.teamGrant <;>
    cases hr : action.requestedRole <;> cases hrm : action.requestedMembership <;>
    simp [rose, apply, authorized, effectiveRole, withinTeamGrant, hs, hra, hto,
      hd, hm, hg, hr, hrm, RepositoryRoles.effective, RepositoryRoles.maxRole,
      RepositoryRoles.accessRank, RepositoryRoles.rank] at h ⊢ <;>
      first | omega | (split at * <;> omega)

def scheduleAuthorized : State → List Action → Prop
  | _, [] => True
  | state, action :: rest =>
      (rose state (apply state action) = true →
        action.repositoryAdmin = true ∨ withinTeamGrant state (apply state action) action = true) ∧
      scheduleAuthorized (apply state action) rest

/-- The property holds for every finite schedule, with no bound on its length
or ordering. Each entry records the state observed by that request. -/
theorem all_schedules_preserve_authority (initial : State) (schedule : List Action) :
    scheduleAuthorized initial schedule := by
  induction schedule generalizing initial with
  | nil => trivial
  | cons action rest ih =>
      constructor
      · exact authorized_rise initial action
      · exact ih (apply initial action)

end RoleEscalation
end SyrusModel
