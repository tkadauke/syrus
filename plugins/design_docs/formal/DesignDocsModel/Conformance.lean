import DesignDocsModel.SuggestionAccept
import DesignDocsModel.AcceptOriginal
import DesignDocsModel.CanonicalUpdateRevision
import DesignDocsModel.OwnershipAuthorization
import DesignDocsModel.EventRecipients
import SyrusModel.Oracle.Protocol

/-!
# The design_docs decisions as oracle models (formal/ORACLE.md)

Served by `design_docs_oracle` (`DesignDocsModel.Oracle`). Each model's
answer is the model's own definition; `formal/regenerate-fixtures` writes
`plugins/design_docs/formal/fixtures/<name>.json`, which the specs under
`plugins/design_docs/spec/formal/` compare with the Ruby.
-/

namespace DesignDocsModel
namespace Conformance

open Lean SyrusModel.Oracle SuggestionAccept AcceptOriginal CanonicalUpdateRevision
open OwnershipAuthorization
open EventRecipients

/-! ## `design_doc_autosave_accept`: `DesignDocs::ReviewSuggestion.accept`

A body of letters with one other range anchor (id `7`, a pending
suggestion), and an autosave suggestion (id `9`, no marker) on `[s, e)`
proposing `ba`. -/

/-- The proposed text of every case: `ba`. -/
def proposed : List Nat := [1, 0]

def letter (c : Nat) : String := if c = 0 then "a" else "b"

/-- A body as tokens: `a`/`b` for letters, `<id` and `>id` for a range
anchor's start and end markers. -/
def tokenName : Tok → String
  | .text c => letter c
  | .start id => s!"<{id}"
  | .stop id => s!">{id}"

structure AutosaveAcceptInput where
  /-- The visible text, as letters `0` (`a`) and `1` (`b`). -/
  letters : List Nat
  /-- The other anchor's visible range `[other_start, other_end)`. -/
  other_start : Nat
  other_end : Nat
  /-- The autosave suggestion's visible range. -/
  autosave_start : Nat
  autosave_end : Nat
  deriving ToJson, FromJson

structure AutosaveAcceptOutput where
  /-- The body with the other anchor marked (`insertRange`). -/
  marked : List String
  /-- The body after the accept (`acceptAutosave`), or none when it fails. -/
  accepted : Option (List String)
  /-- The other anchor's text after the accept (`located`), or none when it is
  lost. -/
  other_text : Option String
  deriving ToJson, FromJson, BEq

def autosaveAccept (i : AutosaveAcceptInput) : AutosaveAcceptOutput :=
  let b := insertRange (i.letters.map Tok.text) 7 i.other_start i.other_end
  let after := acceptAutosave b 9 i.autosave_start i.autosave_end proposed
  { marked := b.map tokenName,
    accepted := after.map (·.map tokenName),
    other_text := after.bind fun b' => (located b' 7).map fun t => String.join (t.map letter) }

/-- Every autosave range Ruby can create beside a pending suggestion on
`[a, c)`: a suggestion's `original_markdown` must be present, so the range is
non-empty, and `CreateSuggestion#validate_pending_overlap!` refuses one that
overlaps the pending range, so it is disjoint. -/
def admitted (s e a c : Nat) : Bool := s < e && disjoint s e a c

/-- Every body of one to three letters, every other anchor `a < c ≤ n`, every
admitted autosave range. -/
def autosaveCases : List AutosaveAcceptInput :=
  [1, 2, 3].flatMap fun n => (words n).flatMap fun w =>
    (List.range (n + 1)).flatMap fun a => ((List.range (n + 1)).filter (a < ·)).flatMap fun c =>
      (List.range (n + 1)).flatMap fun s => ((List.range (n + 1)).filter (s ≤ ·)).filterMap fun e =>
        if admitted s e a c then some ⟨w, a, c, s, e⟩ else none

def autosaveAcceptModel : Model :=
  Model.ofFn "design_doc_autosave_accept" .fixture autosaveAccept autosaveCases

/-! ## `design_doc_accept_original`: the original-text guard -/

structure AcceptOriginalInput where
  marked : Bool
  original : List Nat
  current : List Nat
  deriving ToJson, FromJson

structure AcceptOriginalOutput where
  state : String
  applied : Bool
  visible : String
  replaced : Option String
  deriving ToJson, FromJson, BEq

def acceptOriginal (i : AcceptOriginalInput) : AcceptOriginalOutput :=
  -- Markers locate the current range exactly. An unmarked autosave is bound
  -- to the full visible body captured at creation; this fixture varies only
  -- the selected range, so the digest matches exactly when the texts match.
  let rangeValid := i.marked || i.current = i.original
  let result := review rangeValid [0] i.current [1] i.original proposed
  { state := if result.state = .accepted then "accepted" else "stale",
    applied := result.state = .accepted,
    visible := String.join (result.body.map letter),
    replaced := result.replaced.map fun text => String.join (text.map letter) }

/-- Both Ruby paths, and all one- and two-letter original/current texts over
the two-letter alphabet (72 cases). -/
def acceptOriginalCases : List AcceptOriginalInput :=
  [true, false].flatMap fun marked =>
    [1, 2].flatMap fun originalLength => (words originalLength).flatMap fun original =>
      [1, 2].flatMap fun currentLength => (words currentLength).map fun current =>
        ⟨marked, original, current⟩

def acceptOriginalModel : Model :=
  Model.ofFn "design_doc_accept_original" .fixture acceptOriginal acceptOriginalCases

/-! ## `design_doc_canonical_update_revision`: the locked revision guard -/

structure CanonicalUpdateInput where
  current : Nat
  base : Option Nat
  writer : String
  deriving ToJson, FromJson

