/-!
# Meaningful Job outcomes reach their proposal chat exactly once

This models one Job transition, its deduplicated `ChatScopedEvent`, the
event-triggered turn, and the delivery/reconciliation operations in
`Job#publish_deterministic_chat_outcome`, `ChatWorkEvents`,
`ChatDeterministicEventDelivery`, `ChatTurnJob`, and the scoped-event retry and
reconciler jobs.

Only admitted flushes count toward visible output. A flush from a turn
covered by the chat archive cutoff is discarded even after restoration.

Proved for all delivery states and both orders of two competing turn
finalizers: publication is idempotent by transition id; a failed callback
publication is recovered for every meaningful transition inside the bounded
scan window once the reconciler runs; a delivered or
dismissed event never changes; after competing finalizers complete there is
exactly one visible winning response; a finalizer that loses to dismissal
removes its draft; any positive number of assistant-message flushes from the
winning turn is reduced to its final response; failure/cancellation/crash
removes partial assistant output; durable event ownership lets a retry remove
output after a process crash; durable turn ownership prevents a finalizer from
selecting another live turn's newer partial response; and a fair recovery step
takes every nonterminal event out of `enqueued`, either to a terminal state or
to `failed` with a visible error. The fairness premise is exactly that the
reconciler/retry and the next admitted turn eventually run; provider and
operator failures may remain visibly `failed`.

Counterexamples retain the bugs the Ruby had or deliberately still has:
`before_terminal_changes` shows an unguarded late failure overwriting delivery;
`before_crash_duplicates` shows partial output surviving a crash and a retry;
`before_multiple_flushes_remain_visible` shows one tool-using turn leaving
multiple assistant messages;
`before_crash_loses_ephemeral_ownership` shows why in-memory output ownership
cannot let a new retry instance remove the crashed turn's partial response;
`before_event_wide_latest_selects_other_turn` shows why event ownership alone
cannot select the completed response when another turn wrote a newer partial;
`before_candidate_deleted_between_selection_and_delivery` shows why selecting
a response before taking the event lock can deliver a deleted row;
The recovery-window hypotheses are necessary: routine transitions and old
transitions are deliberately outside the recovery scan.

Landing-unit aggregation is modelled per recipient chat. A recipient may or
may not have its aggregate row when publication stops between chats. Membership
in the successfully landed unit suppresses the member wakeup independently of
that row, and a fair recovery pass fills the missing aggregate. A member repair
is identified by its durable transition reason and remains eligible to notify
even though the repair changes its mutable member state to merged before the
after-commit publisher runs.
-/

namespace SyrusModel
namespace ChatOutcomeDelivery

inductive DeliveryState where
  | pending | enqueued | delivered | dismissed | failed
  deriving DecidableEq, Repr

inductive Finish where
  | deliver | dismiss | fail
  deriving DecidableEq, Repr

structure Event where
  state : DeliveryState
  visibleAssistants : Nat
  errorVisible : Bool
  deriving DecidableEq, Repr

def terminal : DeliveryState → Bool
  | .delivered | .dismissed => true
  | _ => false

/-- The fixed Ruby terminal writers lock and recheck before changing state.
    Failure also soft-deletes partial assistant output. -/
def finish (action : Finish) (event : Event) : Event :=
  if terminal event.state then event
  else match action with
    | .deliver => ⟨.delivered, 1, false⟩
    | .dismiss => ⟨.dismissed, 0, false⟩
    | .fail => ⟨.failed, 0, true⟩

/-- Before the fix, writers updated terminal rows without a locked recheck. -/
def finishBefore (action : Finish) (event : Event) : Event :=
  match action with
  | .deliver => ⟨.delivered, 1, false⟩
  | .dismiss => ⟨.dismissed, 0, false⟩
  | .fail => ⟨.failed, event.visibleAssistants, true⟩

theorem terminal_never_changes (event : Event) (action : Finish)
    (h : terminal event.state = true) : finish action event = event := by
  simp [finish, h]

def WellFormed (event : Event) : Prop :=
  event.visibleAssistants ≤ 1 ∧
    (event.state = .dismissed → event.visibleAssistants = 0)

theorem dismissed_has_no_visible_assistant (event : Event) (valid : WellFormed event) :
    (finish .dismiss event).state = .dismissed →
      (finish .dismiss event).visibleAssistants = 0 := by
  cases event with
  | mk state visible error =>
    cases state <;> simp [finish, terminal, WellFormed] at valid ⊢
    exact valid.2

