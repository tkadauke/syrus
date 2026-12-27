import CredentialStoreModel.CompletionAudit
import CredentialStoreModel.DeployLease
import CredentialStoreModel.LeaseGrant
import CredentialStoreModel.ManagementVisibility
import CredentialStoreModel.SshAdmission
import SyrusModel.Oracle.Protocol

/-!
# The credential_store decisions as oracle models (formal/ORACLE.md)

Served by `credential_store_oracle` (`CredentialStoreModel.Oracle`). Each
model's answer is the model's own definition; `formal/regenerate-fixtures`
writes `plugins/credential_store/formal/fixtures/<name>.json`, which the specs
under `plugins/credential_store/spec/formal/` compare with the Ruby.
-/

namespace CredentialStoreModel
namespace Conformance

open Lean SyrusModel.Oracle

/-! ## `deploy_lease`: nested deploy Broker leases -/

structure DeployLeaseInput where
  count : Nat
  denied_at : Option Nat
  body_failure_id : Option Nat
  same_run : Bool
  fixed_tool : Bool
  target_matches : Bool
  deriving ToJson, FromJson, BEq

structure DeployLeaseOutput where
  acquired : List Nat
  exposed : List Nat
  released : List Nat
  reraised : Bool
  reraised_failure_id : Option Nat
  deriving ToJson, FromJson

def deployLeaseAnswer (i : DeployLeaseInput) : DeployLeaseOutput :=
  let input : DeployLease.Input :=
    ⟨i.count, i.denied_at, i.body_failure_id,
      i.same_run, i.fixed_tool, i.target_matches⟩
  { acquired := DeployLease.acquiredIds input
    exposed := DeployLease.exposedIds input
    released := DeployLease.releasedIds input
    reraised := DeployLease.reraises input
    reraised_failure_id := DeployLease.reraisedFailure input }

def deployLeaseCases : List DeployLeaseInput :=
  [ ⟨0, none, none, true, true, true⟩,
    ⟨1, none, none, true, true, true⟩,
    ⟨3, none, none, true, true, true⟩,
    ⟨3, none, some 37, true, true, true⟩,
    ⟨3, some 0, none, true, true, true⟩,
    ⟨3, some 1, none, true, true, true⟩,
    ⟨3, some 2, none, true, true, true⟩,
    ⟨1, none, none, false, true, true⟩,
    ⟨1, none, none, true, false, true⟩,
    ⟨1, none, none, true, true, false⟩ ]

def deployLease : Model :=
  Model.ofFn "deploy_lease" .fixture deployLeaseAnswer deployLeaseCases

/-! ## `completion_audit`: `LeasesController#exec_audit` / `#ssh_agent_audit` -/

/-- One completion submission, `CompletionAudit.Sub`. -/
structure SubmissionJ where
  /-- Posted by the run that took the lease (false: another run). -/
  same_context : Bool
  /-- Posted to the leasing wrapper's audit endpoint (false: the other one). -/
  same_tool : Bool
  /-- Seconds since the lease was issued. -/
  at_seconds : Nat
  deriving ToJson, FromJson, BEq

def SubmissionJ.sub (s : SubmissionJ) : CompletionAudit.Sub := ⟨s.same_context, s.same_tool, s.at_seconds⟩
def SubmissionJ.ofSub (s : CompletionAudit.Sub) : SubmissionJ := ⟨s.sameContext, s.sameTool, s.at_⟩

structure CompletionAuditInput where
  /-- The lease's requested `expires_in`, as an integer; absent is blank. -/
  expires_in : Option Int
  /-- Completion submissions for that one lease, in order. -/
  submissions : List SubmissionJ
  deriving ToJson, FromJson, BEq

structure CompletionAuditOutput where
  /-- The lease's lifetime in seconds (`leaseTtl`). -/
  ttl : Nat
  /-- The submissions that recorded a completion, in order (`record`). -/
  recorded : List SubmissionJ
  deriving ToJson, FromJson

