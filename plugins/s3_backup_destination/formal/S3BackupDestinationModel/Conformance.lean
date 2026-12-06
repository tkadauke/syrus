import S3BackupDestinationModel.PartLimit
import SyrusModel.Oracle.Protocol

/-!
# The s3_backup_destination decisions as oracle models (formal/ORACLE.md)

Served by `s3_backup_destination_oracle` (`S3BackupDestinationModel.Oracle`).
Each model's answer is the model's own definition; `formal/regenerate-fixtures`
writes `plugins/s3_backup_destination/formal/fixtures/<name>.json`, which the
specs under `plugins/s3_backup_destination/spec/formal/` compare with the Ruby.
-/

namespace S3BackupDestinationModel
namespace Conformance

open Lean SyrusModel.Oracle

/-! ## `s3_part_limit`: `S3BackupDestination::Destination.upload` -/

structure PartLimitInput where
  /-- `PART_SIZE`, the minimum part size (`p`). -/
  min_part_size : Nat
  /-- `MAX_PARTS`, S3's part limit (`m`). -/
  max_parts : Nat
  /-- The artifact's size in bytes (`n`). -/
  bytes : Nat
  deriving ToJson, FromJson, BEq

structure PartLimitOutput where
  /-- `part_size_for(bytes)`: `PartLimit.partSize`. -/
  part_size : Nat
  /-- How many parts the upload sends: `PartLimit.parts`. -/
  parts : Nat
  deriving ToJson, FromJson

def partLimitAnswer (i : PartLimitInput) : Except String PartLimitOutput :=
  if i.min_part_size == 0 || i.max_parts == 0 then
    throw "min_part_size and max_parts must be positive"
  else
    let size := PartLimit.partSize i.min_part_size i.max_parts i.bytes
    pure { part_size := size, parts := PartLimit.parts size i.bytes }

/-- The boundaries: an empty artifact, one byte, exactly the minimum, the
largest artifact the minimum still fits (`p * m`) and one byte past it, and
one part limit of one. Also the production constants (8 MiB, 10,000) at
80 GiB, 100 GiB and past 80 GiB by one byte, which the spec checks through
`part_size_for` only. -/
def boundaries : List PartLimitInput :=
  let small : List (Nat × Nat) := [(4, 5), (7, 3), (1, 1), (5, 1)]
  let mib := 1024 * 1024
  let production : List PartLimitInput :=
    [⟨8 * mib, 10000, 8 * mib * 10000⟩, ⟨8 * mib, 10000, 8 * mib * 10000 + 1⟩,
     ⟨8 * mib, 10000, 100 * 1024 * mib⟩]
  ((small.flatMap fun (p, m) =>
    [0, 1, p - 1, p, p + 1, p * m - 1, p * m, p * m + 1, 2 * p * m + 3].map fun n =>
      ({ min_part_size := p, max_parts := m, bytes := n } : PartLimitInput)) ++ production).eraseDups

/-- Small constants and sizes up to 40 times their product, so an upload of
every case runs in the spec. -/
def drawPartLimit (g : Rng) : PartLimitInput × Rng :=
  let (p, g) := g.below 16
  let (m, g) := g.below 12
  let (k, g) := g.below (40 * (p + 1) * (m + 1) + 1)
  (⟨p + 1, m + 1, k⟩, g)

def partLimit : Model :=
  { Model.ofPartial "s3_part_limit" .sampled partLimitAnswer boundaries with
    sample := fun seed count => ((Rng.list (Rng.ofSeed seed) count drawPartLimit).1).map toJson
    committed := (1, 200) }

/-- The s3_backup_destination models, in fixture order. -/
def models : List Model := [partLimit]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard partLimit.fixtureInputs.length == boundaries.length + 200
-- The answer is the proved bound: never more parts than the limit, never a
-- part below the minimum, and the parts cover the artifact.
#guard (boundaries ++ (Rng.list (Rng.ofSeed 1) 200 drawPartLimit).1).all fun i =>
  match partLimitAnswer i with
  | .ok o => o.parts ≤ i.max_parts && i.min_part_size ≤ o.part_size && i.bytes ≤ o.parts * o.part_size
  | .error _ => false
#guard (partLimitAnswer ⟨0, 1, 1⟩).toOption.isNone

end Conformance
end S3BackupDestinationModel
