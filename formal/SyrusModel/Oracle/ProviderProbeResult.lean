import SyrusModel.ProviderProbeResult
import SyrusModel.Oracle.Protocol

namespace SyrusModel
namespace Oracle
namespace ProviderProbeResultOracle

open Lean ProviderProbeResult

structure Input where
  matched : Bool
  any_call : Bool
  timed_out : Bool
  could_not_start : Bool
  succeeded : Bool
  deriving ToJson, FromJson

structure Output where
  result : String
  deriving ToJson, FromJson, BEq

def resultName : Result → String
  | .passed => "passed"
  | .startFailed => "start_failed"
  | .toolNotCalled => "tool_not_called"
  | .wrongArguments => "wrong_arguments"
  | .timeout => "timeout"
  | .providerError => "provider_error"

def answer (i : Input) : Output :=
  { result := resultName (classify
      { matched := i.matched, anyCall := i.any_call, timedOut := i.timed_out,
        couldNotStart := i.could_not_start, succeeded := i.succeeded }) }

def bools : List Bool := [false, true]

/-- Every combination of the five facts that can occur: a matching call is a
recorded call. -/
def cases : List Input :=
  bools.flatMap fun matched => bools.flatMap fun anyCall => bools.flatMap fun timedOut =>
    bools.flatMap fun couldNotStart => bools.filterMap fun succeeded =>
      if matched && !anyCall then none
      else some ⟨matched, anyCall, timedOut, couldNotStart, succeeded⟩

def model : Model := Model.ofFn "provider_probe_result" .fixture answer cases

#guard cases.length == 24
#guard cases.all fun i => ((answer i).result == "passed") == i.matched

end ProviderProbeResultOracle

def providerProbeResultModels : List Model := [ProviderProbeResultOracle.model]

end Oracle
end SyrusModel
