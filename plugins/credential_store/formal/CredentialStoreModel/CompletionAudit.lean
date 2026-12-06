/-!
# A wrapper's completion audit is recorded once, by the run that leased

`syrus credential exec` and `syrus credential ssh-agent` take a lease
(`LeasesController#exec_material` / `#ssh_agent`, which records an allowed
`lease` access event carrying the lease id and the runtime context), run the
child command, then post a completion audit (`#exec_audit` /
`#ssh_agent_audit`). `validate_completion_audit!` accepts it only for an
allowed lease event of the same wrapper tool, credential and runtime context
(user, repository, Job, Workflow, Run, chat), with no completion yet. The
completion row's `completion_of_event_id` is unique, so of two racing
submissions at most one inserts.

Proved over every sequence of up to three submissions, each from a matching
or foreign context and tool, before or after expiry: at most one completion
is recorded (`at_most_one_completion`), and only by the leasing context and
tool (`only_the_leasing_run`).

A lease lives at most two minutes (`DEFAULT_LEASE_TTL`, also the cap on a
requested TTL, `leaseTtl` and `lease_ttl_bounded`), and the child command is
not bounded by it. The completion used to be refused after expiry, so a
longer command went unaudited and the CLI failed although the command
succeeded (`before_long_command_unaudited`). Per the operator's NY55
decision (A) the expiry no longer applies to the completion: the lease
bounds handing out material, not reporting on its use
(`long_command_audited`). `ttl` is kept as a parameter for the oracle's
inputs; acceptance no longer depends on it.
-/

namespace CredentialStoreModel
namespace CompletionAudit

/-- One completion submission. -/
structure Sub where
  sameContext : Bool
  sameTool : Bool
  /-- Seconds since the lease was issued. -/
  at_ : Nat
  deriving DecidableEq, Repr

/-- `Broker::DEFAULT_LEASE_TTL` in seconds: the default lease lifetime, and
the cap on a requested one. -/
def maxTtl : Nat := 120

/-- `expires_in_for`: a requested lifetime in seconds, clamped to one second
up to `maxTtl`. `none` is a blank or non-integer request, which takes the
default. -/
def leaseTtl : Option Int → Nat
  | none => maxTtl
  | some n => (max 1 (min n maxTtl)).toNat

/-- Every lease lives between one second and the cap. -/
theorem lease_ttl_bounded (r : Option Int) : 1 ≤ leaseTtl r ∧ leaseTtl r ≤ maxTtl := by
  cases r with
  | none => simp [leaseTtl, maxTtl]
  | some n => simp only [leaseTtl, maxTtl]; omega

/-- `validate_completion_audit!`, given whether a completion already exists. -/
def accepts (_ttl : Nat) (done : Bool) (s : Sub) : Bool :=
  s.sameTool && s.sameContext && !done

/-- Before NY55: refused after the lease expired. -/
def acceptsBefore (ttl : Nat) (done : Bool) (s : Sub) : Bool :=
  s.sameTool && s.sameContext && !done && s.at_ < ttl

def recordBefore (ttl : Nat) : Bool → List Sub → List Sub
  | _, [] => []
  | done, s :: rest =>
    if acceptsBefore ttl done s then s :: recordBefore ttl true rest else recordBefore ttl done rest

/-- Record each accepted submission; the unique index makes the check and
insert one step (a loser's insert raises `RecordNotUnique`). -/
def record (ttl : Nat) : Bool → List Sub → List Sub
  | _, [] => []
  | done, s :: rest =>
    if accepts ttl done s then s :: record ttl true rest else record ttl done rest

def subs : List Sub :=
  [true, false].flatMap fun c => [true, false].flatMap fun t => [30, 300].map fun a => ⟨c, t, a⟩

def seqs : Nat → List (List Sub)
  | 0 => [[]]
  | n + 1 => [] :: (seqs n).flatMap fun l => subs.map (· :: l)

theorem at_most_one_completion :
    (seqs 3).all (fun l => (record 120 false l).length ≤ 1) = true := by native_decide

theorem only_the_leasing_run :
    (seqs 3).all (fun l => (record 120 false l).all fun s => s.sameContext && s.sameTool) = true := by
  native_decide

/-- A five-minute command from the leasing run: its completion is recorded. -/
theorem long_command_audited : record 120 false [⟨true, true, 300⟩] = [⟨true, true, 300⟩] := by decide

/-- Before NY55: that completion was refused, so the use went unrecorded. -/
theorem before_long_command_unaudited : recordBefore 120 false [⟨true, true, 300⟩] = [] := by decide

end CompletionAudit
end CredentialStoreModel
