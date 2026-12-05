/-!
# Every backup fits in one S3 multipart upload

`Destination.upload` streams the artifact as a multipart upload, reading
`part_size` bytes per part. S3 allows at most 10,000 parts. Parts were a
fixed 8 MiB, so an artifact over about 80 GB needed more parts than S3
accepts and could never be uploaded (`before_too_many_parts`). Now
`part_size_for` grows the part size with the artifact: the larger of the
minimum and the artifact size divided by the part limit, rounded up.

Proved for every artifact size `n`, minimum part size `p > 0` and part limit
`m > 0`: the upload needs at most `m` parts (`fits_part_limit`), its parts
cover every byte (`parts_cover_artifact`), and no part is below the minimum
(`at_least_minimum`).

The upload records a backup only after S3 completes the multipart upload and
`verify` reads the whole remote object back to the streamed checksum; that
ordering lives in `Subscriber.replicate` and is checked by its specs.
-/

namespace S3BackupDestinationModel
namespace PartLimit

/-- `part_size_for`. -/
def partSize (p m n : Nat) : Nat := max p ((n + m - 1) / m)

/-- How many `io.read(size)` calls return data: `ceil(n / size)`. -/
def parts (size n : Nat) : Nat := (n + size - 1) / size

theorem at_least_minimum (p m n : Nat) : p ≤ partSize p m n := Nat.le_max_left _ _

theorem fits_part_limit (p m n : Nat) (hp : 0 < p) (hm : 0 < m) :
    parts (partSize p m n) n ≤ m := by
  unfold parts partSize
  have hq := Nat.div_add_mod (n + m - 1) m
  have hr := Nat.mod_lt (n + m - 1) hm
  -- m * ceil(n / m) ≥ n
  have hceil : n ≤ m * ((n + m - 1) / m) := by omega
  generalize hs : max p ((n + m - 1) / m) = s
  have hsq : (n + m - 1) / m ≤ s := by rw [← hs]; exact Nat.le_max_right _ _
  have hsp : p ≤ s := by rw [← hs]; exact Nat.le_max_left _ _
  have hs0 : 0 < s := by omega
  have hsm : n ≤ m * s := Nat.le_trans hceil (Nat.mul_le_mul_left m hsq)
  have : (n + s - 1) / s < m + 1 := by
    rw [Nat.div_lt_iff_lt_mul hs0]
    have := Nat.mul_comm m s
    rw [Nat.add_mul, Nat.one_mul]
    omega
  omega

theorem parts_cover_artifact (size n : Nat) (h : 0 < size) : n ≤ parts size n * size := by
  unfold parts
  have hq := Nat.div_add_mod (n + size - 1) size
  have hr := Nat.mod_lt (n + size - 1) h
  have := Nat.mul_comm size ((n + size - 1) / size)
  omega

/-- Before: fixed 8 MiB parts, so 100 GiB needs 12,800 parts. -/
theorem before_too_many_parts :
    parts (8 * 1024 * 1024) (100 * 1024 * 1024 * 1024) > 10000 := by decide

end PartLimit
end S3BackupDestinationModel
