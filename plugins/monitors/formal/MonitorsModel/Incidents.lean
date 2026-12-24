/-!
# Confirmation, flakes and incidents

A failed run of a monitor is repeated before anyone is told
(`Monitors::Confirmation`). A repeat that passes records a flake and nothing
else. Repeats that fail confirm the failure, which opens an incident for its
fingerprint (monitor, failing step, outcome code) or extends the open one. An
incident closes itself after two passing runs in a row. A run that is
interrupted, cancelled or a dry run never reaches `Confirmation`, so it is the
`ignored` event here and changes nothing.

The model is the list of one monitor's incidents, newest first, and the events
`Confirmation#call` turns a finished run into:

* `failedRun`: a first run failed, which breaks every open incident's streak of
  passes (`Confirmation#record_failed_run`);
* `confirmedFailure fp`: the repeats failed too (`Confirmation#confirm`);
* `passedRun`: a first run passed, one more pass for every open incident
  (`Confirmation#record_passed_run`);
* `flake`: a repeat passed (`Confirmation#record_flake`): no incident changes;
* `ignored`: a run that never counts.

Proved here:

* no incident without a confirmed failure: every event but `confirmedFailure`
  leaves the number of incidents as it was, so a monitor that has had no
  confirmed failure has none (`no_incident_without_confirmed`), and every
  incident has at least one failure (`failures_positive`);
* at most one open incident per fingerprint, whatever the events
  (`at_most_one_open_per_fingerprint`), and a confirmed failure with a
  fingerprint that is open extends that incident instead of adding one
  (`confirmed_extends_open`);
* an incident closes only after two passes in a row: a pass alone never closes
  an incident that has no pass yet (`one_pass_keeps_open`), a failed run resets
  the streak (`failure_resets_streak`), and an incident that closes had at
  least two passing runs among the events since it was opened
  (`closed_needs_two_passes`);
* a flake and an ignored run change nothing (`flake_changes_nothing`,
  `ignored_changes_nothing`).
-/

namespace MonitorsModel
namespace Incidents

/-- `Confirmation::CLOSE_AFTER_PASSES`. -/
def closeAfter : Nat := 2

/-- One `Monitors::Incident`: its fingerprint, whether it is open, its
`consecutive_passes` and its `failure_count`. -/
structure Incident where
  fingerprint : Nat
  isOpen : Bool
  passes : Nat
  failures : Nat
  deriving DecidableEq, Repr

inductive Event where
  | failedRun
  | confirmedFailure (fingerprint : Nat)
  | passedRun
  | flake
  | ignored
  deriving DecidableEq, Repr

/-- An open incident with this fingerprint (`Incident.open_with`). -/
def isOpenFp (fp : Nat) (i : Incident) : Bool := i.isOpen && i.fingerprint == fp

/-- A passing first run: one more pass for an open incident, and it closes at
`closeAfter` (`Incident#record_pass`). -/
def passIncident (i : Incident) : Incident :=
  if i.isOpen then
    if closeAfter ≤ i.passes + 1 then { i with isOpen := false, passes := i.passes + 1 }
    else { i with passes := i.passes + 1 }
  else i

/-- A failed first run breaks the streak of an open incident (`Incident#record_failure`). -/
def failIncident (i : Incident) : Incident :=
  if i.isOpen then { i with passes := 0 } else i

/-- A confirmed failure with this fingerprint extends the open incident that has it
(`Incident#extend_with`). -/
def extendIncident (fp : Nat) (i : Incident) : Incident :=
  if isOpenFp fp i then { i with passes := 0, failures := i.failures + 1 } else i

/-- What one event does to one incident. -/
def stepOne (i : Incident) : Event → Incident
  | .failedRun => failIncident i
  | .confirmedFailure fp => extendIncident fp i
  | .passedRun => passIncident i
  | .flake => i
  | .ignored => i

/-- What one event does to a monitor's incidents. A confirmed failure whose
fingerprint is not open opens a new incident (`Confirmation#confirm`). -/
def apply (w : List Incident) (e : Event) : List Incident :=
  match e with
  | .confirmedFailure fp =>
    if 0 < w.countP (isOpenFp fp) then w.map (stepOne · e)
    else ⟨fp, true, 0, 1⟩ :: w
  | _ => w.map (stepOne · e)

def run (w : List Incident) (es : List Event) : List Incident := es.foldl apply w

def isConfirmed : Event → Bool
  | .confirmedFailure _ => true
  | _ => false

/-- How many open incidents have this fingerprint. -/
def openCount (fp : Nat) (w : List Incident) : Nat := w.countP (isOpenFp fp)

/-! ## At most one open incident per fingerprint -/

