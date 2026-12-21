import LocalBackupsModel.AbandonedReplication
import LocalBackupsModel.RecoveryPreflight
import LocalBackupsModel.RestoreRollback
import SyrusModel.Oracle.Protocol

/-!
# The local_backups decisions as oracle models (formal/ORACLE.md, step 5)

Served by `local_backups_oracle` (`LocalBackupsModel.Oracle`). Each model's
answer is the model's own definition; `formal/regenerate-fixtures` writes
`plugins/local_backups/formal/fixtures/<name>.json`, which the specs under
`plugins/local_backups/spec/formal/` compare with the Ruby.
-/

namespace LocalBackupsModel
namespace Conformance

open Lean SyrusModel.Oracle

/-! ## `abandoned_replication`: `LocalBackups::AbandonedReplicationSweep#call` -/

structure AbandonedReplicationInput where
  lease_expired : Bool
  claimed_by_configured : Bool
  all_destinations_identified : Bool
  deriving ToJson, FromJson

structure AbandonedReplicationOutput where
  released : Bool
  deriving ToJson, FromJson

/-- As `AbandonedReplication.released` for one uploading replication, over
every combination of its three inputs. -/
def abandonedReplication : Model :=
  Model.ofFn "abandoned_replication" .fixture
    (fun (i : AbandonedReplicationInput) =>
      let u : AbandonedReplication.Upload :=
        { leaseExpired := i.lease_expired, claimedByConfigured := i.claimed_by_configured,
          allDestinationsIdentified := i.all_destinations_identified }
      ({ released := AbandonedReplication.released u } : AbandonedReplicationOutput))
    (AbandonedReplication.uploads.map fun u => ⟨u.leaseExpired, u.claimedByConfigured, u.allDestinationsIdentified⟩)

/-! ## `recovery_preflight`: `LocalBackups::Recovery::Preflight#call` -/

/-- The `--allow-unknown-<code>` names, `Preflight::UNKNOWN_CODES`. -/
def unknownTable : List (RecoveryPreflight.Unknown × String) :=
  [(.databaseAdapter, "database-adapter"), (.databaseVersion, "database-version"),
   (.applicationVersion, "application-version"), (.applicationCompatibility, "application-compatibility"),
   (.encryptionFingerprints, "encryption-fingerprints")]

structure RecoveryPreflightInput where
  /-- The compatibility facts preflight could not establish. -/
  missing : List String
  /-- The codes the operator accepted. -/
  accepted : List String
  deriving ToJson, FromJson

structure RecoveryPreflightOutput where
  ready : Bool
  /-- The unknowns that fail, in `UNKNOWN_CODES` order. -/
  blocking : List String
  deriving ToJson, FromJson

def recoveryPreflightAnswer (i : RecoveryPreflightInput) : Except String RecoveryPreflightOutput := do
  let decode (codes : List String) := codes.mapM fun c => enumFromJson "unknown code" unknownTable (toJson c)
  let missing ← decode i.missing
  let accepted ← decode i.accepted
  let present := fun u => missing.contains u
  let accepts := fun u => accepted.contains u
  pure {
    ready := RecoveryPreflight.ready present accepts
    blocking := unknownTable.filterMap fun (u, code) =>
      if RecoveryPreflight.fails present accepts u then some code else none }

/-- Every subset of the unknown codes, in `UNKNOWN_CODES` order. -/
def codeSubsets : List (List String) :=
  (List.range (2 ^ unknownTable.length)).map fun mask =>
    (List.range unknownTable.length).filterMap fun k =>
      if (mask / 2 ^ k) % 2 == 1 then (unknownTable[k]?).map (·.2) else none

/-- As `RecoveryPreflight.ready` with known checks passing: every set of
missing facts against every set of accepted codes. -/
def recoveryPreflight : Model :=
  Model.ofPartial "recovery_preflight" .fixture recoveryPreflightAnswer
    (codeSubsets.flatMap fun missing => codeSubsets.map fun accepted => ⟨missing, accepted⟩)

/-! ## `restore_rollback`: `Restore#call` and `PromotionJournal` -/

structure RestoreRollbackInput where
  database_succeeds : Bool
  objects_succeed : Bool
  post_succeeds : Bool
  resume_succeeds : Bool
  resume_side_effect : Bool
  deriving ToJson, FromJson

structure RestoreRollbackOutput where
  failed : Bool
  resumed : Bool
  rollback : List String
  deriving ToJson, FromJson

def restoreRollbackInputs : List RestoreRollbackInput :=
  [false, true].flatMap fun database_succeeds =>
    [false, true].flatMap fun objects_succeed =>
      [false, true].flatMap fun post_succeeds =>
        [false, true].flatMap fun resume_succeeds =>
          [false, true].map fun resume_side_effect =>
            ⟨database_succeeds, objects_succeed, post_succeeds, resume_succeeds, resume_side_effect⟩

def restoreRollback : Model :=
  Model.ofFn "restore_rollback" .fixture
    (fun i =>
      let result := RestoreRollback.restore
        [⟨"database", i.database_succeeds⟩, ⟨"objects", i.objects_succeed⟩]
        i.post_succeeds i.resume_succeeds i.resume_side_effect
      ({ failed := result.failed, resumed := result.resumed,
         rollback := if result.failed then result.rollback else [] } : RestoreRollbackOutput))
    restoreRollbackInputs

/-- The local_backups models, in fixture order. -/
def models : List Model := [abandonedReplication, recoveryPreflight, restoreRollback]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard models.map (·.fixtureInputs.length) == [8, 1024, 32]
-- Missing everything and accepting nothing blocks on all five.
#guard (recoveryPreflight.answer (toJson ({ missing := unknownTable.map (·.2), accepted := [] } : RecoveryPreflightInput))).toOption ==
  some (toJson ({ ready := false, blocking := unknownTable.map (·.2) } : RecoveryPreflightOutput))
#guard (recoveryPreflight.answer (toJson ({ missing := ["nope"], accepted := [] } : RecoveryPreflightInput))).toOption.isNone

end Conformance
end LocalBackupsModel
