/-!
# kubectl through Syrus never shows secret values to an agent

`K8sCluster::Kubectl#validate_inputs!` admits only read-only subcommands
(`get`, `describe`, `logs`, `diff`, `events`, `top`, ...), rejects
streaming and interactive forms, connection and identity flags, and context
or namespace overrides. For secrets it allows `get` only with `-o name`,
never `describe`, and never a `--raw` API path through `secrets`; an
operator may pass `allow_secret_output`, an agent may not
(`OperatorConfirmationRequired`).

Proved over every command (`get`, `describe`, a mutating one), resource
(secret or not), output format (name, yaml, none), verbosity (low or high),
raw-secret path (yes or no), caller (agent or operator) and
`allow_secret_output` flag: an admitted command never prints secret values
to an agent (`agent_never_sees_secret_values`), and no mutating command is
admitted (`read_only`).

Not covered: `get`/`diff` with `-f`/`--filename` or `-k` read a local file
or fetch a URL from the Syrus host. That is NY58.
-/

namespace K8sClusterModel
namespace SecretGate

inductive Cmd where | get | describe | mutating deriving DecidableEq, Repr
inductive Fmt where | name | yaml | none deriving DecidableEq, Repr

structure Call where
  cmd : Cmd
  secret : Bool
  fmt : Fmt
  highVerbosity : Bool
  rawSecretPath : Bool
  agent : Bool
  allowSecretOutput : Bool
  deriving DecidableEq, Repr

/-- `secret_output_command?`. -/
def secretOutput (c : Call) : Bool :=
  if c.cmd == .get && c.rawSecretPath then true
  else if !c.secret then false
  else if c.cmd == .describe then true
  else if c.highVerbosity then true
  else c.fmt != .name

/-- `validate_inputs!` admits the call. -/
def admitted (c : Call) : Bool :=
  c.cmd != .mutating &&
    !(c.agent && c.allowSecretOutput) &&
    !(secretOutput c && !c.allowSecretOutput)

def bools : List Bool := [true, false]
def calls : List Call :=
  [Cmd.get, .describe, .mutating].flatMap fun cmd => bools.flatMap fun s => [Fmt.name, .yaml, .none].flatMap fun f =>
    bools.flatMap fun v => bools.flatMap fun r => bools.flatMap fun a => bools.map fun o => ⟨cmd, s, f, v, r, a, o⟩

theorem agent_never_sees_secret_values :
    calls.all (fun c => !(admitted c && c.agent) || !secretOutput c) = true := by native_decide

theorem read_only : calls.all (fun c => !admitted c || c.cmd != .mutating) = true := by native_decide

end SecretGate
end K8sClusterModel
