/-!
# One open investigation per alerting host, and one per alert per window

`AlertmanagerInvestigations::Poller#process` turns a firing alert into an
investigation Job. Before creating it, it checks, without and then again
under the plugin record's row lock: no investigation (created, deferred or
failed) for the alert's fingerprint within the rate-limit window, no open
investigation for the alert's host, the per-repository open limit, and the
per-tick limit. The Job and its investigation row are created in that lock's
transaction, so a failure rolls both back.

Proved over every interleaving of two pollers (overlapping ticks) handling
the same alert, or two alerts on the same host, each either resolving its
runbook or failing to: at most one investigation Job is created
(`one_job_per_host`), and every attempt leaves at most one row for its
fingerprint within the window (`one_row_per_fingerprint`). The unlocked
pre-checks alone would not suffice (`unlocked_creates_two`).

A failed runbook resolution (`record_resolution_failure`) re-checks only
the fingerprint under the lock, not the host, and so does the model's failed
path: a failure on a host another alert has just opened a Job for still
records its row. `Poller#process_alert`, a
savepointed variant of `process`, is never called; each `process` already
runs in its own lock transaction.
-/

namespace AlertmanagerInvestigationsModel
namespace OneInvestigation

/-- A poller's handling of one alert: the unlocked pre-check, then the
locked re-check and create. `fp` is the alert's fingerprint; both alerts
share the host. -/
inductive Ev where
  | precheck (p : Fin 2)
  | lockedCreate (p : Fin 2)
  deriving DecidableEq, Repr

structure S where
  /-- Rows (any status) per fingerprint within the window. -/
  rows : Fin 2 → Nat
  /-- Open investigation Jobs on the host. -/
  openJobs : Nat
  /-- Each poller's pre-check said "go". -/
  passed : Fin 2 → Option Bool

def upd {α} (f : Fin 2 → α) (i : Fin 2) (v : α) : Fin 2 → α := fun j => if j = i then v else f j

/-- `fp p`: the fingerprint poller `p` handles; `ok p`: whether its runbook
resolves (otherwise it records a failed outcome). -/
def step (locked : Bool) (fp : Fin 2 → Fin 2) (ok : Fin 2 → Bool) (s : S) : Ev → S
  | .precheck p => { s with passed := upd s.passed p (some (s.rows (fp p) == 0 && s.openJobs == 0)) }
  | .lockedCreate p =>
    match s.passed p with
    | some true =>
      -- the created path re-checks the fingerprint and the host; the failed
      -- path (`record_resolution_failure`) only the fingerprint
      let still := s.rows (fp p) == 0 && (!ok p || s.openJobs == 0)
      if locked && !still then s
      else if ok p then { s with rows := upd s.rows (fp p) (s.rows (fp p) + 1), openJobs := s.openJobs + 1 }
      else { s with rows := upd s.rows (fp p) (s.rows (fp p) + 1) }
    | _ => s

def run (locked : Bool) (fp : Fin 2 → Fin 2) (ok : Fin 2 → Bool) (s : S) : List Ev → S
  | [] => s
  | e :: es => run locked fp ok (step locked fp ok s e) es

def merge : List Ev → List Ev → List (List Ev)
  | [], ys => [ys]
  | xs, [] => [xs]
  | x :: xs, y :: ys => (merge xs (y :: ys)).map (x :: ·) ++ (merge (x :: xs) ys).map (y :: ·)

def orders : List (List Ev) := merge [.precheck 0, .lockedCreate 0] [.precheck 1, .lockedCreate 1]

def init : S := ⟨fun _ => 0, 0, fun _ => none⟩

def fps : List (Fin 2 → Fin 2) := [fun _ => 0, fun p => p]
def oks : List (Fin 2 → Bool) :=
  [true, false].flatMap fun a => [true, false].map fun b => fun p => if p = 0 then a else b

def outcomes (locked : Bool) : List (S × (Fin 2 → Fin 2)) :=
  fps.flatMap fun fp => oks.flatMap fun ok => orders.map fun es => (run locked fp ok init es, fp)

def check1 (_ : Unit) : Bool := (outcomes true).all fun (s, _) => s.openJobs ≤ 1
def check2 (_ : Unit) : Bool := (outcomes true).all fun (s, _) => s.rows 0 ≤ 1 && s.rows 1 ≤ 1
def check3 (_ : Unit) : Bool := (outcomes false).any fun (s, _) => s.openJobs == 2

theorem one_job_per_host : check1 () = true := by native_decide
theorem one_row_per_fingerprint : check2 () = true := by native_decide
theorem unlocked_creates_two : check3 () = true := by native_decide

end OneInvestigation
end AlertmanagerInvestigationsModel
