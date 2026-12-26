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
references may contain either delimiter; delimiter safety is required only of
worker keys.  The fixture additionally compares the real renderings for
representative valid keys and session references.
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

def mediaName (worker session : String) : String :=
  "runtime_relay:media:" ++ worker ++ ":" ++ session

def byteScope (worker session : String) : String := worker ++ "/" ++ session

/-- The part of `Protocol::KEY_PATTERN` needed by namespace rendering. -/
def DelimiterFree (delimiter : Char) (worker : String) : Prop :=
  delimiter ∉ worker.toList

/-- A delimiter uniquely separates two delimiter-free prefixes, even when the
suffix itself contains the delimiter. -/
private theorem delimited_list_injective (delimiter : Char)
    (w w' s s' : List Char) (hw : delimiter ∉ w) (hw' : delimiter ∉ w')
    (h : w ++ delimiter :: s = w' ++ delimiter :: s') : w = w' ∧ s = s' := by
  induction w generalizing w' with
  | nil =>
      cases w' with
      | nil => simp at h; exact ⟨rfl, h⟩
      | cons b bs =>
          simp only [List.nil_append, List.cons_append, List.cons.injEq] at h
          simp only [List.mem_cons, not_or] at hw'
          exact (hw'.1 h.1).elim
  | cons a as ih =>
      cases w' with
      | nil =>
          simp only [List.cons_append, List.nil_append, List.cons.injEq] at h
          simp only [List.mem_cons, not_or] at hw
          exact (hw.1 h.1.symm).elim
      | cons b bs =>
          simp only [List.cons_append, List.cons.injEq] at h
          rcases h with ⟨rfl, h⟩
          have hwas : delimiter ∉ as := fun member => hw (List.mem_cons_of_mem a member)
          have hwbs : delimiter ∉ bs := fun member => hw' (List.mem_cons_of_mem a member)
          have result := ih bs hwas hwbs h
          exact ⟨congrArg (List.cons a) result.1, result.2⟩

theorem media_name_injective (w w' s s' : String)
    (hw : DelimiterFree ':' w) (hw' : DelimiterFree ':' w')
    (h : mediaName w s = mediaName w' s') : w = w' ∧ s = s' := by
  have rendered := congrArg String.toList h
  simp only [mediaName, String.toList_append] at rendered
  have rendered' : "runtime_relay:media:".toList ++ (w.toList ++ ":".toList ++ s.toList) =
      "runtime_relay:media:".toList ++ (w'.toList ++ ":".toList ++ s'.toList) := by
    simpa only [List.append_assoc] using rendered
  have rendered := List.append_cancel_left rendered'
  have colon : ":".toList = [':'] := rfl
  rw [colon] at rendered
  have rendered' : w.toList ++ ':' :: s.toList = w'.toList ++ ':' :: s'.toList := by
    simpa only [List.append_assoc, List.cons_append, List.nil_append] using rendered
  have separated := delimited_list_injective ':' w.toList w'.toList s.toList s'.toList hw hw' rendered'
  exact ⟨String.ext separated.1, String.ext separated.2⟩

theorem byte_scope_injective (w w' s s' : String)
    (hw : DelimiterFree '/' w) (hw' : DelimiterFree '/' w')
    (h : byteScope w s = byteScope w' s') : w = w' ∧ s = s' := by
  have rendered := congrArg String.toList h
  simp only [byteScope, String.toList_append] at rendered
  have slash : "/".toList = ['/'] := rfl
  rw [slash] at rendered
  have rendered' : w.toList ++ '/' :: s.toList = w'.toList ++ '/' :: s'.toList := by
    simpa only [List.append_assoc, List.cons_append, List.nil_append] using rendered
  have separated := delimited_list_injective '/' w.toList w'.toList s.toList s'.toList hw hw' rendered'
  exact ⟨String.ext separated.1, String.ext separated.2⟩

end RelaySessionBinding
end SyrusModel
