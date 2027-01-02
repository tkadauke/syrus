import SyrusModel.ChatTurns

/-!
# Pending chat wakeups eventually terminalize

The wakeup protocol and its liveness proof live in `ChatTurns` because wakeups
are one source of chat turns. This per-model entry exposes that proof to the
split registry while keeping the protocol in its domain model.
-/

namespace SyrusModel
namespace WakeupDelivery

/-- Restoring a chat only clears its deletion flag. A cancelled wakeup
remains terminal even if an earlier fire job arrives after restoration. -/
theorem restore_preserves_cancellation (s : ChatTurns.WakeupState)
    (cancelled : s.status = .cancelled) :
    (ChatTurns.wakeupStep { s with deleted := false } .fire).status = .cancelled := by
  simp [ChatTurns.wakeupStep, ChatTurns.fireWakeup, cancelled]

theorem every_fair_schedule_eventually_terminal
    (initial : ChatTurns.WakeupState) (schedule : List ChatTurns.WakeupEvent)
    (pending : initial.status = .pending) (due : initial.due = true)
    (fair : ChatTurns.FairRecovery initial schedule) :
    ChatTurns.WakeupTerminal (ChatTurns.wakeupRun initial schedule) := by
  exact ChatTurns.every_fair_wakeup_schedule_eventually_terminal
    initial schedule pending due fair

end WakeupDelivery
end SyrusModel