def completionAuditAnswer (i : CompletionAuditInput) : CompletionAuditOutput :=
  let ttl := CompletionAudit.leaseTtl i.expires_in
  { ttl, recorded := (CompletionAudit.record ttl false (i.submissions.map (·.sub))).map SubmissionJ.ofSub }

/-- Requested lifetimes around both clamp edges, each with one honest
submission at times around every lifetime's end. -/
def ttlCases : List CompletionAuditInput :=
  [none, some (-5), some 0, some 1, some 30, some 119, some 120, some 121, some 600].flatMap fun e =>
    [0, 1, 29, 30, 119, 120, 121, 600].map fun a => ⟨e, [⟨true, true, a⟩]⟩

/-- At the default lifetime: every sequence of up to two submissions, each
from the leasing run or another, to the leasing wrapper's endpoint or the
other, before or after expiry. -/
def sequenceCases : List CompletionAuditInput :=
  let subs := CompletionAudit.subs.map SubmissionJ.ofSub
  let one := subs.map fun s => [s]
  let two := subs.flatMap fun a => subs.map fun b => [a, b]
  ([[]] ++ one ++ two).map fun l => ⟨none, l⟩

def completionAudit : Model :=
  Model.ofFn "completion_audit" .fixture completionAuditAnswer (ttlCases ++ sequenceCases).eraseDups

/-! ## `lease_grant`: `Broker.resolve_credential!` and `#authorized_credential!` -/

def scopeTable : List (Fin 4 × String) :=
  [(0, "user"), (1, "repository"), (2, "team"), (3, "instance")]

structure CandJ where
  scope : String
  usable : Bool
  live : Bool
  deriving ToJson, FromJson, BEq

def CandJ.ofCand (c : LeaseGrant.Cand) : CandJ :=
  ⟨(scopeTable.find? (·.1 == c.prec)).map (·.2) |>.getD "?", c.usable, c.live⟩

def CandJ.cand (c : CandJ) : Except String LeaseGrant.Cand := do
  let prec ← enumFromJson "scope" scopeTable (toJson c.scope)
  pure ⟨prec, c.usable, c.live⟩

structure ChecksJ where
  usable : Bool
  not_revoked : Bool
  not_expired : Bool
  type_matches : Bool
  surface_allowed : Bool
  consumer_allowed : Bool
  target_allowed : Bool
  custom_allowed : Bool
  deriving ToJson, FromJson, BEq

def ChecksJ.checks (k : ChecksJ) : LeaseGrant.Checks :=
  ⟨k.usable, k.not_revoked, k.not_expired, k.type_matches, k.surface_allowed, k.consumer_allowed,
   k.target_allowed, k.custom_allowed⟩

def ChecksJ.ofChecks (k : LeaseGrant.Checks) : ChecksJ :=
  ⟨k.usable, k.notRevoked, k.notExpired, k.typeMatches, k.surfaceAllowed, k.consumerAllowed,
   k.targetAllowed, k.customAllowed⟩

/-- Exactly one of the two: a name resolved among same-named `candidates`, or
one credential, referenced by id, put through every grant `checks`. -/
structure LeaseGrantInput where
  candidates : Option (List CandJ) := none
  checks : Option ChecksJ := none
  deriving ToJson, FromJson, BEq

structure LeaseGrantOutput where
  /-- `found`, `not_found` or `ambiguous` (`resolve`). -/
  resolution : Option String := none
  /-- The candidate a name resolved to. -/
  found : Option CandJ := none
  /-- Whether the lease is granted (`granted`). -/
  granted : Option Bool := none
  deriving ToJson, FromJson

def leaseGrantAnswer (i : LeaseGrantInput) : Except String LeaseGrantOutput :=
  match i.candidates, i.checks with
  | some cs, none => do
    let cands ← cs.mapM CandJ.cand
    pure <| match LeaseGrant.resolve cands with
      | .found c => { resolution := some "found", found := some (CandJ.ofCand c) }
      | .notFound => { resolution := some "not_found" }
      | .ambiguous => { resolution := some "ambiguous" }
  | none, some k => pure { granted := some (LeaseGrant.granted k.checks) }
  | _, _ => throw "give exactly one of candidates and checks"

