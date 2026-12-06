import AlertmanagerInvestigationsModel.OneInvestigation
import SyrusModel.Oracle.Protocol

/-!
# The alertmanager_investigations decisions as oracle models (formal/ORACLE.md)

Served by `alertmanager_investigations_oracle`
(`AlertmanagerInvestigationsModel.Oracle`); `formal/regenerate-fixtures`
writes `plugins/alertmanager_investigations/formal/fixtures/<name>.json`,
which the specs under `plugins/alertmanager_investigations/spec/formal/`
compare with the Ruby.

* `one_investigation`: `OneInvestigation.run true` from `init`, over every
  interleaving of two pollers' pre-check and locked create, with both
  alerts on one host and either one fingerprint or two, and each runbook
  resolving or not: the 48 runs `one_job_per_host` and
  `one_row_per_fingerprint` quantify over.
-/

namespace AlertmanagerInvestigationsModel
namespace Conformance

open Lean SyrusModel.Oracle OneInvestigation

/-! ## `one_investigation`: `AlertmanagerInvestigations::Poller#call` (`process`, `record_resolution_failure`) -/

structure PollerEvent where
  /-- Which of the two pollers, 0 or 1. -/
  poller : Nat
  /-- `"precheck"`: the unlocked checks, up to resolving the runbook.
  `"locked_create"`: the locked re-check and the create (or failed row). -/
  event : String
  deriving ToJson, FromJson

structure OneInvestigationInput where
  events : List PollerEvent
  /-- The fingerprint (0 or 1) each poller's alert carries; both share a host. -/
  fingerprints : List Nat
  /-- Whether each poller's runbook resolves. -/
  resolves : List Bool
  deriving ToJson, FromJson

structure OneInvestigationOutput where
  /-- Investigation rows (any status) for fingerprint 0 and fingerprint 1. -/
  rows : List Nat
  /-- Open investigation Jobs on the host. -/
  open_jobs : Nat
  deriving ToJson, FromJson

def pollerOf (n : Nat) : Except String (Fin 2) :=
  if h : n < 2 then pure ⟨n, h⟩ else throw s!"poller {n} out of range"

def eventOf (e : PollerEvent) : Except String Ev := do
  let p ← pollerOf e.poller
  match e.event with
  | "precheck" => pure (.precheck p)
  | "locked_create" => pure (.lockedCreate p)
  | other => throw s!"unknown event {other.quote}"

def eventToJson : Ev → PollerEvent
  | .precheck p => ⟨p.val, "precheck"⟩
  | .lockedCreate p => ⟨p.val, "locked_create"⟩

def pair {α : Type} (what : String) : List α → Except String (α × α)
  | [a, b] => pure (a, b)
  | _ => throw s!"{what} must have two entries"

def oneInvestigationAnswer (i : OneInvestigationInput) : Except String OneInvestigationOutput := do
  let es ← i.events.mapM eventOf
  let (f0, f1) ← pair "fingerprints" i.fingerprints
  let f0 ← pollerOf f0
  let f1 ← pollerOf f1
  let (r0, r1) ← pair "resolves" i.resolves
  let fp : Fin 2 → Fin 2 := fun p => if p = 0 then f0 else f1
  let ok : Fin 2 → Bool := fun p => if p = 0 then r0 else r1
  let s := run true fp ok init es
  pure { rows := [s.rows 0, s.rows 1], open_jobs := s.openJobs }

/-- The inputs `outcomes true` runs, in its order. -/
def inputs : List OneInvestigationInput :=
  [[0, 0], [0, 1]].flatMap fun fingerprints =>
    [[true, true], [true, false], [false, true], [false, false]].flatMap fun resolves =>
      orders.map fun es => ⟨es.map eventToJson, fingerprints, resolves⟩

def oneInvestigation : Model :=
  Model.ofPartial "one_investigation" .fixture oneInvestigationAnswer inputs

/-- The alertmanager_investigations models, in fixture order. -/
def models : List Model := [oneInvestigation]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard oneInvestigation.fixtureInputs.length == 48
-- The fixture's runs are the ones the theorems are about.
#guard (inputs.filterMap fun i => (oneInvestigationAnswer i).toOption).map (fun o => (o.rows, o.open_jobs)) ==
  (outcomes true).map fun (s, _) => ([s.rows 0, s.rows 1], s.openJobs)
-- `one_job_per_host` and `one_row_per_fingerprint`.
#guard inputs.all fun i => match oneInvestigationAnswer i with
  | .ok o => o.open_jobs ≤ 1 && o.rows.all (· ≤ 1)
  | .error _ => false
-- A failure on a host another alert has just opened a Job for still records its row.
#guard (oneInvestigationAnswer ⟨[⟨0, "precheck"⟩, ⟨1, "precheck"⟩, ⟨0, "locked_create"⟩, ⟨1, "locked_create"⟩],
  [0, 1], [true, false]⟩).toOption.map (·.rows) == some [1, 1]
#guard (oneInvestigationAnswer ⟨[], [0, 2], [true, true]⟩).toOption.isNone

end Conformance
end AlertmanagerInvestigationsModel
