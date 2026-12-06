import MailModel.ResultShape
import SyrusModel.Oracle.Protocol

/-!
# The mail decisions as oracle models (formal/ORACLE.md)

Served by `mail_oracle` (`MailModel.Oracle`). Each model's answer is the
model's own definition; `formal/regenerate-fixtures` writes
`plugins/mail/formal/fixtures/<name>.json`, which the specs under
`plugins/mail/spec/formal/` compare with the Ruby.
-/

namespace MailModel
namespace Conformance

open Lean SyrusModel.Oracle
open ResultShape (Size Att Msg Out)

/-! ## `mail_result_shape`: `SyrusMail::ResultShaper.call` and `#shape_message!` -/

def sizeTable : List (Size × String) := [(.empty, "empty"), (.small, "small"), (.large, "large")]

structure AttachmentJson where
  /-- The adapter fetched the attachment's content (`content` is present). -/
  fetched : Bool
  deriving ToJson, FromJson

structure ResultShapeInput where
  /-- The body's size after markup is stripped, against the 16 KiB limit. -/
  body : String
  attachments : List AttachmentJson
  deriving ToJson, FromJson

structure ResultShapeOutput where
  /-- The inline body's size class, or `absent`. -/
  inline_body : String
  body_file : Bool
  /-- Inline attachments that still carry their content. -/
  inline_contents : Nat
  attachment_files : Nat
  /-- Inline attachments: metadata only. -/
  metadata_inline : Nat
  deriving ToJson, FromJson

def resultShapeAnswer (i : ResultShapeInput) : Except String ResultShapeOutput := do
  let body ← enumFromJson "body size" sizeTable (toJson i.body)
  let o := ResultShape.shape ⟨body, i.attachments.map fun a => ⟨a.fetched⟩⟩
  pure {
    inline_body := match o.inlineBody with
      | some s => (sizeTable.find? (·.1 == s)).map (·.2) |>.getD "?"
      | none => "absent"
    body_file := o.bodyFile
    inline_contents := o.inlineContents
    attachment_files := o.attachmentFiles
    metadata_inline := o.metadataInline }

def encodeMsg (m : Msg) : ResultShapeInput :=
  ⟨(sizeTable.find? (·.1 == m.body)).map (·.2) |>.getD "?", m.atts.map fun a => ⟨a.fetched⟩⟩

/-- `shape` over the model's messages: every body size class with up to two
attachments, each fetched or metadata-only. -/
def resultShape : Model :=
  Model.ofPartial "mail_result_shape" .fixture resultShapeAnswer (ResultShape.msgs.map encodeMsg)

/-- The mail models, in fixture order. -/
def models : List Model := [resultShape]

#guard models.all fun m => (m.fixtureCases m.fixtureInputs).toOption.isSome
#guard models.map (·.fixtureInputs.length) == [21]
-- A large body leaves the message for a file; fetched attachments are files.
#guard (resultShapeAnswer ⟨"large", [⟨true⟩, ⟨false⟩]⟩).toOption.map toJson ==
  some (toJson (ResultShapeOutput.mk "absent" true 0 1 1))
#guard (resultShapeAnswer ⟨"huge", []⟩).toOption.isNone

end Conformance
end MailModel
