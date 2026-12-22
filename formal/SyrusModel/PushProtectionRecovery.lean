/-!
# Push-protection recovery never republishes rejected commits or shared refs

This models the decisions in `PushProtection::Recovery`, its rejection ledger,
and `RefPolicy.for`. A ref is either the exact branch owned by the Job or not;
all synthesized, shared, malformed, and other-Job refs are deliberately grouped
as `other`. SHA values are arbitrary natural numbers.

`step_safe` proves the safety property one event at a time, and
`all_schedules_safe` lifts it to every finite interleaving of rejection and
publication events. The model does not cover git topology validation, candidate
construction, finding sanitization, routing to originating Jobs, or GitHub's
eventual acceptance. Those operations cannot broaden the publication gate:
publication is permitted only for the Job-owned ref and a SHA absent from the
durable rejected-SHA ledger.
-/

namespace SyrusModel
namespace PushProtectionRecovery

inductive RefOwnership where
  | job | other
  deriving DecidableEq, Repr

inductive Decision where
  | repair | quarantine | operatorReview | upstream | push | refuse
  deriving DecidableEq, Repr

/-- `Recovery#handle_rejection!`, after git-derived facts have been computed. -/
def recover (ref : RefOwnership) (alreadyRejected attemptsExhausted anchorAvailable upstreamContaminated : Bool) : Decision :=
  if ref != .job then .quarantine
  else if alreadyRejected then .operatorReview
  else if attemptsExhausted then .operatorReview
  else if !anchorAvailable then .operatorReview
  else if upstreamContaminated then .upstream
  else .repair

/-- `Recovery#publish!`: both ownership and ledger freshness are checked at
the last point before the caller's push block can run. -/
def publish (ref : RefOwnership) (alreadyRejected : Bool) : Decision :=
  if ref == .job && !alreadyRejected then .push else .refuse

/-- The unsafe predecessor of `RefPolicy.for`, which ignored the Job and
treated every ordinary branch as mutable. -/
def publishBefore (_ref : RefOwnership) (alreadyRejected : Bool) : Decision :=
  if !alreadyRejected then .push else .refuse

theorem other_ref_is_never_repaired (r e a u : Bool) :
    recover .other r e a u = .quarantine := by simp [recover]

theorem rejected_sha_is_never_pushed (ref : RefOwnership) :
    publish ref true = .refuse := by cases ref <;> rfl

theorem only_job_ref_is_pushed (ref : RefOwnership) (rejected : Bool)
    (h : publish ref rejected = .push) : ref = .job ∧ rejected = false := by
  cases ref <;> cases rejected <;> simp_all [publish]

theorem before_other_ref_was_pushed : publishBefore .other false = .push := by rfl

inductive Event where
  | reject (sha : Nat)
  | publish (sha : Nat) (ref : RefOwnership)
  deriving DecidableEq, Repr

structure World where
  rejected : List Nat := []
  safe : Bool := true
  deriving DecidableEq, Repr

/-- One arbitrary scheduler event. A rejection is durably added to the ledger;
a publication records a violation exactly when the real gate would refuse it. -/
def step (w : World) : Event → World
  | .reject sha => { w with rejected := sha :: w.rejected }
  | .publish sha ref =>
      if publish ref (w.rejected.contains sha) == .push then
        { w with safe := w.safe && (ref == .job) && !w.rejected.contains sha }
      else w

theorem step_safe (w : World) (h : w.safe = true) (event : Event) :
    (step w event).safe = true := by
  cases event with
  | reject sha => simpa [step] using h
  | publish sha ref =>
      cases ref <;> by_cases hs : sha ∈ w.rejected <;> simp [step, publish, h, hs]

def run : World → List Event → World
  | w, [] => w
  | w, event :: rest => run (step w event) rest

/-- For every finite schedule and arbitrary SHA/ref inputs, recovery never
publishes a SHA already rejected at that point and never publishes another
Job's or a shared ref. -/
theorem run_safe (w : World) (h : w.safe = true) (events : List Event) :
    (run w events).safe = true := by
  induction events generalizing w with
  | nil => exact h
  | cons event rest ih =>
      apply ih (step w event) (step_safe w h event)

theorem all_schedules_safe (events : List Event) : (run {} events).safe = true :=
  run_safe {} rfl events

end PushProtectionRecovery
end SyrusModel
