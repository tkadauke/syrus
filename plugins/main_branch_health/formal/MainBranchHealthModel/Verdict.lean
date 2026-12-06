/-!
# A main commit's verdict never reads healthy on a missing or failing signal

`MainBranchHealth::HealthCheck#health` combines a commit's two signals: CI
(`healthy`, `broken`, `not_configured`, `inconclusive`, `unknown`) and the
main graders (`healthy`, `broken`, `inconclusive`, `unknown`). Landing and
repair act on the verdict.

Proved over every pair of signals: the verdict is `broken` exactly when
either signal is (`broken_iff_either`); it is `healthy` only when the graders
passed and CI passed or is not configured (`healthy_needs_both`), so a
missing, pending or cancelled signal never reads as healthy; and an
`inconclusive` signal never hides a `broken` one (`broken_dominates`).

`HealthCheck.record_ci_poll` and `record_grader_workflow` find the commit's
record and update it, or create one. They are not serialized against each
other, so a CI poll and a grader workflow finishing in the same instant could
each create a record; production health history showed no duplicate commit
in any repository's recent records. Left as a partial coverage item.
-/

namespace MainBranchHealthModel
namespace Verdict

inductive Ci where | healthy | broken | notConfigured | inconclusive | unknown
  deriving DecidableEq, Repr
inductive Grader where | healthy | broken | inconclusive | unknown
  deriving DecidableEq, Repr
inductive Health where | healthy | broken | inconclusive | unknown
  deriving DecidableEq, Repr

/-- `HealthCheck#health`. -/
def health (ci : Ci) (g : Grader) : Health :=
  if ci == .broken || g == .broken then .broken
  else if g == .healthy && (ci == .healthy || ci == .notConfigured) then .healthy
  else if g == .inconclusive || ci == .inconclusive then .inconclusive
  else .unknown

def cis : List Ci := [.healthy, .broken, .notConfigured, .inconclusive, .unknown]
def graders : List Grader := [.healthy, .broken, .inconclusive, .unknown]

theorem broken_iff_either :
    cis.all (fun c => graders.all fun g => (health c g == .broken) == (c == .broken || g == .broken)) = true := by
  decide

theorem healthy_needs_both :
    cis.all (fun c => graders.all fun g =>
      health c g != .healthy || (g == .healthy && (c == .healthy || c == .notConfigured))) = true := by
  decide

theorem broken_dominates :
    cis.all (fun c => graders.all fun g =>
      !(c == .broken || g == .broken) || health c g == .broken) = true := by
  decide

end Verdict
end MainBranchHealthModel
