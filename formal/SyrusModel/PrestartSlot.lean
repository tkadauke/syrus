/-!
# Who may hold the landing slot while blocked (NY7 and NY27, both Option A)

The repository landing slot is the mutex every landing path checks.
These starvation statements concern landing attempts. A break-glass
reservation is held until terminal cleanup even during an indefinite pause.
`WorkUnit#block!` surrenders it (`release_landing_locks!`) in two cases:

* the reason is in `EXTERNALLY_CLEARED_BLOCKED_REASONS` — `agent_cannot_proceed`,
  `ci_repair_disabled`, `manual_pause`, `no_capable_worker`,
  `provider_availability` — whatever the phase;
* the unit is a landing blocked before its first Run
  (`prestart_landing_block?`, i.e. `Workflow#queued_landing_before_first_run?`),
  whatever the reason (NY7, Option A).

Any other block of a started landing keeps the slot; those reasons are
rechecked by the scheduler and clear on their own. Resume re-acquires a
surrendered slot before the unit becomes startable (`resume_for_workflow!`) or
when it starts (`mark_running!`), so mutual exclusion is unaffected; the cost
is queue position.

Before NY7 the pre-start rule was an allowlist (the externally cleared reasons
plus `urgent_job_active`), and an indefinite block outside it — a manual pause —
starved every other landing in the repository. `today_starves_on_manual_pause`
keeps that history; `code_never_starves_prestart` and `code_never_starves_started`
are what the code now guarantees.
-/

namespace SyrusModel
namespace PrestartSlot

inductive Reason where
  /-- `agent_cannot_proceed`, `ci_repair_disabled`, `no_capable_worker`, `provider_availability`. -/
  | externallyCleared
  | manualPause
  /-- `urgent_job_active`: in the pre-NY7 pre-start allowlist, not externally cleared. -/
  | urgentActive
  | admission
  | mainHealth
  deriving DecidableEq, Repr

/-- Indefinite: clears only on an operator or external action. -/
def indefinite : Reason → Bool
  | .externallyCleared | .manualPause => true
  | _ => false

/-- `EXTERNALLY_CLEARED_BLOCKED_REASONS.include?(reason)` -/
def externallyCleared : Reason → Bool
  | .externallyCleared | .manualPause => true
  | _ => false

/-- `block!`: does the block release the landing slot? `prestart` is
    `prestart_landing_block?`. -/
def blockReleases (prestart : Bool) (r : Reason) : Bool :=
  externallyCleared r || prestart

def releasesReservation (repair prestart : Bool) (r : Reason) : Bool :=
  !repair && blockReleases prestart r

theorem repair_keeps_slot (prestart : Bool) (r : Reason) :
    releasesReservation true prestart r = false := by simp [releasesReservation]

/-- Starvation: an indefinite block keeps the slot. -/
def Starves (surrenders : Reason → Bool) : Prop := ∃ r, indefinite r = true ∧ surrenders r = false

instance (s : Reason → Bool) : Decidable (Starves s) := by
  unfold Starves
  exact decidable_of_iff (∃ r ∈ [Reason.externallyCleared, .manualPause, .urgentActive, .admission, .mainHealth],
      indefinite r = true ∧ s r = false)
    ⟨fun ⟨r, _, h⟩ => ⟨r, h⟩, fun ⟨r, h⟩ => ⟨r, by cases r <;> simp, h⟩⟩

/-! ## Before the first Run (NY7, Option A adopted) -/

/-- The pre-NY7 pre-start allowlist. -/
def surrendersAllowlist : Reason → Bool
  | .externallyCleared | .urgentActive => true
  | _ => false

/-- Option A: every pre-start block surrenders. -/
def surrendersA (_ : Reason) : Bool := true

/-- The pre-NY7 allowlist starves on a manual pause. (Named when that allowlist was
    the code; the name is kept because specs and the coverage ledger cite it.) -/
theorem today_starves_on_manual_pause : Starves surrendersAllowlist := ⟨.manualPause, rfl, rfl⟩

theorem option_a_never_starves : ¬ Starves surrendersA := by
  rintro ⟨r, _, h⟩; simp [surrendersA] at h

/-- The code before the first Run is Option A. -/
theorem code_prestart_is_option_a : blockReleases true = surrendersA := by
  funext r; simp [blockReleases, surrendersA]

theorem code_never_starves_prestart : ¬ Starves (blockReleases true) := by
  rw [code_prestart_is_option_a]; exact option_a_never_starves

/-! ## After the first Run (NY27, decided A)

Once a landing has started, only `EXTERNALLY_CLEARED_BLOCKED_REASONS`
surrenders the slot. A manual pause was not in that list, so a started landing
paused by hand kept the slot until someone unpaused it. NY27 adds it, so no
indefinite block keeps the slot after the start either.

Unpause re-acquires the slot through `resume_for_workflow!`. If another
landing took it, `JobManualPause` leaves the unit queued without it, and the
next Run start takes it through `mark_running!`, deferred by `RunJob` while it
is held. Mutual exclusion is the lock's unique index (`LockSafety`).
-/

/-- After the first Run, before NY27: only the operator-cleared reasons. -/
def surrendersStartedBefore : Reason → Bool
  | .externallyCleared => true
  | _ => false

/-- After the first Run, with `manual_pause` in the allowlist. -/
def surrendersStartedAfter : Reason → Bool
  | .externallyCleared | .manualPause => true
  | _ => false

theorem started_before_starves_on_manual_pause : Starves surrendersStartedBefore := ⟨.manualPause, rfl, rfl⟩

theorem started_after_never_starves : ¬ Starves surrendersStartedAfter := by
  rintro ⟨r, hi, h⟩; cases r <;> simp_all [indefinite, surrendersStartedAfter]

/-- The code after the first Run is NY27's allowlist. -/
theorem code_started_is_after : blockReleases false = surrendersStartedAfter := by
  funext r; cases r <;> rfl

theorem code_never_starves_started : ¬ Starves (blockReleases false) := by
  rw [code_started_is_after]; exact started_after_never_starves

/-- Whatever the phase, no indefinite block keeps the slot. -/
theorem code_never_starves (prestart : Bool) : ¬ Starves (blockReleases prestart) := by
  cases prestart
  · exact code_never_starves_started
  · exact code_never_starves_prestart

end PrestartSlot
end SyrusModel
