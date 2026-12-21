/-!
# Design-doc event recipients equal the read policy

This models `CommentBroadcaster` recipient selection and
`DesignDoc.visible_to` pointwise for an arbitrary user. A user receives an
event when they own the document, collaborate on it, or the document is public
and links a repository the user can access directly or through a team. The
read scope uses exactly the same grants.

The domain abstracts database rows to the six facts that can affect one
user/document pair. Repository access is the existence of any direct or team
membership on any linked repository, as proved against the core Ruby methods
by `SyrusModel.RepositoryAccess`; roles, the number of users and linked
repositories, document state, and event payload do not affect either Ruby
decision. Administrators are not a separate grant here: `visible_to` does not
apply the policy's administrator override, and the broadcaster likewise does
not broadcast solely because a user is an administrator.

`recipients_equal_readers` is pointwise and universal, so by set
extensionality it covers every number of users and every input assignment;
there is no ordering or schedule whose interleaving can change this pure
selection result.
-/

namespace DesignDocsModel
namespace EventRecipients

structure Access where
  owner : Bool
  collaborator : Bool
  publicDoc : Bool
  linkedRepository : Bool
  directRepositoryMember : Bool
  teamRepositoryMember : Bool
  deriving DecidableEq, Repr

/-- Whether the user can access at least one repository linked to the doc. -/
def repositoryAccess (a : Access) : Bool :=
  a.linkedRepository && (a.directRepositoryMember || a.teamRepositoryMember)

/-- `CommentBroadcaster#recipient_ids` and `#public_repository_member_ids`. -/
def receivesEvent (a : Access) : Bool :=
  a.owner || a.collaborator || (a.publicDoc && repositoryAccess a)

/-- `DesignDoc.visible_to`. -/
def canRead (a : Access) : Bool :=
  a.owner || a.collaborator || (a.publicDoc && repositoryAccess a)

/-- Every user receives an event exactly when the read scope contains the doc. -/
theorem recipients_equal_readers (a : Access) : receivesEvent a = canRead a := by
  rfl

/-- Pointwise equality lifts to equality of the selected users for any
universe, including duplicate input facts for distinct users. -/
theorem recipient_set_equals_reader_set (users : List Access) :
    users.filter receivesEvent = users.filter canRead := by
  rw [show receivesEvent = canRead from funext recipients_equal_readers]

end EventRecipients
end DesignDocsModel
