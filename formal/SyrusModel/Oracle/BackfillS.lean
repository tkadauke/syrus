import SyrusModel.AccountAdmission
import SyrusModel.EntityMerge
import SyrusModel.EventSequence
import SyrusModel.Oracle.Protocol

/-! # Frontend entity and event-sequence oracles

These fixtures let Vitest replay the TypeScript decisions against the Lean
models over the same bounded input spaces used by their proofs.
-/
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

namespace EntityMergeOracle

structure WriteJson where
  rev : Nat
  a : Option Nat
  b : Option Nat
  deriving ToJson, FromJson

structure Input where
  writes : List WriteJson
  jobStatus? : Option Bool := none
  deriving ToJson, FromJson

structure Output where
  rev : Option Nat
  a : Option Nat
  b : Option Nat
  deriving ToJson, FromJson

def answer (input : Input) : Output :=
  let run := if input.jobStatus?.getD false then EntityMerge.runJobStatus else EntityMerge.run
  match run (input.writes.map fun w => ⟨w.rev, w.a, w.b⟩) with
  | none => ⟨none, none, none⟩
  | some entity => ⟨some entity.rev, entity.a, entity.b⟩

def cases : List Input :=
  let independent := EntityMerge.triples.map fun writes =>
    { writes := writes.map fun w => ⟨w.rev, w.a, w.b⟩ : Input }
  let corrections := EntityMerge.writes.map fun w =>
    { writes := [⟨1, some 1, some 1⟩, ⟨w.rev, w.a, w.b⟩], jobStatus? := some true : Input }
  independent ++ corrections

def model : Model := Model.ofFn "entity_merge" .fixture answer cases

end EntityMergeOracle

namespace EventSequenceOracle

structure Input where deliveries : List Nat deriving ToJson, FromJson
structure Output where applied : List Nat deriving ToJson, FromJson

def answer (input : Input) : Output :=
  ⟨(EventSequence.runWith EventSequence.receive input.deliveries).applied⟩

def cases : List Input :=
  (List.range 5).flatMap fun n =>
    let events := (List.range n).map (· + 1)
    (EventSequence.permutations events).flatMap fun order =>
      ⟨order⟩ :: (List.range order.length).map fun i =>
        ⟨order.take (i + 1) ++ [order.getD i 0] ++ order.drop (i + 1)⟩

def model : Model := Model.ofFn "event_sequence" .fixture answer cases

#guard cases.length == 153

end EventSequenceOracle

def backfillSModels : List Model :=
  [accountAdmission, EntityMergeOracle.model, EventSequenceOracle.model]

#guard backfillSModels.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard backfillSModels.map (·.fixtureInputs.length) == [14, EntityMergeOracle.cases.length, 153]

end Oracle
end SyrusModel
