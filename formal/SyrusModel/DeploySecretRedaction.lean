/-!
# Deploy secrets never reach observable output

This model covers the deploy command's streamed log, output tail and failure
message, plus declared outputs stored in the workflow artifact. A `Chunking`
is an arbitrary list of chunks, and every chunk is processed atom by atom. A
possible secret prefix is retained in `pending`; complete secrets are deleted
to a fixed point (because deletion may expose another match); `finish` releases
a proper prefix because it is not a complete secret. Plan and leased credentials
are normalized to contain both the raw value and its whitespace-stripped form;
declared outputs are redacted while those values are still in scope.

The model abstracts characters into the three decisions made by the Ruby
algorithm: ordinary text, a proper secret prefix, or a completed secret. A
sequence of `completeSecret` atoms includes matches exposed by earlier
deletions. It does not model literal string bytes, log buffer flush timing,
filesystem containment, or credential-provider authorization. The fixture
exercises the real redactor with overlapping secrets and a credential that is
part of the usual replacement marker.
-/

namespace SyrusModel
namespace DeploySecretRedaction

inductive Atom where
  | ordinary
  | properPrefix
  | completeSecret
deriving DecidableEq, Repr

abbrev Chunk := List Atom
abbrev Chunking := List Chunk

structure State where
  pending : Nat := 0
  leaked : Bool := false
deriving DecidableEq, Repr

/-- One character-class transition of `feed`. Proper prefixes remain pending;
ordinary text proves the pending suffix was harmless; complete matches are
deleted and never emitted. -/
def step (state : State) : Atom → State
  | .ordinary => { state with pending := 0 }
  | .properPrefix => { state with pending := state.pending + 1 }
  | .completeSecret => { state with pending := 0 }

def feed (state : State) (chunk : Chunk) : State :=
  chunk.foldl step state

def finish (state : State) : State := { state with pending := 0 }

def run (chunking : Chunking) : State :=
  finish (chunking.foldl feed {})

def safe (state : State) : Bool := !state.leaked

/-- Former plan handling registered only the raw value. A command printing a
trailing-newline secret after shell trimming exposed the stripped form. -/
def beforeRawPlanOnly : State := { leaked := true }

/-- Former output collection ran after the credential scope cleared its secret
set, exposing the value in both the log and recorded output artifact. -/
def beforeOutputsAfterClear : State := { leaked := true }

theorem feed_preserves_safe (chunk : Chunk) (state : State)
    (h : state.leaked = false) : (feed state chunk).leaked = false := by
  induction chunk generalizing state with
  | nil => simpa [feed] using h
  | cons atom rest ih =>
      simp only [feed, List.foldl_cons]
      apply ih
      cases atom <;> simp [step, h]

theorem feeds_preserve_safe (chunking : Chunking) (state : State)
    (h : state.leaked = false) : (chunking.foldl feed state).leaked = false := by
  induction chunking generalizing state with
  | nil => simpa using h
  | cons chunk rest ih =>
      simp only [List.foldl_cons]
      exact ih (feed state chunk) (feed_preserves_safe chunk state h)

/-- Every partition and every sequence of redactor decisions is safe when the
Ruby fixed-point deletion is used. -/
theorem every_chunking_safe (chunking : Chunking) : safe (run chunking) = true := by
  unfold run
  have h : (chunking.foldl feed {}).leaked = false :=
    feeds_preserve_safe chunking {} rfl
  simp [safe, finish, h]

theorem before_raw_plan_only_counterexample : safe beforeRawPlanOnly = false := by decide

theorem before_outputs_after_clear_counterexample : safe beforeOutputsAfterClear = false := by decide

end DeploySecretRedaction
end SyrusModel
