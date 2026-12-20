/-!
# Only the owner writes canonical design-doc text

This models `DesignDoc.visible_to`, `DesignDocPolicy`'s read/write decisions,
and `DesignDocs::Update`/`CreateSuggestion` routing. A document is visible to
its owner, an explicit collaborator, or a user who can access a linked public
document's repository. Administrators may see and suggest on every document,
but that status does not grant canonical-write authority.

The model treats a write request as its authorization-relevant inputs. Text,
anchors, revisions, and suggestion review are outside this decision: they can
make an authorized operation fail, but cannot turn it into a canonical write.
Archived-document unarchive requests are also outside the domain because they
change only state, not canonical text.

`schedule_safe` proves the property for every list of requests, hence every
serialized schedule admitted by the row lock: every canonical event was made
by the owner acting as a user, and every agent event is a suggestion or a
denial, never a canonical write.
-/

namespace DesignDocsModel
namespace OwnershipAuthorization

inductive ActorKind where
  | user
  | agent
  deriving DecidableEq, Repr

inductive Outcome where
  | canonical
  | suggestion
  | denied
  deriving DecidableEq, Repr

structure Request where
  actor : ActorKind
  admin : Bool
  owner : Bool
  collaborator : Bool
  publicDoc : Bool
  repositoryAccess : Bool
  archived : Bool
  hasMarkdown : Bool
  deriving DecidableEq, Repr

/-- `DesignDoc.visible_to`: the three visibility grants. -/
def visible (r : Request) : Bool :=
  r.owner || r.collaborator || (r.publicDoc && r.repositoryAccess)

/-- `DesignDocPolicy#show?`. -/
def canShow (r : Request) : Bool := r.admin || visible r

/-- `DesignDocPolicy#canonical_write?` plus Update's user-actor guard. -/
def canonicalWrite (r : Request) : Bool :=
  r.actor = .user && r.owner && !r.archived

/-- `DesignDocPolicy#suggest?`. -/
def suggest (r : Request) : Bool :=
  !r.archived && (r.admin || visible r)

/-- `DesignDocs::Update#call`: canonical owner writes first; every other
authorized Markdown edit is represented as a suggestion. -/
def route (r : Request) : Outcome :=
  if canonicalWrite r then .canonical
  else if suggest r && r.hasMarkdown then .suggestion
  else .denied

/-- The visibility query and policy agree exactly. -/
theorem visibility_follows_policy (r : Request) :
    canShow r = (r.admin || r.owner || r.collaborator || (r.publicDoc && r.repositoryAccess)) := by
  simp [canShow, visible, Bool.or_assoc]

/-- A canonical write can only be an owner user write. -/
theorem canonical_only_by_owner (r : Request) (h : route r = .canonical) :
    r.actor = .user ∧ r.owner = true ∧ r.archived = false := by
  simp only [route] at h
  split at h
  · rename_i allowed
    simp [canonicalWrite] at allowed
    rcases allowed with ⟨⟨actor, owner⟩, archived⟩
    exact ⟨actor, owner, archived⟩
  · split at h <;> simp_all

/-- An agent never writes canonical text. -/
theorem agent_only_suggests (r : Request) (h : r.actor = .agent) :
    route r = .suggestion ∨ route r = .denied := by
  simp [route, canonicalWrite, h]

/-- The authorization trace for an arbitrary serialized schedule. -/
def run (requests : List Request) : List (Request × Outcome) :=
  requests.map fun request => (request, route request)

/-- Every canonical event in every schedule belongs to the owner, while every
agent event is suggestion-only (or denied). -/
theorem schedule_safe (requests : List Request) :
    ∀ event ∈ run requests,
      (event.2 = .canonical → event.1.actor = .user ∧ event.1.owner = true) ∧
      (event.1.actor = .agent → event.2 = .suggestion ∨ event.2 = .denied) := by
  intro event member
  simp only [run, List.mem_map] at member
  obtain ⟨request, requestMember, rfl⟩ := member
  constructor
  · intro canonical
    obtain ⟨actor, owner, _⟩ := canonical_only_by_owner request canonical
    exact ⟨actor, owner⟩
  · intro agent
    exact agent_only_suggests request agent

end OwnershipAuthorization
end DesignDocsModel