theorem failure_removes_partial_output (event : Event)
    (h : terminal event.state = false) :
    (finish .fail event).visibleAssistants = 0 ∧
      (finish .fail event).errorVisible = true := by
  simp [finish, h]

/-- A single terminal writer preserves the at-most-one invariant. -/
theorem delivered_at_most_once (event : Event) (action : Finish)
    (valid : WellFormed event) : (finish action event).visibleAssistants ≤ 1 := by
  rcases valid with ⟨atMostOne, dismissedEmpty⟩
  cases event with
  | mk state visible error =>
    cases state <;> cases action <;> simp [finish, terminal] at atMostOne ⊢
    all_goals assumption

/-- Before successful finalization cleaned up turn-owned output, every flush
    remained visible. -/
def finalizeFlushesBefore (visible : Nat) : Nat := visible

/-- Successful finalization keeps the last response when one exists. -/
def finalizeFlushes (visible : Nat) : Nat := if visible = 0 then 0 else 1

theorem before_multiple_flushes_remain_visible :
    finalizeFlushesBefore 2 = 2 := by
  decide

/-- Over every possible number of flushes, successful finalization leaves at
    most one visible assistant message. -/
theorem multiple_flushes_deliver_at_most_once (visible : Nat) :
    finalizeFlushes visible ≤ 1 := by
  by_cases empty : visible = 0 <;> simp [finalizeFlushes, empty]

/-- `owned` is the number of visible messages a later instance can identify
    as belonging to this event. -/
structure CrashOutput where
  visible : Nat
  owned : Nat
  deriving DecidableEq, Repr

/-- In-memory ownership disappears with the crashed process. -/
def crashBefore (output : CrashOutput) : CrashOutput := { output with owned := 0 }

/-- A durable event id on each message survives the process crash. -/
def crashAfter (output : CrashOutput) : CrashOutput := output

/-- The retry contributes one final response with the same event ownership. -/
def retryOutput (output : CrashOutput) : CrashOutput :=
  ⟨output.visible + 1, output.owned + 1⟩

/-- Finalization removes every identifiable response but the last one. -/
def finalizeOwned (output : CrashOutput) : Nat :=
  if output.owned = 0 then output.visible
  else output.visible - output.owned + 1

theorem before_crash_loses_ephemeral_ownership :
    finalizeOwned (retryOutput (crashBefore ⟨1, 1⟩)) = 2 := by
  decide

/-- For every number of pre-crash flushes, durable ownership lets the retry
    remove them and leave exactly its final response. -/
theorem durable_ownership_recovers_crash (visible : Nat) :
    finalizeOwned (retryOutput (crashAfter ⟨visible, visible⟩)) = 1 := by
  simp [finalizeOwned, retryOutput, crashAfter]

/-- Event-wide latest-message selection ignores which turn completed. The
    Boolean identifies a turn (`false` first, `true` second). -/
def selectEventWideLatest (_finalizingTurn latestTurn : Bool) : Bool := latestTurn

/-- Durable triggering-message ownership restricts selection to the turn that
    is actually finalizing. -/
def selectTurnOwned (finalizingTurn _latestTurn : Bool) : Bool := finalizingTurn

theorem before_event_wide_latest_selects_other_turn :
    selectEventWideLatest false true = true := by
  decide

/-- Exhaustive over both finalizers and both possible globally latest turns:
    candidate selection always returns the finalizing turn. -/
theorem turn_owned_candidate_is_finalizer (finalizingTurn latestTurn : Bool) :
    selectTurnOwned finalizingTurn latestTurn = finalizingTurn := by
  cases finalizingTurn <;> cases latestTurn <;> decide

/-- A scoped flush and terminal finalization share the event lock. Once the
    terminal writer wins, a later flush cannot create another visible row. -/
def flushAfterTerminal (state : DeliveryState) (visible : Nat) : Nat :=
  if terminal state then visible else visible + 1

theorem terminal_event_rejects_late_flush (state : DeliveryState) (visible : Nat)
    (h : terminal state = true) : flushAfterTerminal state visible = visible := by
  simp [flushAfterTerminal, h]

/-- State needed to model a success finalizer racing event-wide failure
    cleanup. `referencedVisible` records whether a delivered event points to a
    response that remains visible. -/
structure CandidateRace where
  state : DeliveryState
  candidateVisible : Bool
  referencedVisible : Bool
  errorVisible : Bool
  deriving DecidableEq, Repr

