/-!
# Relay media and bytes stay bound to their worker

`RuntimeRelay::Hub::Link#session_owned?` accepts a numeric session reference
only when the corresponding `RuntimeSession` names the connected worker.  If
the numeric record does not exist, and for every opaque reference, it accepts
only a `RuntimeRelayCall` addressed to that worker.  `handle` applies that
decision before publishing media or appending bytes.

No suspected Ruby bug reproduces: a runtime session owned by another worker
is rejected even if that worker reports it, and calls are queried with both
the worker and session reference.  The model deliberately gives an existing
numeric runtime record precedence over a call, matching the early return in
Ruby.

The rendered media and byte names use `:` and `/` delimiters.  Their
injectivity therefore has the explicit premise supplied by
`Protocol::KEY_PATTERN`: worker keys contain neither delimiter.  Session
references are represented below as opaque atoms; at the protocol boundary
they are separate frame fields, so the constructors are the delimiter-safe
parse of the rendered strings.  The fixture additionally compares the real
renderings for representative valid keys and session references.
-/

namespace SyrusModel
namespace RelaySessionBinding

/-- The database facts read by `session_owned?`. -/
structure OwnershipInput where
  numericRef : Bool
  runtimeExists : Bool
  runtimeOwned : Bool
  workerCallExists : Bool
  deriving DecidableEq, Repr

/-- `Hub::Link#session_owned?`, including numeric-record precedence. -/
def sessionOwned (i : OwnershipInput) : Bool :=
  if i.numericRef && i.runtimeExists then i.runtimeOwned else i.workerCallExists

/-- Both media and bytes pass through the same ownership decision in `handle`. -/
def acceptsMedia (i : OwnershipInput) : Bool := sessionOwned i
def acceptsBytes (i : OwnershipInput) : Bool := sessionOwned i

theorem accepted_only_when_owned (i : OwnershipInput) :
    acceptsMedia i = true ∨ acceptsBytes i = true → sessionOwned i = true := by
  simp [acceptsMedia, acceptsBytes]

/-- Parsed names after applying the delimiter-safety premise.  Distinct
constructors reflect the distinct `:` media namespace and `/` byte scope. -/
inductive ScopedName (Worker Session : Type) where
  | media (worker : Worker) (session : Session)
  | bytes (worker : Worker) (session : Session)
  deriving DecidableEq, Repr

theorem media_name_injective {Worker Session : Type} [DecidableEq Worker] [DecidableEq Session]
    (w w' : Worker) (s s' : Session)
    (h : ScopedName.media w s = ScopedName.media w' s') : w = w' ∧ s = s' := by
  cases h
  exact ⟨rfl, rfl⟩

theorem byte_scope_injective {Worker Session : Type} [DecidableEq Worker] [DecidableEq Session]
    (w w' : Worker) (s s' : Session)
    (h : ScopedName.bytes w s = ScopedName.bytes w' s') : w = w' ∧ s = s' := by
  cases h
  exact ⟨rfl, rfl⟩

def mediaName (worker session : String) : String :=
  "runtime_relay:media:" ++ worker ++ ":" ++ session

def byteScope (worker session : String) : String := worker ++ "/" ++ session

end RelaySessionBinding
end SyrusModel
