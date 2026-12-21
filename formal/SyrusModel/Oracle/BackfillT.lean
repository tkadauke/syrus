import SyrusModel.CliSafety
import SyrusModel.Oracle.Protocol

/-! # CLI credential-confinement fixture oracles -/

namespace SyrusModel
namespace Oracle

open Lean

namespace CliSafetyOracle

def pathTable : List (CliSafety.RequestPath × String) :=
  [(.relative, "relative"), (.absolute, "absolute"), (.schemeRelative, "scheme_relative")]

instance : ToJson CliSafety.RequestPath := ⟨enumToJson pathTable⟩
instance : FromJson CliSafety.RequestPath := ⟨enumFromJson "request path" pathTable⟩

structure Input where
  path_kind : CliSafety.RequestPath
  profile : String
  deriving ToJson, FromJson

structure Output where
  token_attached : Bool
  profile_accepted : Bool
  deriving ToJson, FromJson

def profiles : List String :=
  ["", "test", "staging-2", "dev_eu", "0", "..", "a/b", "a\\b", "te st", "café"]

def model : Model :=
  Model.ofFn "cli_safety" .fixture
    (fun (i : Input) =>
      ({ token_attached := CliSafety.tokenAttached i.path_kind,
         profile_accepted := CliSafety.validProfileName i.profile } : Output))
    (pathTable.flatMap fun (kind, _) => profiles.map fun profile => ⟨kind, profile⟩)

end CliSafetyOracle

def backfillTModels : List Model := [CliSafetyOracle.model]

end Oracle
end SyrusModel
