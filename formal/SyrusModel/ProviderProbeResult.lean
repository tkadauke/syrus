/-!
# Provider probe result mapping

Mirrors the ordered, structured classification in
`ProviderProbes::ResultMapper.call`. Messages and transcript text are absent
from the model because they are not inputs to the production decision.
-/

namespace SyrusModel.ProviderProbeResult

inductive Result where
  | passed | startFailed | toolNotCalled | wrongArguments | timeout | providerError
  deriving DecidableEq, Repr

structure Input where
  timedOut : Bool
  startFailed : Bool
  providerSucceeded : Bool
  toolCalled : Bool
  argumentsMatch : Bool
  deriving DecidableEq, Repr

def classify (i : Input) : Result :=
  if i.timedOut then .timeout
  else if i.startFailed then .startFailed
  else if !i.providerSucceeded then .providerError
  else if !i.toolCalled then .toolNotCalled
  else if !i.argumentsMatch then .wrongArguments
  else .passed

theorem timeout_precedes_everything (i : Input) (h : i.timedOut = true) : classify i = .timeout := by
  simp [classify, h]

theorem passed_is_exact (i : Input) :
    classify i = .passed ↔
      i.timedOut = false ∧ i.startFailed = false ∧ i.providerSucceeded = true ∧
      i.toolCalled = true ∧ i.argumentsMatch = true := by
  cases ht : i.timedOut <;>
    cases hs : i.startFailed <;>
    cases hp : i.providerSucceeded <;>
    cases hc : i.toolCalled <;>
    cases ha : i.argumentsMatch <;>
    simp [classify, ht, hs, hp, hc, ha]

end SyrusModel.ProviderProbeResult
