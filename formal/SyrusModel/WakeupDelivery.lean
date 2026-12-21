import SyrusModel.ChatTurns

/-!
# Pending chat wakeups eventually terminalize

The wakeup protocol and its liveness proof live in `ChatTurns` because wakeups
are one source of chat turns. This per-model entry exposes that proof to the
split registry while keeping the protocol in its domain model.
-/

namespace SyrusModel
namespace WakeupDelivery

theorem every_fair_schedule_eventually_terminal
    (initial : ChatTurns.WakeupState) (schedule : List ChatTurns.WakeupEvent)
    (pending : initial.status = .pending) (due : initial.due = true)
    (fair : ChatTurns.FairRecovery initial schedule) :
    ChatTurns.WakeupTerminal (ChatTurns.wakeupRun initial schedule) := by
  exact ChatTurns.every_fair_wakeup_schedule_eventually_terminal
    initial schedule pending due fair

end WakeupDelivery
end SyrusModel
