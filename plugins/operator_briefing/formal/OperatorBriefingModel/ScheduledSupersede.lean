/-!
# A scheduled briefing never leaves a user without a live briefing (F232)

`OperatorBriefing::Scheduler` locks a user's briefing settings and, inside
that transaction, generates each subscribed repository's briefing,
rescuing and logging each failure. `Generator#generate!` supersedes the
current live briefing (closing its Job) and then creates and launches the
replacement, inside a `Jobs.transaction`. That transaction joined the
scheduler's, so a generation that failed after the close still committed
it: the user was left with no live briefing until a later tick
(`before_left_without_briefing`). Each generation now runs in its own
savepoint.

Proved over every step a generation can fail at (none, before the close,
after the close, after creating the replacement) and both starting states:
the user ends with a live briefing whenever they started with one
(`never_left_without_briefing`), and with exactly one at most
(`at_most_one_live`); a successful generation replaces the old one
(`success_replaces`).
-/

namespace OperatorBriefingModel
namespace ScheduledSupersede

/-- Where the generation fails, if at all. -/
inductive Fail where | none | beforeClose | afterClose | afterCreate
  deriving DecidableEq, Repr

structure S where
  oldLive : Bool
  newLive : Bool
  deriving DecidableEq, Repr

/-- The generation's writes, cut off where it fails. -/
def writes (s : S) : Fail → S
  | .none => { oldLive := false, newLive := true }
  | .beforeClose => s
  | .afterClose => { s with oldLive := false }
  | .afterCreate => { oldLive := false, newLive := true }

/-- What commits: with a savepoint a failure rolls the generation back;
joined to the scheduler's transaction, the rescued failure's writes commit.
A replacement created but never launched is a live Job either way. -/
def commit (savepoint : Bool) (s : S) (f : Fail) : S :=
  if savepoint && f != .none then s else writes s f

def fails : List Fail := [.none, .beforeClose, .afterClose, .afterCreate]
def starts : List S := [⟨true, false⟩, ⟨false, false⟩]
def live (s : S) : Nat := (if s.oldLive then 1 else 0) + (if s.newLive then 1 else 0)

theorem never_left_without_briefing :
    starts.all (fun s => fails.all fun f => !s.oldLive || live (commit true s f) ≥ 1) = true := by decide

theorem at_most_one_live :
    starts.all (fun s => fails.all fun f => live (commit true s f) ≤ 1) = true := by decide

theorem success_replaces :
    starts.all (fun s => commit true s .none == ⟨false, true⟩) = true := by decide

theorem before_left_without_briefing :
    live (commit false ⟨true, false⟩ .afterClose) = 0 := by decide

end ScheduledSupersede
end OperatorBriefingModel
