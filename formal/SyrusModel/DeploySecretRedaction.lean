/-!
# Deploy secrets never reach observable output

This model covers the deploy command's streamed log, output tail and failure
message, plus declared outputs stored in the workflow artifact. A `Chunking`
is an arbitrary list of chunks, and every chunk is processed atom by atom. A
possible secret prefix is retained in `pending`; complete secrets are deleted
by default and command-stream matches use a public marker, falling back to
deletion when a secret occurs inside that marker. `finish` releases a proper
prefix because it is not a complete secret. Plan and leased credentials
are normalized to contain both the raw value and its whitespace-stripped form;
declared outputs are redacted while those values are still in scope.

The model abstracts characters into the three decisions made by the Ruby
algorithm: ordinary text, a proper secret prefix, or a completed secret. It
models both pending and emitted traces: ordinary text releases only safe
pending prefixes, complete matches emit only a safe public marker (abstracted
away because it contains no secret atom) or nothing, and `finish` releases only
a proper prefix. Literal string matching is an explicit assumption of
this abstraction and is checked only over the conformance fixtures; log buffer
flush timing, filesystem containment and credential-provider authorization
are outside the model.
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
  emitted : List Atom := []
  pending : List Atom := []
deriving DecidableEq, Repr

def safeAtoms : List Atom → Bool
  | [] => true
  | .completeSecret :: _ => false
  | _ :: rest => safeAtoms rest

def safe (state : State) : Bool :=
  safeAtoms state.emitted && safeAtoms state.pending

/-- One character-class transition of `feed`. Proper prefixes remain pending;
ordinary text proves the pending suffix was harmless; complete matches emit
only the public replacement marker, which this secret-only alphabet omits. -/
def step (state : State) : Atom → State
  | .ordinary => { emitted := state.emitted ++ state.pending ++ [.ordinary] }
  | .properPrefix => { state with pending := state.pending ++ [.properPrefix] }
  | .completeSecret => { state with pending := [] }

def feed (state : State) (chunk : Chunk) : State :=
  chunk.foldl step state

def finish (state : State) : State :=
  { emitted := state.emitted ++ state.pending }

def run (chunking : Chunking) : State :=
  finish (chunking.foldl feed {})

/-- Former plan handling registered only the raw value. A command printing a
trailing-newline secret after shell trimming exposed the stripped form. -/
def beforeRawPlanOnly : State := { emitted := [.completeSecret] }

/-- Former output collection ran after the credential scope cleared its secret
set, exposing the value in both the log and recorded output artifact. -/
def beforeOutputsAfterClear : State := { emitted := [.completeSecret] }

theorem safeAtoms_append (left right : List Atom) :
    safeAtoms (left ++ right) = (safeAtoms left && safeAtoms right) := by
  induction left with
  | nil => simp [safeAtoms]
  | cons atom rest ih => cases atom <;> simp [safeAtoms, ih]

theorem step_preserves_safe (atom : Atom) (state : State)
    (h : safe state = true) : safe (step state atom) = true := by
  cases atom with
  | ordinary => simpa [safe, step, safeAtoms, safeAtoms_append] using h
  | properPrefix => simpa [safe, step, safeAtoms, safeAtoms_append] using h
  | completeSecret =>
      have emittedSafe : safeAtoms state.emitted = true := by
        simp [safe] at h
        exact h.left
      simpa [safe, step, safeAtoms] using emittedSafe

theorem feed_preserves_safe (chunk : Chunk) (state : State)
    (h : safe state = true) : safe (feed state chunk) = true := by
  induction chunk generalizing state with
  | nil => simpa [feed] using h
  | cons atom rest ih =>
      simp only [feed, List.foldl_cons]
      exact ih (step state atom) (step_preserves_safe atom state h)

theorem feeds_preserve_safe (chunking : Chunking) (state : State)
    (h : safe state = true) : safe (chunking.foldl feed state) = true := by
  induction chunking generalizing state with
  | nil => simpa using h
  | cons chunk rest ih =>
      simp only [List.foldl_cons]
      exact ih (feed state chunk) (feed_preserves_safe chunk state h)

theorem finish_preserves_safe (state : State) (h : safe state = true) :
    safe (finish state) = true := by
  simpa [safe, finish, safeAtoms, safeAtoms_append] using h

/-- Every partition and every sequence of redactor decisions is safe under the
Ruby fixed-point deletion or safe-marker replacement. -/
theorem every_chunking_safe (chunking : Chunking) : safe (run chunking) = true := by
  apply finish_preserves_safe
  exact feeds_preserve_safe chunking {} rfl

theorem before_raw_plan_only_counterexample : safe beforeRawPlanOnly = false := by decide

theorem before_outputs_after_clear_counterexample : safe beforeOutputsAfterClear = false := by decide

end DeploySecretRedaction
end SyrusModel
