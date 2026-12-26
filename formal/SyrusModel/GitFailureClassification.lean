/-!
# Git transport classification requires transport evidence

This models `GitFailureDiagnosis` and the ref-less branch of
`GitPushResult.classify`. A successful `ls-remote` is recovery evidence only
for a failed read. A failed push instead probes `git-receive-pack`, so a
read-only credential that can list refs but is refused for writes is permanent.

`push_read_probe_was_transient` retains the pre-fix counterexample: the old
push path treated a successful read probe after exit 128 as transport recovery
without obtaining any write-transport evidence.
-/

namespace SyrusModel
namespace GitFailureClassification

inductive Command | read | push
  deriving DecidableEq, Repr

inductive Exit | one | die
  deriving DecidableEq, Repr

inductive Listing | reachable | missing | failed
  deriving DecidableEq, Repr

inductive Endpoint | unreachable | serverError | denied | other
  deriving DecidableEq, Repr

inductive Diagnosis | none | transportTransient | authDenied | refMissing | pushRejected
  deriving DecidableEq, Repr

inductive PushOutcome | notAPush | transport | failed
  deriving DecidableEq, Repr

def endpointDiagnosis : Endpoint → Diagnosis
  | .unreachable | .serverError => .transportTransient
  | .denied => .authDenied
  | .other => .none

def diagnoseRemote (command : Command) (exit : Exit) (listing : Listing)
    (endpoint : Endpoint) (refPresent : Bool) : Diagnosis :=
  match listing with
  | .reachable =>
      match command with
      | .read => if exit == .die then .transportTransient else .none
      | .push => endpointDiagnosis endpoint
  | .missing => if refPresent then .refMissing else .none
  | .failed => endpointDiagnosis endpoint

def diagnose (command : Command) (exit : Exit) (remoteAhead : Bool)
    (listing : Listing) (endpoint : Endpoint) (refPresent : Bool) : Diagnosis :=
  if command == .push && exit == .one && remoteAhead then .pushRejected
  else diagnoseRemote command exit listing endpoint (command == .read && refPresent)

def classifyPush (command : Command) (diagnosis : Diagnosis) : PushOutcome :=
  if command != .push then .notAPush
  else if diagnosis == .transportTransient then .transport else .failed

/-- The historical fall-through classified a refused push as transient merely
because its read probe succeeded. -/
def diagnoseBefore (_command : Command) (exit : Exit) (listing : Listing)
    (endpoint : Endpoint) (refPresent : Bool) : Diagnosis :=
  match listing with
  | .reachable => if exit == .die then .transportTransient else .none
  | .missing => if refPresent then .refMissing else .none
  | .failed => endpointDiagnosis endpoint

theorem push_read_probe_was_transient :
    diagnoseBefore .push .die .reachable .denied false = .transportTransient := by rfl

/-- A transient answer always has direct transport evidence, or a failed read
whose read probe now succeeds. -/
theorem transient_has_evidence (command : Command) (exit : Exit) (ahead : Bool)
    (listing : Listing) (endpoint : Endpoint) (refPresent : Bool)
    (h : diagnose command exit ahead listing endpoint refPresent = .transportTransient) :
    endpoint = .unreachable ∨ endpoint = .serverError ∨
      (command = .read ∧ exit = .die ∧ listing = .reachable) := by
  cases command <;> cases exit <;> cases ahead <;> cases listing <;>
    cases endpoint <;> cases refPresent <;>
    simp_all [diagnose, diagnoseRemote, endpointDiagnosis]

theorem endpoint_refusal_never_transient (command : Command) (exit : Exit)
    (ahead refPresent : Bool) :
    diagnose command exit ahead .failed .denied refPresent ≠ .transportTransient := by
  cases command <;> cases exit <;> cases ahead <;> cases refPresent <;>
    simp [diagnose, diagnoseRemote, endpointDiagnosis]

theorem refused_push_is_not_retryable (exit : Exit) (ahead refPresent : Bool) :
    classifyPush .push (diagnose .push exit ahead .reachable .denied refPresent) = .failed := by
  cases exit <;> cases ahead <;> simp [classifyPush, diagnose, diagnoseRemote, endpointDiagnosis]

end GitFailureClassification
end SyrusModel
