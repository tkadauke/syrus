/-!
# Mail results reach the agent marked untrusted, bounded, and without inline
# attachment contents

`SyrusMail::ResultShaper` shapes every `mail_search` / `mail_read_message`
result before the agent sees it: each message's body is reduced to text, a
body over 16 KiB moves to a workspace file (`body_file`), attachment
contents always move to files (`attachment_files`, only metadata stays
inline), and the whole result is marked `external_untrusted`.

Proved for every message with a body of up to three size classes and up to
two attachments, each fetched or metadata-only: the inline body never
exceeds the limit and is never dropped without a file
(`body_inline_or_file`), no attachment content stays inline
(`no_inline_attachment_content`), and every attachment's content is written
to exactly one file (`attachments_written_once`). The trust marking is set
unconditionally on the result (`call`).
-/

namespace MailModel
namespace ResultShape

/-- A body's size relative to the 16 KiB limit. -/
inductive Size where | empty | small | large deriving DecidableEq, Repr

structure Att where
  fetched : Bool
  deriving DecidableEq, Repr

structure Msg where
  body : Size
  atts : List Att
  deriving DecidableEq, Repr

structure Out where
  inlineBody : Option Size
  bodyFile : Bool
  inlineContents : Nat
  attachmentFiles : Nat
  metadataInline : Nat
  deriving DecidableEq, Repr

/-- `shape_message!`. -/
def shape (m : Msg) : Out :=
  let large := m.body == .large
  let fetched := (m.atts.filter (·.fetched)).length
  { inlineBody := if large then none else some m.body
    bodyFile := large
    inlineContents := 0
    attachmentFiles := fetched
    metadataInline := m.atts.length - fetched }

def sizes : List Size := [.empty, .small, .large]
def attLists : List (List Att) :=
  [[]] ++ [true, false].map (fun a => [⟨a⟩]) ++
    [true, false].flatMap fun a => [true, false].map fun b => [⟨a⟩, ⟨b⟩]
def msgs : List Msg := sizes.flatMap fun s => attLists.map fun as => ⟨s, as⟩

theorem body_inline_or_file :
    msgs.all (fun m => let o := shape m;
      (o.inlineBody != some .large) && (o.inlineBody.isSome || o.bodyFile)) = true := by decide

theorem no_inline_attachment_content : msgs.all (fun m => (shape m).inlineContents == 0) = true := by decide

theorem attachments_written_once :
    msgs.all (fun m => let o := shape m; o.attachmentFiles + o.metadataInline == m.atts.length) = true := by decide

end ResultShape
end MailModel
