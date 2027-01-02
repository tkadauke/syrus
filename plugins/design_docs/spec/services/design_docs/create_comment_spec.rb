require "rails_helper"

RSpec.describe DesignDocs::CreateComment do
  let(:owner) { Factories.user(email_address: "owner@example.com") }
  let(:collaborator) { Factories.user(email_address: "collaborator@example.com") }

  it "rejects a reply when the document was archived after the caller loaded it" do
    doc = DesignDocs::Create.call(user: owner, attributes: { title: "Review", markdown: "Draft" }).design_doc
    thread = described_class.call(design_doc: doc, user: owner, attributes: { body: "Question" }).thread
    DesignDocs::Archive.call(design_doc: DesignDocs::DesignDoc.find(doc.id), user: owner)

    expect {
      described_class.call(design_doc: doc, user: owner, attributes: { thread_id: thread.id, body: "Reply" })
    }.to raise_error(Pundit::NotAuthorizedError)
    expect(thread.comments.reload.pluck(:body)).not_to include("Reply")
  end

  it "rejects stale anchor selections before taking the document write lock" do
    design_doc = DesignDocs::Create.call(
      user: owner,
      attributes: { title: "Anchor validation", markdown: "Alpha beta gamma", collaborator_user_ids: [ collaborator.id ] }
    ).design_doc

    expect(design_doc).not_to receive(:lock!)

    expect {
      described_class.call(
        design_doc: design_doc,
        user: collaborator,
        attributes: {
          body: "This selection was made against an old draft",
          start_offset: 0,
          end_offset: 5,
          selected_markdown: "missing selection"
        }
      )
    }.to raise_error(ActiveRecord::RecordInvalid)
      .and change(DesignDocs::DesignDocThread, :count).by(0)
      .and change(DesignDocs::DesignDocVersion, :count).by(0)
  end
end