/-- A candidate set Ruby can build. A context with a user can use every
instance credential, and the active-name uniqueness validation allows one
live credential of a name per scope record: the context's own user record and
the instance have one each, so at most one usable live user and instance
candidate. -/
def reachable (cs : List LeaseGrant.Cand) : Bool :=
  !cs.any (fun c => c.prec == 3 && !c.usable) &&
  (cs.filter fun c => c.prec == 0 && c.usable && c.live).length ≤ 1 &&
  (cs.filter fun c => c.prec == 3 && c.usable && c.live).length ≤ 1

/-- Every multiset of up to `n` elements of `xs`, each listed once in `xs` order. -/
def multisets {α : Type} (xs : List α) : Nat → List (List α)
  | 0 => [[]]
  | n + 1 =>
    [[]] ++ (List.range xs.length).flatMap fun i =>
      match xs[i]? with
      | some x => (multisets (xs.drop i) n).map (x :: ·)
      | none => []

def resolutionCases : List LeaseGrantInput :=
  ((multisets LeaseGrant.allCands 3).filter reachable).map fun cs =>
    { candidates := some (cs.map CandJ.ofCand) }

def checkCases : List LeaseGrantInput :=
  LeaseGrant.allChecks.map fun k => { checks := some (ChecksJ.ofChecks k) }

def leaseGrant : Model :=
  Model.ofPartial "lease_grant" .fixture leaseGrantAnswer (resolutionCases ++ checkCases)

/-! ## `management_visibility`: management listing and mutation authorization -/

def managementScopeTable : List (Fin 4 × String) :=
  [(0, "user"), (1, "repository"), (2, "team"), (3, "instance")]

def managementRoleTable : List (Fin 4 × String) :=
  [(0, "none"), (1, "read"), (2, "write"), (3, "admin")]

structure ManagementVisibilityInput where
  actor_present : Bool
  actor_admin : Bool
  scope : String
  owns_user : Bool
  direct_repository_role : String
  team_member : Bool
  team_repository_role : String
  team_owner : Bool
  deriving ToJson, FromJson, BEq

def roleFromFin : Fin 4 → ManagementVisibility.Role
  | 0 => .none
  | 1 => .read
  | 2 => .write
  | _ => .admin

def ManagementVisibilityInput.input (i : ManagementVisibilityInput) : Except String ManagementVisibility.Input := do
  let scopeNumber ← enumFromJson "scope" managementScopeTable (toJson i.scope)
  let directRole ← enumFromJson "direct_repository_role" managementRoleTable (toJson i.direct_repository_role)
  let teamRole ← enumFromJson "team_repository_role" managementRoleTable (toJson i.team_repository_role)
  let scope := match scopeNumber with
    | 0 => ManagementVisibility.Scope.user
    | 1 => .repository
    | 2 => .team
    | _ => .instance
  pure ⟨i.actor_present, i.actor_admin, scope, i.owns_user, roleFromFin directRole,
    i.team_member, roleFromFin teamRole, i.team_owner⟩

structure ManagementVisibilityOutput where
  visible : Bool
  manageable : Bool
  deriving ToJson, FromJson

def managementVisibilityAnswer (i : ManagementVisibilityInput) : Except String ManagementVisibilityOutput := do
  let input ← i.input
  pure ⟨ManagementVisibility.visible input, ManagementVisibility.canManage input⟩