def failCandidateLocked (race : CandidateRace) : CandidateRace :=
  if terminal race.state then race else ⟨.failed, false, false, true⟩

/-- Before the fix, success used a candidate selected outside the lock. -/
def deliverStaleCandidate (selected : Bool) (race : CandidateRace) : CandidateRace :=
  if terminal race.state then race
  else if selected then ⟨.delivered, race.candidateVisible, race.candidateVisible, false⟩
  else ⟨.failed, false, false, true⟩

/-- The fixed success finalizer selects and validates the candidate while
    holding the same event lock used by failure cleanup. -/
def deliverCandidateLocked (race : CandidateRace) : CandidateRace :=
  if terminal race.state then race
  else if race.candidateVisible then ⟨.delivered, true, true, false⟩
  else ⟨.failed, false, false, true⟩

def candidateRace : CandidateRace := ⟨.enqueued, true, false, false⟩

theorem before_candidate_deleted_between_selection_and_delivery :
    let afterFailure := failCandidateLocked candidateRace
    let afterSuccess := deliverStaleCandidate true afterFailure
    afterSuccess.state = .delivered ∧ afterSuccess.referencedVisible = false := by
  decide

theorem failure_then_success_stays_visible_failure :
    let result := deliverCandidateLocked (failCandidateLocked candidateRace)
    result.state = .failed ∧ result.errorVisible = true ∧
      result.referencedVisible = false := by
  decide

theorem success_then_failure_preserves_visible_delivery :
    let result := failCandidateLocked (deliverCandidateLocked candidateRace)
    result.state = .delivered ∧ result.referencedVisible = true := by
  decide

theorem before_terminal_changes :
    let delivered : Event := ⟨.delivered, 1, false⟩
    (finishBefore .fail delivered).state = .failed ∧
      (finishBefore .fail delivered).state ≠ delivered.state := by
  decide

theorem before_crash_duplicates :
    let partialOutput : Event := ⟨.enqueued, 1, false⟩
    let crashed := finishBefore .fail partialOutput
    let retried := finishBefore .deliver crashed
    crashed.visibleAssistants = 1 ∧ retried.visibleAssistants = 1 := by
  decide

/-- Two admitted turns have distinct output ownership. `winner` records the
    turn whose message id the terminal event references. -/
structure TwoTurnRace where
  state : DeliveryState
  winner : Option Bool
  firstVisible : Bool
  secondVisible : Bool
  deriving DecidableEq, Repr

def visibleCount (race : TwoTurnRace) : Nat :=
  (if race.firstVisible then 1 else 0) + (if race.secondVisible then 1 else 0)

/-- The fixed finalizer removes only its own output when another terminal
    writer won, preserving the message referenced by the event. -/
def finalizeTurn (turn : Bool) (race : TwoTurnRace) : TwoTurnRace :=
  if terminal race.state then
    if race.winner = some turn then race
    else if turn then { race with secondVisible := false }
    else { race with firstVisible := false }
  else
    { race with state := .delivered, winner := some turn }

/-- Before turn-owned cleanup, a losing finalizer left both messages visible. -/
def finalizeTurnBefore (turn : Bool) (race : TwoTurnRace) : TwoTurnRace :=
  if terminal race.state then race
  else { race with state := .delivered, winner := some turn }

def twoTurnRace : TwoTurnRace := ⟨.enqueued, none, true, true⟩

theorem before_concurrent_turns_leave_two_visible :
    visibleCount (finalizeTurnBefore true (finalizeTurnBefore false twoTurnRace)) = 2 := by
  decide

/-- Exhaustive over both possible winners: once both admitted turns finalize,
    exactly the winner's message remains visible. -/
theorem competing_turns_deliver_once (firstWinner : Bool) :
    let afterFirst := finalizeTurn firstWinner twoTurnRace
    let afterSecond := finalizeTurn (!firstWinner) afterFirst
    visibleCount afterSecond = 1 ∧ afterSecond.winner = some firstWinner := by
  cases firstWinner <;> decide

/-- If dismissal wins after one turn has produced a draft, that turn's
    finalizer removes its owned output. -/
theorem dismissal_race_removes_draft :
    let dismissed : TwoTurnRace := ⟨.dismissed, none, true, false⟩
    visibleCount (finalizeTurn false dismissed) = 0 := by
  decide

/-- A transition id is the dedupe key. Two publications select the same slot. -/
def publish (existing : Option Nat) (transitionId : Nat) : Option Nat :=
  match existing with
  | none => some transitionId
  | some id => some id