theorem isOpenFp_extend (fp fp' : Nat) (i : Incident) :
    isOpenFp fp' (extendIncident fp i) = isOpenFp fp' i := by
  unfold extendIncident isOpenFp
  split <;> simp_all

theorem isOpenFp_fail (fp : Nat) (i : Incident) :
    isOpenFp fp (failIncident i) = isOpenFp fp i := by
  unfold failIncident isOpenFp
  split <;> simp_all

theorem isOpenFp_pass_le (fp : Nat) (i : Incident) :
    isOpenFp fp (passIncident i) = true → isOpenFp fp i = true := by
  unfold passIncident isOpenFp
  split <;> (try split) <;> simp_all

theorem openCount_map_extend (fp fp' : Nat) (w : List Incident) :
    openCount fp' (w.map (extendIncident fp)) = openCount fp' w := by
  unfold openCount
  rw [List.countP_map]
  congr 1
  funext i
  simp [Function.comp, isOpenFp_extend]

theorem openCount_map_fail (fp : Nat) (w : List Incident) :
    openCount fp (w.map failIncident) = openCount fp w := by
  unfold openCount
  rw [List.countP_map]
  congr 1
  funext i
  simp [Function.comp, isOpenFp_fail]

theorem openCount_map_pass_le (fp : Nat) (w : List Incident) :
    openCount fp (w.map passIncident) ≤ openCount fp w := by
  unfold openCount
  rw [List.countP_map]
  apply List.countP_mono_left
  intro i _ h
  exact isOpenFp_pass_le fp i h

/-- At most one open incident per fingerprint is kept by every event. -/
theorem at_most_one_open_per_fingerprint (w : List Incident) (e : Event)
    (h : ∀ fp, openCount fp w ≤ 1) : ∀ fp, openCount fp (apply w e) ≤ 1 := by
  intro fp'
  cases e with
  | failedRun =>
    simp only [apply, stepOne]
    rw [openCount_map_fail]; exact h fp'
  | passedRun =>
    simp only [apply, stepOne]
    exact Nat.le_trans (openCount_map_pass_le fp' w) (h fp')
  | flake =>
    simp only [apply, stepOne, List.map_id']
    exact h fp'
  | ignored =>
    simp only [apply, stepOne, List.map_id']
    exact h fp'
  | confirmedFailure fp =>
    unfold apply
    by_cases hex : 0 < w.countP (isOpenFp fp)
    · simp only [hex, ite_true, stepOne]
      rw [openCount_map_extend]; exact h fp'
    · simp only [hex, ite_false]
      have hzero : w.countP (isOpenFp fp) = 0 := by omega
      unfold openCount
      rw [List.countP_cons]
      by_cases hfp : fp' = fp
      · subst hfp
        simp [isOpenFp, hzero]
      · have hne : ¬ fp = fp' := fun h => hfp h.symm
        have := h fp'
        unfold openCount at this
        simp [isOpenFp, hne]
        omega

theorem run_at_most_one_open (w : List Incident) (es : List Event)
    (h : ∀ fp, openCount fp w ≤ 1) : ∀ fp, openCount fp (run w es) ≤ 1 := by
  induction es generalizing w with
  | nil => simpa [run] using h
  | cons e rest ih =>
    exact ih (apply w e) (at_most_one_open_per_fingerprint w e h)

/-- A confirmed failure whose fingerprint is open adds no incident. -/
theorem confirmed_extends_open (w : List Incident) (fp : Nat) (h : 0 < w.countP (isOpenFp fp)) :
    (apply w (.confirmedFailure fp)).length = w.length := by
  simp [apply, h]

/-! ## No incident without a confirmed failure -/

theorem length_apply_of_not_confirmed (w : List Incident) (e : Event) (h : isConfirmed e = false) :
    (apply w e).length = w.length := by
  cases e <;> simp_all [apply, isConfirmed]

theorem no_incident_without_confirmed (w : List Incident) (es : List Event)
    (h : ∀ e ∈ es, isConfirmed e = false) : (run w es).length = w.length := by
  induction es generalizing w with
  | nil => rfl
  | cons e rest ih =>
    have he := h e (by simp)
    have hr : ∀ e' ∈ rest, isConfirmed e' = false := fun e' hm => h e' (by simp [hm])
    simp only [run, List.foldl] at ih ⊢
    rw [ih (apply w e) hr, length_apply_of_not_confirmed w e he]

/-- A monitor with no confirmed failure has no incident. -/
theorem none_without_confirmed (es : List Event) (h : ∀ e ∈ es, isConfirmed e = false) :
    run [] es = [] := by
  have := no_incident_without_confirmed [] es h
  exact List.length_eq_zero_iff.mp (by simpa using this)

/-- Every incident has at least one failure. -/
theorem failures_positive (w : List Incident) (e : Event) (h : ∀ i ∈ w, 1 ≤ i.failures) :
    ∀ i ∈ apply w e, 1 ≤ i.failures := by
  intro i hi
  cases e with
  | confirmedFailure fp =>
    unfold apply at hi
    by_cases hex : 0 < w.countP (isOpenFp fp)
    · simp only [hex, ite_true, List.mem_map] at hi
      obtain ⟨j, hj, rfl⟩ := hi
      have := h j hj
      simp only [stepOne, extendIncident]
      split <;> simp_all
    · simp only [hex, ite_false, List.mem_cons] at hi
      rcases hi with rfl | hi
      · simp
      · exact h i hi
  | failedRun =>
    simp only [apply, stepOne, List.mem_map] at hi
    obtain ⟨j, hj, rfl⟩ := hi
    have := h j hj
    simp only [failIncident]; split <;> simp_all
  | passedRun =>
    simp only [apply, stepOne, List.mem_map] at hi
    obtain ⟨j, hj, rfl⟩ := hi
    have := h j hj
    simp only [passIncident]; split <;> (try split) <;> simp_all
  | flake =>
    simp [apply, stepOne] at hi
    exact h i hi
  | ignored =>
    simp [apply, stepOne] at hi
    exact h i hi

/-! ## Closing takes two passes in a row -/

/-- A pass never closes an open incident that has no pass yet. -/
theorem one_pass_keeps_open (i : Incident) (ho : i.isOpen = true) (hp : i.passes = 0) :
    (passIncident i).isOpen = true := by
  simp [passIncident, ho, hp, closeAfter]

/-- A failed run resets the streak of an open incident. -/
theorem failure_resets_streak (i : Incident) (ho : i.isOpen = true) :
    (stepOne i .failedRun).passes = 0 := by
  simp [stepOne, failIncident, ho]

/-- An open incident closes only on a pass that follows a pass. -/
theorem close_needs_prior_pass (i : Incident) (ho : i.isOpen = true)
    (hc : (passIncident i).isOpen = false) : 1 ≤ i.passes := by
  unfold passIncident at hc
  simp only [ho, ite_true] at hc
  split at hc <;> simp_all [closeAfter] <;> omega

/-- What the events do to one incident. -/
def runOne (i : Incident) (es : List Event) : Incident := es.foldl stepOne i

def passCount (es : List Event) : Nat := es.countP (· == Event.passedRun)

/-- An incident that is open with at most one pass and closes under the events
had two passes among them, counting the pass it already had. -/
theorem closed_needs_two_passes (i : Incident) (es : List Event)
    (ho : i.isOpen = true) (hp : i.passes + 1 ≤ closeAfter)
    (hc : (runOne i es).isOpen = false) : closeAfter ≤ i.passes + passCount es := by
  induction es generalizing i with
  | nil => simp [runOne, ho] at hc
  | cons e rest ih =>
    simp only [runOne, List.foldl] at hc ih ⊢
    unfold passCount at *
    cases e with
    | passedRun =>
      by_cases hcl : closeAfter ≤ i.passes + 1
      · simp; omega
      · have hopen : (stepOne i .passedRun).isOpen = true := by
          simp [stepOne, passIncident, ho, hcl]
        have hpass : (stepOne i .passedRun).passes = i.passes + 1 := by
          simp [stepOne, passIncident, ho, hcl]
        have := ih (stepOne i .passedRun) hopen (by omega) hc
        simp only [List.countP_cons]
        simp [hpass] at this ⊢
        omega
    | failedRun =>
      have hopen : (stepOne i .failedRun).isOpen = true := by simp [stepOne, failIncident, ho]
      have hpass : (stepOne i .failedRun).passes = 0 := failure_resets_streak i ho
      have := ih (stepOne i .failedRun) hopen (by rw [hpass]; simp [closeAfter]) hc
      simp only [List.countP_cons]
      simp [hpass] at this ⊢
      omega
    | confirmedFailure fp =>
      by_cases hfp : isOpenFp fp i = true
      · have hopen : (stepOne i (.confirmedFailure fp)).isOpen = true := by
          simp [stepOne, extendIncident, hfp, ho]
        have hpass : (stepOne i (.confirmedFailure fp)).passes = 0 := by
          simp [stepOne, extendIncident, hfp]
        have := ih (stepOne i (.confirmedFailure fp)) hopen (by rw [hpass]; simp [closeAfter]) hc
        simp only [List.countP_cons]
        simp [hpass] at this ⊢
        omega
      · have hs : stepOne i (.confirmedFailure fp) = i := by simp [stepOne, extendIncident, hfp]
        rw [hs] at hc
        have := ih i ho hp hc
        simp only [List.countP_cons]
        simp at this ⊢
        omega
    | flake =>
      have := ih i ho hp hc
      simp only [List.countP_cons]
      simp at this ⊢
      omega
    | ignored =>
      have := ih i ho hp hc
      simp only [List.countP_cons]
      simp at this ⊢
      omega

/-- `Monitor#flake_count`: one for every flake (`Confirmation#record_flake`). -/
def flakeCount (es : List Event) : Nat := es.countP (· == Event.flake)

/-! ## A flake and an ignored run change nothing -/

theorem flake_changes_nothing (w : List Incident) : apply w .flake = w := by
  simp [apply, stepOne]

theorem ignored_changes_nothing (w : List Incident) : apply w .ignored = w := by
  simp [apply, stepOne]

end Incidents
end MonitorsModel
