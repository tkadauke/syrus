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

def routeTable : List (Route × String) :=
  [(.capturedApp, "captured_app"),
   (.capturedOwnerPat, "captured_owner_pat"),
   (.appToOwnerPatFallback, "app_to_owner_pat_fallback"),
   (.patApiAppPreference, "pat_api_app_preference"),
   (.unavailable, "unavailable")]
instance : ToJson Route := ⟨enumToJson routeTable⟩

deriving instance ToJson, FromJson for Input

structure Output where
  identity : Identity
  route : Route
  mode_after : GithubCredentialIdentity.Mode
  deriving ToJson

def answer (i : Input) : Output :=
  { identity := (select i).identity,
    route := (select i).route,
    mode_after := modeAfter (select i) i.mode }

def cases : List Input :=
  modeTable.flatMap fun (mode, _) => operationTable.flatMap fun (operation, _) =>
    [true, false].flatMap fun appActive => [true, false].flatMap fun appSucceeds =>
      [true, false].map fun ownerPat =>
        ⟨mode, operation, appActive, appSucceeds, ownerPat⟩

def model : Model := Model.ofFn "github_credential_identity" .fixture answer cases

#guard cases.length == 32
#guard cases.all fun i => (answer i).mode_after == i.mode

end GithubCredentialIdentityOracle

def githubCredentialIdentityModels : List Model := [GithubCredentialIdentityOracle.model]

end Oracle
end SyrusModel