theorem duplicate_publication_one_event (transitionId : Nat) :
    publish (publish none transitionId) transitionId = some transitionId := by
  simp [publish]

/-- One fair recovery cycle: the reconciler enqueues pending/failed work, and
    the admitted turn either completes or exposes its failure. -/
def recover (turn : Finish) (event : Event) : Event :=
  if terminal event.state then event else finish turn { event with state := .enqueued }

theorem recovery_never_leaves_enqueued (turn : Finish) (event : Event) :
    (recover turn event).state ≠ .enqueued := by
  cases event with
  | mk state visible error =>
    cases state <;> cases turn <;> simp [recover, finish, terminal]

theorem fair_recovery_terminal_or_visible_failure (turn : Finish) (event : Event) :
    terminal (recover turn event).state = true ∨
      ((recover turn event).state = .failed ∧ (recover turn event).errorVisible = true) := by
  cases event with
  | mk state visible error =>
    cases state <;> cases turn <;> simp [recover, finish, terminal]

/-- The callback can still fail before creating an event. -/
def publishWithFailure (fails : Bool) (transitionId : Nat) : Option Nat :=
  if fails then none else some transitionId

/-- The delivery reconciler republishes a missing outcome only when the exact
    `ChatJobOutcome.for` selection says it is meaningful and the transition is
    inside the named recovery window. The optional slot models the unique
    per-chat dedupe key. -/
def recoverMissingPublication (meaningful insideWindow reconcilerRuns : Bool)
    (event : Option Nat) (transitionId : Nat) : Option Nat :=
  if meaningful && insideWindow && reconcilerRuns then publish event transitionId else event

/-- Even when callback publication raised, a fair reconciler pass creates the
    transition's one deduplicated event. -/
theorem failed_publication_eventually_has_exactly_one_event (transitionId : Nat) :
    recoverMissingPublication true true true
      (publishWithFailure true transitionId) transitionId = some transitionId := by
  simp [recoverMissingPublication, publishWithFailure, publish]

/-- A successful callback racing the reconciler still occupies the same one
    event slot. -/
theorem concurrent_publication_still_has_exactly_one_event (transitionId : Nat) :
    recoverMissingPublication true true true
      (publishWithFailure false transitionId) transitionId = some transitionId := by
  simp [recoverMissingPublication, publishWithFailure, publish]

/-- The shared meaningful-outcome predicate excludes routine transitions from
    recovery. -/
theorem routine_transition_is_never_recovered (transitionId : Nat) :
    recoverMissingPublication false true true none transitionId = none := by
  simp [recoverMissingPublication]

/-- Per-chat state after a landing-unit publication attempt. `aggregate`
    may differ between recipients when persistence fails partway through the
    recipient set. -/
structure LandingRecipient where
  aggregate : Bool
  memberWakeup : Bool
  deriving DecidableEq, Repr

/-- The Ruby suppression predicate is durable merge-train membership, not the
    presence of this recipient's aggregate row. The reconciler's durable repair
    action exempts a later repaired member even though that transaction has already
    changed `landedMember` to true when the after-commit publisher runs. -/
def publishLandingMember (landedMember repairOutcome : Bool)
    (recipient : LandingRecipient) : LandingRecipient :=
  if landedMember && !repairOutcome then recipient else { recipient with memberWakeup := true }

/-- A fair landing-unit recovery pass creates the missing aggregate for this
    recipient without manufacturing or removing a member wakeup. -/
def recoverLandingAggregate (recipient : LandingRecipient) : LandingRecipient :=
  { recipient with aggregate := true }

/-- For every recipient independently, including one whose initial aggregate
    write failed, a landed member stays suppressed and recovery supplies the
    aggregate row. Applying the theorem to every member of the recipient set
    covers failures at any position in the sequential publication loop. -/
theorem partial_landing_publication_recovers_without_member_wakeup
    (recipient : LandingRecipient) (h : recipient.memberWakeup = false) :
    let recovered := recoverLandingAggregate (publishLandingMember true false recipient)
    recovered.aggregate = true ∧ recovered.memberWakeup = false := by
  simp [recoverLandingAggregate, publishLandingMember, h]

/-- The production repair marks the member merged before after-commit chat
    publication. Its durable repair action still exempts the outcome from the
    original aggregate suppression. -/
theorem unresolved_member_repair_can_notify (recipient : LandingRecipient) :
    (publishLandingMember true true recipient).memberWakeup = true := by
  simp [publishLandingMember]

end ChatOutcomeDelivery
end SyrusModel