def managementVisibilityCases : List ManagementVisibilityInput :=
  let actors := [(false, false), (true, false), (true, true)]
  actors.flatMap fun actor =>
    let base scope : ManagementVisibilityInput :=
      ⟨actor.1, actor.2, scope, false, "none", false, "none", false⟩
    let users := [true, false].map fun owns => { base "user" with owns_user := owns }
    let repositories := managementRoleTable.flatMap fun directRole =>
      [true, false].flatMap fun member =>
      managementRoleTable.map fun teamRole =>
        ⟨actor.1, actor.2, "repository", false, directRole.2, member, teamRole.2, false⟩
    let teams := [true, false].map fun owns =>
      { base "team" with team_member := owns, team_owner := owns }
    users ++ repositories ++ teams ++ [base "instance"]

def managementVisibility : Model :=
  Model.ofPartial "management_visibility" .fixture managementVisibilityAnswer managementVisibilityCases

/-! ## `ssh_admission`: `SshExec` admission and enrolled host-key checks -/

structure SshAdmissionInput where
  input_valid : Bool
  host_authorized : Bool
  metadata_matches : Bool
  constrained : Bool
  enrolled : Bool
  key_matches : Bool
  chat : Bool
  allow_risky : Bool
  allow_unconstrained : Bool
  risky : Bool
  permission_authorized : Bool
  deriving ToJson, FromJson, BEq

def SshAdmissionInput.input (i : SshAdmissionInput) : SshAdmission.Input :=
  ⟨i.input_valid, i.host_authorized, i.metadata_matches, i.constrained,
   i.enrolled, i.key_matches, i.chat, i.allow_risky, i.allow_unconstrained,
   i.risky, i.permission_authorized⟩

structure SshAdmissionOutput where
  admitted : Bool
  deriving ToJson, FromJson

def sshAdmissionAnswer (i : SshAdmissionInput) : SshAdmissionOutput :=
  ⟨SshAdmission.admitted i.input⟩

def sshBase : SshAdmissionInput :=
  ⟨true, true, true, true, true, true, false, false, false, false, false⟩

/-- The passing workflow case, one failure for every guard, every combination
of the chat/allowance/risk/permission security boundary, and the allowed
unconstrained workflow case. -/
def sshAdmissionCases : List SshAdmissionInput :=
  let guardFailures :=
    [ { sshBase with input_valid := false },
      { sshBase with host_authorized := false },
      { sshBase with metadata_matches := false },
      { sshBase with constrained := false },
      { sshBase with enrolled := false },
      { sshBase with key_matches := false } ]
  let security := [true, false].flatMap fun chat =>
    [true, false].flatMap fun allowRisky =>
    [true, false].flatMap fun allowUnconstrained =>
    [true, false].flatMap fun risky =>
    [true, false].map fun permission =>
      ⟨true, true, true, true, true, true, chat, allowRisky,
       allowUnconstrained, risky, permission⟩
  ([sshBase, { sshBase with constrained := false, allow_unconstrained := true }] ++
    guardFailures ++ security).eraseDups

def sshAdmission : Model :=
  Model.ofFn "ssh_admission" .fixture sshAdmissionAnswer sshAdmissionCases

/-- The credential_store models, in fixture order. -/
def models : List Model := [completionAudit, deployLease, leaseGrant, managementVisibility, sshAdmission]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard completionAudit.fixtureInputs.length == ttlCases.length + sequenceCases.length - 1
-- NY55 (A): the five-minute command of `long_command_audited` is recorded.
#guard (completionAuditAnswer ⟨none, [⟨true, true, 300⟩]⟩).recorded.length == 1
#guard [none, some (-5), some 0, some 1, some 30, some 121].map CompletionAudit.leaseTtl == [120, 1, 1, 1, 30, 120]
-- Expiry no longer refuses a completion: at and after a thirty-second lease's
-- end it is still recorded.
#guard (completionAuditAnswer ⟨some 30, [⟨true, true, 30⟩]⟩).recorded.length == 1
#guard (completionAuditAnswer ⟨some 30, [⟨true, true, 29⟩]⟩).recorded.length == 1
#guard (leaseGrantAnswer {}).toOption.isNone
#guard (multisets [1, 2] 2) == [[], [1], [1, 1], [1, 2], [2], [2, 2]]

end Conformance
end CredentialStoreModel
