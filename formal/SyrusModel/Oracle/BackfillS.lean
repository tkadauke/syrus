import SyrusModel.AccountAdmission
import SyrusModel.Oracle.Protocol

namespace SyrusModel
namespace Oracle

open Lean

structure AccountAdmissionInput where
  path : String
  invitation_accepted : Bool := false
  invitation_expired : Bool := false
  users_exist : Bool := false
  linked_subject : Bool := false
  email_verified : Bool := false
  matching_user : Bool := false
  deriving ToJson, FromJson

structure AccountAdmissionOutput where
  outcome : String
  creates_user : Bool
  creates_identity : Bool
  invitation_accepted_after : Bool
  admin : Bool
  deriving ToJson, FromJson

def accountAdmissionAnswer (i : AccountAdmissionInput) : Except String AccountAdmissionOutput :=
  match i.path with
  | "invitation" =>
      let usable := !i.invitation_accepted && !i.invitation_expired
      .ok { outcome := if usable then "created" else "forbidden", creates_user := usable,
            creates_identity := false, invitation_accepted_after := i.invitation_accepted || usable, admin := false }
  | "bootstrap" =>
      let created := !i.users_exist
      .ok { outcome := if created then "created" else "forbidden", creates_user := created,
            creates_identity := false, invitation_accepted_after := false, admin := created }
  | "oidc" =>
      let result := AccountAdmission.oidcResolve i.linked_subject i.email_verified i.matching_user
      .ok { outcome := match result with
              | .linked => "linked" | .unverified => "unverified_email" | .unknownUser => "unknown_user"
            creates_user := false, creates_identity := !i.linked_subject && result == .linked,
            invitation_accepted_after := false, admin := false }
  | other => .error s!"unknown account admission path {other}"

def accountAdmissionInputs : List AccountAdmissionInput :=
  ([false, true].flatMap fun accepted => [false, true].map fun expired =>
    { path := "invitation", invitation_accepted := accepted, invitation_expired := expired }) ++
  ([false, true].map fun usersPresent => { path := "bootstrap", users_exist := usersPresent }) ++
  ([false, true].flatMap fun linked => [false, true].flatMap fun verified => [false, true].map fun matching =>
    { path := "oidc", linked_subject := linked, email_verified := verified, matching_user := matching })

def accountAdmission : Model :=
  Model.ofPartial "account_admission" .fixture accountAdmissionAnswer accountAdmissionInputs

def backfillSModels : List Model := [accountAdmission]

#guard backfillSModels.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard backfillSModels.map (·.fixtureInputs.length) == [14]

end Oracle
end SyrusModel
