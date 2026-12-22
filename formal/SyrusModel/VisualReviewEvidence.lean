/-!
# An approved visual review without usable evidence is always flagged

`VisualReviewEvidenceGuard#blocked_evidence_reason` decides whether a
submitted visual review carries a warning that its evidence was blocked:
every screenshot shows a login, credentials or error wall (unless the change
under review is itself such a surface, e.g. a login-page restyle); or the reviewer
approved without capturing any screenshot; or the reviewer skipped because
the preview environment was blocked. `submit_visual_review` stores the
reason on the iteration and the visual-review step records it as a workflow
warning; the step does not fail on it (the documented soft policy).

An approval with no screenshot at all used to carry no reason, so it looked
exactly like a reviewed approval (`before_silent_approval`).

Abstraction: the model's domain is reviews whose intended surface is not a
wall. The Ruby guard additionally suppresses the all-walls reason when
`intended_wall_surface?` holds (every route named by the job is a login/error
surface); there the all-walls clause is simply off, so the model's `flagged`
is an over-approximation for that input and the theorems below make no claim
about it. The guard's own spec covers that exemption.

Proved over every verdict, screenshot count (0 to 3), number of wall
screenshots and skip critique: an approval carries no warning only when at
least one screenshot shows something other than a wall (`unflagged_approval_has_evidence`),
and a needs-work verdict is never flagged for missing screenshots
(`needs_work_not_flagged_for_missing_screenshots`).
-/

namespace SyrusModel
namespace VisualReviewEvidence

inductive Verdict where | approved | needsWork | skipped deriving DecidableEq, Repr

structure Sub where
  verdict : Verdict
  shots : Nat
  walls : Nat
  /-- The critique names an environment blocker (both patterns match). -/
  envBlocked : Bool
  deriving DecidableEq, Repr

/-- `blocked_evidence_reason` returns a reason. -/
def flagged (s : Sub) : Bool :=
  (s.shots > 0 && s.walls == s.shots)
    || (s.verdict == .approved && s.shots == 0)
    || (s.verdict == .skipped && s.envBlocked)

/-- Before: no screenshotless-approval clause. -/
def flaggedBefore (s : Sub) : Bool :=
  (s.shots > 0 && s.walls == s.shots) || (s.verdict == .skipped && s.envBlocked)

def subs : List Sub :=
  [Verdict.approved, .needsWork, .skipped].flatMap fun v =>
    (List.range 4).flatMap fun n => (List.range (n + 1)).flatMap fun w =>
      [true, false].map fun e => ⟨v, n, w, e⟩

theorem unflagged_approval_has_evidence :
    subs.all (fun s => s.verdict != .approved || flagged s || s.walls < s.shots) = true := by decide

theorem needs_work_not_flagged_for_missing_screenshots :
    subs.all (fun s => !(s.verdict == .needsWork && s.shots == 0) || !flagged s) = true := by decide

theorem before_silent_approval : flaggedBefore ⟨.approved, 0, 0, false⟩ = false := by decide

end VisualReviewEvidence
end SyrusModel
