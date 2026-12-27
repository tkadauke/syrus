/-!
# Validated monitor steps are not mistaken for stalled runners

This model mirrors the silence deadline in `RunChannel#converse`, the durable
heartbeat used by `RunnerApi#heartbeat`, the second worker's threshold in
`Interruption.sweep!`, and the maximum duration fields declared by every step
type and script assertion.

Before periodic heartbeats, a valid 600 second step could produce no protocol
output for longer than the channel's 300 second silence limit. The named
`preFixAcceptedStepCanStall` counterexample preserves that bug. The fixed
runner reports every half-stall interval for the executor's entire lifetime.
This matters because one accepted step may use a full observation budget and
then any number of independently budgeted script assertions. Consequently
neither its own channel nor a sweep, whose threshold is two stall intervals,
can classify that work as stalled. A runner whose event loop actually stops
cannot emit these heartbeats and remains interruptible.
-/

namespace MonitorsModel
namespace StallSafety

def stallMs : Nat := 300000
def fieldBudgetMs : Nat := 600000
def scriptAssertionBudgetMs : Nat := 600000
def heartbeatIntervalMs : Nat := stallMs / 2
def sweepThresholdMs : Nat := stallMs * 2

/-- The old protocol emitted nothing while a step executor was awaiting work. -/
def preFixSilentMs (durationMs : Nat) : Nat := durationMs

/-- Between periodic reports, fixed execution is silent for at most one interval,
regardless of how many accepted budgeted phases the executor runs. -/
def fixedSilentMs (durationMs : Nat) : Nat := min durationMs heartbeatIntervalMs

/-- Pre-fix counterexample: the validator accepts a step the local channel kills. -/
theorem preFixAcceptedStepCanStall :
    fieldBudgetMs ≤ fieldBudgetMs ∧ preFixSilentMs fieldBudgetMs > stallMs := by decide

theorem heartbeatBeforeLocalStall : heartbeatIntervalMs < stallMs := by decide

theorem heartbeatBeforeSweep : heartbeatIntervalMs < sweepThresholdMs := by decide

/-- Every duration accepted by a budget field stays below both stall detectors. -/
theorem acceptedStepNeverLooksStalled (durationMs : Nat) (_accepted : durationMs ≤ fieldBudgetMs) :
    fixedSilentMs durationMs < stallMs ∧ fixedSilentMs durationMs < sweepThresholdMs := by
  constructor <;> exact Nat.lt_of_le_of_lt (Nat.min_le_right _ _) (by decide)

/-- Sequential observation and assertion budgets may exceed one field budget,
but periodic reports cover the executor's complete, arbitrarily long lifetime. -/
theorem executorNeverLooksStalled (durationMs : Nat) :
    fixedSilentMs durationMs < stallMs ∧ fixedSilentMs durationMs < sweepThresholdMs := by
  constructor <;> exact Nat.lt_of_le_of_lt (Nat.min_le_right _ _) (by decide)

end StallSafety
end MonitorsModel
