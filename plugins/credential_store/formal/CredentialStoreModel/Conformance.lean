import CredentialStoreModel.CompletionAudit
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

/-- The credential_store models, in fixture order. -/
def models : List Model := [completionAudit]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard completionAudit.fixtureInputs.length == ttlCases.length + sequenceCases.length - 1
-- The five-minute command of `long_command_unaudited` records nothing.
#guard (completionAuditAnswer ⟨none, [⟨true, true, 300⟩]⟩).recorded.isEmpty
#guard [none, some (-5), some 0, some 1, some 30, some 121].map CompletionAudit.leaseTtl == [120, 1, 1, 1, 30, 120]
-- A thirty-second lease refuses at its thirtieth second.
#guard (completionAuditAnswer ⟨some 30, [⟨true, true, 30⟩]⟩).recorded.isEmpty
#guard (completionAuditAnswer ⟨some 30, [⟨true, true, 29⟩]⟩).recorded.length == 1

end Conformance
end CredentialStoreModel
