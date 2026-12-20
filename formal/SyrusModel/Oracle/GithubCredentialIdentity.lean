import SyrusModel.GithubCredentialIdentity
import SyrusModel.Oracle.Protocol

namespace SyrusModel
namespace Oracle
namespace GithubCredentialIdentityOracle

open Lean GithubCredentialIdentity

def modeTable : List (GithubCredentialIdentity.Mode × String) := [(.app, "app"), (.pat, "pat")]
instance : ToJson GithubCredentialIdentity.Mode := ⟨enumToJson modeTable⟩
instance : FromJson GithubCredentialIdentity.Mode := ⟨enumFromJson "credential mode" modeTable⟩

def operationTable : List (Operation × String) := [(.api, "api"), (.authorship, "authorship")]
instance : ToJson Operation := ⟨enumToJson operationTable⟩
instance : FromJson Operation := ⟨enumFromJson "operation" operationTable⟩

def identityTable : List (Identity × String) :=
  [(.app, "app"), (.ownerPat, "owner_pat"), (.unavailable, "unavailable")]
instance : ToJson Identity := ⟨enumToJson identityTable⟩

deriving instance ToJson, FromJson for Input

structure Output where
  identity : Identity
  mode_after : GithubCredentialIdentity.Mode
  deriving ToJson

def answer (i : Input) : Output :=
  { identity := select i, mode_after := modeAfter (select i) i.mode }

def cases : List Input :=
  modeTable.flatMap fun (mode, _) => operationTable.flatMap fun (operation, _) =>
    [true, false].flatMap fun appActive => [true, false].flatMap fun appSucceeds =>
      [true, false].filterMap fun ownerPat =>
        if mode = .pat && !ownerPat then none
        else some ⟨mode, operation, appActive, appSucceeds, ownerPat⟩

def model : Model := Model.ofFn "github_credential_identity" .fixture answer cases

#guard cases.length == 24
#guard cases.all fun i => (answer i).mode_after == i.mode

end GithubCredentialIdentityOracle

def githubCredentialIdentityModels : List Model := [GithubCredentialIdentityOracle.model]

end Oracle
end SyrusModel
