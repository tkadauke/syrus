import SyrusModel.RepositoryRoles

/-!
# Landing-lane event recipients equal the repository policy scope

`BroadcastsJobProgress#landing_lane_recipients` and
`RepositoryPolicy::Scope#resolve` both select direct repository admins and
users whose team has an admin repository grant. The model reduces
all direct grants and all team grants to their respective highest roles; both
queries use only existence at the admin threshold, so those maxima preserve
their decisions.
-/

namespace SyrusModel
namespace LandingLaneRecipients

open RepositoryRoles

/-- `BroadcastsJobProgress#landing_lane_recipients`. -/
def recipient (_globalAdmin : Bool) (direct team : Option Role) : Bool :=
  atLeast direct .admin || atLeast team .admin

/-- `RepositoryPolicy::Scope#resolve`. -/
def policyScope (_globalAdmin : Bool) (direct team : Option Role) : Bool :=
  atLeast direct .admin || atLeast team .admin

/-- For every global-admin state, optional direct role, and best team role,
landing-lane delivery selects exactly the users in RepositoryPolicy's scope.
The finite `decide` search exhausts all 32 inputs. -/
theorem recipients_eq_policy_scope :
    [false, true].all (fun globalAdmin => allRoles.all fun direct => allRoles.all fun team =>
      recipient globalAdmin direct team == policyScope globalAdmin direct team) = true := by
  decide

end LandingLaneRecipients
end SyrusModel
