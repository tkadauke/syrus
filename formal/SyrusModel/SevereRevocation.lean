/-!
# Severe runtime-image revocation

This models one digest-pinned agent process, registration before the OS spawn,
pid persistence (including failure), severe revocation, kill polling, and the
pidless orphan reaper. The fixed reaper does not infer that a digest-pinned
agent is dead from a missing pid: the row remains the revocation kill channel.

`safe_after_every_schedule` proves, by induction over an arbitrary list of
actions, both requested properties: after severe revocation commits, a process
that launched is kill-requested; and a live process is not marked finished by
the pidless reaper. `before_pidless_reap_can_hide_a_live_process` retains the
reachable counterexample for the old reaper, whose `running` filter then also
made the later revocation miss the row.
-/

namespace SyrusModel
namespace SevereRevocation

structure S where
  revoked : Bool
  registered : Bool
  launched : Bool
  pidRecorded : Bool
  killRequested : Bool
  finished : Bool
  deriving DecidableEq, Repr

inductive Action where
  | register | launch | recordPid (succeeds : Bool) | revoke | reapPidless | pollKill
  deriving DecidableEq, Repr

def init : S := ⟨false, false, false, false, false, false⟩

/-- Registration and revocation serialize on the matching RuntimeImage rows.
Registration after revocation is therefore refused. -/
def register (s : S) : S :=
  if s.revoked || s.registered then s else { s with registered := true }

def launch (s : S) : S :=
  if s.registered && !s.launched then { s with launched := true } else s

/-- A failed pid write leaves the live process pidless. -/
def recordPid (succeeds : Bool) (s : S) : S :=
  if s.launched && succeeds then { s with pidRecorded := true } else s

/-- Severe revocation marks every still-running registered row on the digest. -/
def revoke (s : S) : S :=
  { s with revoked := true, killRequested := s.killRequested || (s.registered && !s.finished) }

/-- Fixed behavior: this model's digest-pinned agent is outside the pidless
reaper relation, whether pid persistence succeeded or failed. -/
def reapPidless (s : S) : S := s

def pollKill (s : S) : S :=
  if s.launched && s.killRequested then { s with launched := false } else s

def step (s : S) : Action → S
  | .register => register s
  | .launch => launch s
  | .recordPid succeeds => recordPid succeeds s
  | .revoke => revoke s
  | .reapPidless => reapPidless s
  | .pollKill => pollKill s

def Safe (s : S) : Prop :=
  s.finished = false ∧
  (s.launched = true → s.registered = true) ∧
  (s.revoked = true → s.registered = false ∨ s.killRequested = true) ∧
  (s.revoked = true → s.launched = false ∨ s.killRequested = true) ∧
  (s.launched = true → s.finished = false)

theorem init_safe : Safe init := by simp [Safe, init]

set_option linter.unusedSimpArgs false in
theorem step_preserves_safe (s : S) (a : Action) (h : Safe s) : Safe (step s a) := by
  rcases s with ⟨revoked, registered, launched, pidRecorded, killRequested, finished⟩
  cases revoked <;> cases registered <;> cases launched <;> cases pidRecorded <;>
    cases killRequested <;> cases finished <;> cases a with
  | register => simp_all [step, register, launch, recordPid, revoke, reapPidless, pollKill, Safe]
  | launch => simp_all [step, register, launch, recordPid, revoke, reapPidless, pollKill, Safe]
  | recordPid succeeds =>
    cases succeeds <;> simp_all [step, register, launch, recordPid, revoke, reapPidless, pollKill, Safe]
  | revoke => simp_all [step, register, launch, recordPid, revoke, reapPidless, pollKill, Safe]
  | reapPidless => simp_all [step, register, launch, recordPid, revoke, reapPidless, pollKill, Safe]
  | pollKill => simp_all [step, register, launch, recordPid, revoke, reapPidless, pollKill, Safe]

theorem run_preserves_safe (s : S) (actions : List Action) (h : Safe s) :
    Safe (actions.foldl step s) := by
  induction actions generalizing s with
  | nil => simpa
  | cons action rest ih =>
    simp only [List.foldl_cons]
    exact ih (step s action) (step_preserves_safe s action h)

theorem safe_after_every_schedule (actions : List Action) :
    Safe (actions.foldl step init) := by
  exact run_preserves_safe init actions init_safe

/-! Historical behavior and its reachable violation. -/

def beforeReapPidless (s : S) : S :=
  if s.registered && !s.pidRecorded then { s with finished := true } else s

def beforeRevoke (s : S) : S :=
  { s with revoked := true, killRequested := s.killRequested || (s.registered && !s.finished) }

theorem before_pidless_reap_can_hide_a_live_process :
    let registered := register init
    let live := launch registered
    let pidWriteFailed := recordPid false live
    let reaped := beforeReapPidless pidWriteFailed
    let revoked := beforeRevoke reaped
    revoked.launched = true ∧ revoked.finished = true ∧ revoked.killRequested = false := by
  decide

end SevereRevocation
end SyrusModel
