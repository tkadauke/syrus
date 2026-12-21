/-!
# Repository access follows direct and team membership

This models the core repository-access decision used through
`Syrus::Host::Repository.accessible_to`: a present user can read a repository
exactly when the user has a direct membership or belongs to a team granted
access to the repository. A missing user receives the empty relation before
membership lookup. Membership roles are outside the domain because the Ruby
method intentionally treats every role as readable.

The decision is pure for one user/repository pair. The theorem is universal,
so it covers every set of users and repositories without a schedule or
ordering assumption.
-/

namespace SyrusModel
namespace RepositoryAccess

/-- User presence and the two grants consulted by
`Repository.accessible_repository_ids_for`. -/
structure Grants where
  userPresent : Bool
  directMembership : Bool
  teamMembership : Bool
  deriving DecidableEq, Repr

/-- Whether the repository id is returned by the core relation. -/
def accessible (g : Grants) : Bool :=
  g.userPresent && (g.directMembership || g.teamMembership)

/-- Core repository visibility requires a user and either membership grant. -/
theorem accessible_iff_user_and_direct_or_team (g : Grants) :
    accessible g = (g.userPresent && (g.directMembership || g.teamMembership)) := by
  rfl

end RepositoryAccess
end SyrusModel
