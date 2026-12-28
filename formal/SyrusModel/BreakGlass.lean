/-! The repair agent may continue only on the broker worker class, with
a passing environment and both budgets remaining. The inputs abstract the
resolver's other eligibility checks and provider-reported tool events. -/
namespace SyrusModel.BreakGlass

def eligible (broker healthy : Bool) := broker && healthy

def remaining (elapsed calls : Nat) : Bool := elapsed < 900 && calls < 100

theorem requires_broker (broker healthy : Bool) (h : eligible broker healthy) :
    broker = true := (Bool.and_eq_true _ _ |>.mp h).1

theorem bounded (elapsed calls : Nat) (h : remaining elapsed calls) :
    elapsed < 900 ∧ calls < 100 := by
  simpa [remaining] using h

theorem exhaustion_persists (t n dt dn : Nat) (h : remaining t n = false) :
    remaining (t + dt) (n + dn) = false := by
  simp [remaining] at *
  omega

end SyrusModel.BreakGlass