structure CanonicalUpdateOutput where
  applied : Bool
  next_revision : Nat
  deriving ToJson, FromJson, BEq

def canonicalUpdate (i : CanonicalUpdateInput) : CanonicalUpdateOutput :=
  let result := apply i.current { writer := .canonicalUpdate, baseRevision := i.base }
  { applied := result.applied, next_revision := result.revision }

/-- Four writer labels, current revisions zero through two, and an absent or
zero-through-two base revision (48 cases). The label records the body writer
that may have produced `current`; serialization makes the guard independent
of its source. -/
def canonicalUpdateCases : List CanonicalUpdateInput :=
  ["canonical_update", "suggestion_accept", "autosave", "admin_update"].flatMap fun writer =>
    (List.range 3).flatMap fun current =>
      (none :: (List.range 3).map some).map fun base => ⟨current, base, writer⟩

def canonicalUpdateModel : Model :=
  Model.ofFn "design_doc_canonical_update_revision" .fixture canonicalUpdate canonicalUpdateCases

/-! ## `design_doc_ownership_authorization`: visibility and edit routing -/

structure OwnershipInput where
  actor : String
  admin : Bool
  owner : Bool
  collaborator : Bool
  public_doc : Bool
  repository_access : Bool
  archived : Bool
  has_markdown : Bool
  deriving ToJson, FromJson

structure OwnershipOutput where
  visible : Bool
  show_allowed : Bool
  canonical_write : Bool
  suggest : Bool
  route : String
  deriving ToJson, FromJson, BEq

def ownershipRequest (i : OwnershipInput) : OwnershipAuthorization.Request :=
  { actor := if i.actor = "agent" then .agent else .user,
    admin := i.admin,
    owner := i.owner,
    collaborator := i.collaborator,
    publicDoc := i.public_doc,
    repositoryAccess := i.repository_access,
    archived := i.archived,
    hasMarkdown := i.has_markdown }

def outcomeName : Outcome → String
  | .canonical => "canonical"
  | .suggestion => "suggestion"
  | .denied => "denied"

def ownershipAuthorization (i : OwnershipInput) : OwnershipOutput :=
  let request := ownershipRequest i
  { visible := visible request,
    show_allowed := canShow request,
    canonical_write := canonicalWrite request,
    suggest := suggest request,
    route := outcomeName (route request) }

/-- Every combination of the two actor kinds and seven authorization inputs
(256 cases). Some combinations are redundant in production (an owner is
always visible), deliberately checking that each Ruby decision still agrees. -/
def ownershipCases : List OwnershipInput :=
  ["user", "agent"].flatMap fun actor =>
    [false, true].flatMap fun admin =>
      [false, true].flatMap fun owner =>
        [false, true].flatMap fun collaborator =>
          [false, true].flatMap fun publicDoc =>
            [false, true].flatMap fun repositoryAccess =>
              [false, true].flatMap fun archived =>
                [false, true].map fun hasMarkdown =>
                  ⟨actor, admin, owner, collaborator, publicDoc,
                    repositoryAccess, archived, hasMarkdown⟩

def ownershipAuthorizationModel : Model :=
  Model.ofFn "design_doc_ownership_authorization" .fixture ownershipAuthorization ownershipCases

/-! ## `design_doc_event_recipients`: broadcaster/read-scope equality -/

structure EventRecipientInput where
  owner : Bool
  collaborator : Bool
  public_doc : Bool
  linked_repository : Bool
  direct_repository_member : Bool
  team_repository_member : Bool
  deriving ToJson, FromJson

structure EventRecipientOutput where
  receives_event : Bool
  can_read : Bool
  deriving ToJson, FromJson, BEq

def eventRecipientAccess (i : EventRecipientInput) : EventRecipients.Access :=
  { owner := i.owner,
    collaborator := i.collaborator,
    publicDoc := i.public_doc,
    linkedRepository := i.linked_repository,
    directRepositoryMember := i.direct_repository_member,
    teamRepositoryMember := i.team_repository_member }

def eventRecipient (i : EventRecipientInput) : EventRecipientOutput :=
  let access := eventRecipientAccess i
  { receives_event := receivesEvent access, can_read := canRead access }

/-- Every combination of ownership, collaboration, public visibility, a linked
repository, direct membership, and team membership (64 cases). -/
def eventRecipientCases : List EventRecipientInput :=
  [false, true].flatMap fun owner =>
    [false, true].flatMap fun collaborator =>
      [false, true].flatMap fun publicDoc =>
        [false, true].flatMap fun linkedRepository =>
          [false, true].flatMap fun directRepositoryMember =>
            [false, true].map fun teamRepositoryMember =>
              ⟨owner, collaborator, publicDoc, linkedRepository,
                directRepositoryMember, teamRepositoryMember⟩

def eventRecipientModel : Model :=
  Model.ofFn "design_doc_event_recipients" .fixture eventRecipient eventRecipientCases

/-- The design_docs models, in fixture order. -/
def models : List Model := [autosaveAcceptModel, acceptOriginalModel, canonicalUpdateModel,
  ownershipAuthorizationModel, eventRecipientModel]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
-- The other anchor keeps its text (`accept_keeps_other_anchors`).
#guard autosaveCases.all fun i =>
    (autosaveAccept i).other_text == some (String.join ((i.letters.drop i.other_start).take (i.other_end - i.other_start) |>.map letter))
-- Adjacent ranges: `a|b` with the other anchor on `b`, autosave on `a`.
#guard autosaveAccept ⟨[0, 1], 1, 2, 0, 1⟩ ==
  { marked := ["a", "<7", "b", ">7"], accepted := some ["b", "a", "<7", "b", ">7"], other_text := some "b" }

end Conformance
end DesignDocsModel
