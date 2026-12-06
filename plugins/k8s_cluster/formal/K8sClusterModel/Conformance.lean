import K8sClusterModel.SecretGate
import SyrusModel.Oracle.Protocol

/-!
# The k8s_cluster decisions as oracle models (formal/ORACLE.md)

Served by `k8s_cluster_oracle` (`K8sClusterModel.Oracle`). Each model's
answer is the model's own definition; `formal/regenerate-fixtures` writes
`plugins/k8s_cluster/formal/fixtures/<name>.json`, which the specs under
`plugins/k8s_cluster/spec/formal/` compare with the Ruby.
-/

namespace K8sClusterModel
namespace Conformance

open Lean SyrusModel.Oracle

/-! ## `secret_gate`: `K8sCluster::Kubectl.call` (`validate_inputs!`) -/

def cmdTable : List (SecretGate.Cmd × String) :=
  [(.get, "get"), (.describe, "describe"), (.mutating, "mutating")]

def fmtTable : List (SecretGate.Fmt × String) :=
  [(.name, "name"), (.yaml, "yaml"), (.none, "none")]

structure SecretGateInput where
  cmd : String
  secret : Bool
  /-- The `-o`/`--output` format: `name`, another one (`yaml`), or none. -/
  fmt : String
  high_verbosity : Bool
  raw_secret_path : Bool
  agent : Bool
  allow_secret_output : Bool
  /-- `-f`/`--filename` or `-k`/`--kustomize` among the args. -/
  file_source : Bool
  deriving ToJson, FromJson

structure SecretGateOutput where
  admitted : Bool
  deriving ToJson, FromJson

def SecretGateInput.ofCall (c : SecretGate.Call) : SecretGateInput :=
  { cmd := ((cmdTable.find? (·.1 == c.cmd)).map (·.2)).getD ""
    secret := c.secret
    fmt := ((fmtTable.find? (·.1 == c.fmt)).map (·.2)).getD ""
    high_verbosity := c.highVerbosity, raw_secret_path := c.rawSecretPath, agent := c.agent
    allow_secret_output := c.allowSecretOutput, file_source := c.fileSource }

def secretGateAnswer (i : SecretGateInput) : Except String SecretGateOutput := do
  let cmd ← enumFromJson "command" cmdTable (toJson i.cmd)
  let fmt ← enumFromJson "output format" fmtTable (toJson i.fmt)
  let c : SecretGate.Call :=
    { cmd, secret := i.secret, fmt, highVerbosity := i.high_verbosity, rawSecretPath := i.raw_secret_path,
      agent := i.agent, allowSecretOutput := i.allow_secret_output, fileSource := i.file_source }
  pure { admitted := SecretGate.admitted c }

/-- As `SecretGate.admitted` over every call the model's theorems quantify
over (`SecretGate.calls`). -/
def secretGate : Model :=
  Model.ofPartial "secret_gate" .fixture secretGateAnswer (SecretGate.calls.map SecretGateInput.ofCall)

/-- The k8s_cluster models, in fixture order. -/
def models : List Model := [secretGate]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard models.map (·.fixtureInputs.length) == [576]
-- Every input decodes to the call it came from, so the fixture's answers are
-- `admitted` on exactly the calls the theorems cover.
#guard SecretGate.calls.all fun c =>
  (secretGateAnswer (SecretGateInput.ofCall c)).toOption.map (·.admitted) == some (SecretGate.admitted c)
/-- An operator's plain `get pods`, the most permissive input. -/
def plainGet : SecretGateInput :=
  { cmd := "get", secret := false, fmt := "none", high_verbosity := false, raw_secret_path := false,
    agent := false, allow_secret_output := false, file_source := false }

#guard (secretGateAnswer plainGet).toOption.map (·.admitted) == some true
-- A file source is refused even there.
#guard (secretGateAnswer { plainGet with file_source := true }).toOption.map (·.admitted) == some false
#guard (secretGateAnswer { plainGet with cmd := "apply" }).toOption.isNone

end Conformance
end K8sClusterModel
