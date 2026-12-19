/-!
# Disabled services are removed only from a complete desired view

This models one `ManagedDriver#remove_unwanted` pass: a complete desired-name
set, the manager's full listing, and failure either while listing or after any
number of successful removals. It also models `DesiredServiceCollection#all`
and `Services.reconcile!` deciding whether a destructive pass may begin.

Proved over lists of any size and every removal prefix: desired services
(including a service whose spec later fails to build) are never removed; the
first full pass removes every disabled service; a partial failure removes only
unwanted services and the next full pass finishes; and an incomplete desired
view performs no removals. `before_partial_view_removes_wanted` is the paired
counterexample for the former caller, which treated a provider-definition
failure as an omitted contribution and reconciled the remaining partial view.

The manager listing is assumed to be a full snapshot when it answers. Its API
has no pagination; a list error is represented by `none` and changes nothing.
-/

namespace PluginRuntimeModel
namespace UnwantedRemoval

abbrev Service := Nat

/-- Services which the manager would remove, in listing order. -/
def candidates (desired running : List Service) : List Service :=
  running.filter fun service => !desired.contains service

/-- A manager failure after `budget` removals leaves the remaining services.
`none` means listing failed before any removal. -/
def pass (desired : List Service) (listing : Option (List Service)) (budget : Nat) : List Service :=
  match listing with
  | none => []
  | some running => (candidates desired running).take budget

/-- The manager state after applying every successful removal request in a
pass. Removing a service name removes it from the running set; a list failure
therefore preserves the original state. -/
def remaining (desired running : List Service) (listingAnswered : Bool) (budget : Nat) : List Service :=
  if listingAnswered then
    running.filter fun service => !(pass desired (some running) budget).contains service
  else
    running

/-- The caller only permits cleanup after every desired collection was built. -/
def safePass (complete : Bool) (desired running : List Service) (budget : Nat) : List Service :=
  if complete then pass desired (some running) budget else []

theorem removed_is_unwanted {desired running : List Service} {budget : Nat} {service : Service}
    (h : service ∈ pass desired (some running) budget) : service ∉ desired := by
  simp only [pass] at h
  have hc : service ∈ candidates desired running := List.mem_of_mem_take h
  exact (by simpa [candidates] using hc : service ∈ running ∧ service ∉ desired).2

theorem desired_never_removed {desired running : List Service} {budget : Nat} {service : Service}
    (hw : service ∈ desired) : service ∉ pass desired (some running) budget := by
  intro hr
  exact (removed_is_unwanted hr) hw

theorem list_failure_removes_nothing (desired : List Service) (budget : Nat) :
    pass desired none budget = [] := by rfl

theorem list_failure_preserves_state (desired running : List Service) (budget : Nat) :
    remaining desired running false budget = running := by rfl

theorem incomplete_view_removes_nothing (desired running : List Service) (budget : Nat) :
    safePass false desired running budget = [] := by rfl

theorem full_pass_removes_every_unwanted {desired running : List Service} {service : Service}
    (hr : service ∈ running) (hw : service ∉ desired) :
    service ∈ pass desired (some running) running.length := by
  simp only [pass, candidates]
  rw [List.take_of_length_le (List.length_filter_le ..)]
  simp [hr, hw]

/-- Anything removed before a manager failure was unwanted, and therefore is
also in the removal set of the next full pass over the original listing. -/
theorem partial_failure_only_makes_safe_progress {desired running : List Service} {budget : Nat}
    {service : Service} (h : service ∈ pass desired (some running) budget) :
    service ∈ pass desired (some running) running.length := by
  have hc : service ∈ candidates desired running := List.mem_of_mem_take h
  have parts : service ∈ running ∧ service ∉ desired := by simpa [candidates] using hc
  exact full_pass_removes_every_unwanted parts.1 parts.2

/-- Applying a partial pass preserves every desired running service. -/
theorem partial_failure_preserves_desired {desired running : List Service} {budget : Nat}
    {service : Service} (hr : service ∈ running) (hw : service ∈ desired) :
    service ∈ remaining desired running true budget := by
  simp [remaining, hr, desired_never_removed hw]

/-- A full pass changes the manager state to exactly the desired services that
were running when the pass began. -/
theorem full_pass_remaining (desired running : List Service) :
    remaining desired running true running.length =
      running.filter fun service => desired.contains service := by
  simp only [remaining, ite_true, pass, candidates]
  rw [List.take_of_length_le (List.length_filter_le ..)]
  apply List.filter_congr
  intro service hr
  simp [hr]

/-- After any partial failure, a full retry over the actual remaining manager
state finishes cleanup: every service left running is desired. -/
theorem next_full_pass_finishes {desired running : List Service} {budget : Nat}
    {service : Service}
    (h : service ∈ remaining desired (remaining desired running true budget) true
      (remaining desired running true budget).length) :
    service ∈ desired := by
  rw [full_pass_remaining] at h
  simpa using (List.mem_filter.mp h).2

/-- The old caller allowed a failed provider definition to omit service 1 from
the desired view, so a full pass removed that still-wanted service. -/
theorem before_partial_view_removes_wanted :
    1 ∈ safePass true [2] [1, 2] 2 := by decide

/-- A spec-build failure occurs after collection and therefore does not make
the view incomplete: the name remains desired and cannot be removed. -/
theorem failed_spec_name_is_preserved :
    1 ∉ safePass true [1, 2] [1, 2, 3] 3 := by decide

end UnwantedRemoval
end PluginRuntimeModel
