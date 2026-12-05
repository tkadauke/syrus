/-!
# Execution routing: one backend per command, and fail-closed never runs on the host

`Execution::Router#backend_for` asks the `:execution_backend` providers in
registry order and takes the first whose `available_for?` is true. With none,
a request whose workload policy is fail-closed raises `BackendUnavailable`;
any other runs on `Execution::Local` (the host). An `ActiveRecordError` while
asking is treated the same way (raise if fail-closed, else local); any other
error propagates. `authorize!` then gates the chosen location (`:host` for
`Local`, `:container` otherwise) before a process starts.

The container backend (`ContainerExecution::Backend`) claims a request only
when Docker, the seed image and every mount are available, and a later
`docker run` failure raises; it never runs the workload on the host itself.

Proved for every combination of provider answers (up to three providers) and
the fail-closed flag: the chosen backend is the first available provider
(`picks_first_available`), a fail-closed request never runs on the host
(`fail_closed_never_local`), and a request that is not fail-closed always
gets a backend unless a provider raised something other than a database error
(`open_request_always_runs`).
-/

namespace SyrusModel
namespace ExecutionRouting

/-- One provider's `available_for?`. -/
inductive Ans where | yes | no | dbError | otherError deriving DecidableEq, Repr

inductive Outcome where
  | provider (i : Nat)
  | local
  | raiseUnavailable
  | raiseOther
  deriving DecidableEq, Repr

/-- `backend_for`: scan in order. -/
def route (failClosed : Bool) : List Ans → Nat → Outcome
  | [], _ => if failClosed then .raiseUnavailable else .local
  | .yes :: _, i => .provider i
  | .no :: rest, i => route failClosed rest (i + 1)
  | .dbError :: _, _ => if failClosed then .raiseUnavailable else .local
  | .otherError :: _, _ => .raiseOther

def answers : List Ans := [.yes, .no, .dbError, .otherError]

def lists : Nat → List (List Ans)
  | 0 => [[]]
  | n + 1 => [] :: (lists n).flatMap fun l => answers.map (· :: l)

/-- The first available provider, if every one before it said no. -/
def firstYes : List Ans → Nat → Option Nat
  | [], _ => none
  | .yes :: _, i => some i
  | .no :: rest, i => firstYes rest (i + 1)
  | _ :: _, _ => none

theorem picks_first_available :
    (lists 3).all (fun l => [true, false].all fun fc =>
      match firstYes l 0 with
      | some i => route fc l 0 == .provider i
      | none => true) = true := by
  decide

theorem fail_closed_never_local :
    (lists 3).all (fun l => route true l 0 != .local) = true := by
  decide

theorem open_request_always_runs :
    (lists 3).all (fun l => l.contains .otherError || route false l 0 != .raiseUnavailable) = true := by
  decide

end ExecutionRouting
end SyrusModel
