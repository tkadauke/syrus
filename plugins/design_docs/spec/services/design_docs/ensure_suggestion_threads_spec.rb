require "rails_helper"

RSpec.describe DesignDocs::EnsureSuggestionThreads do
  let(:owner) { Factories.user(email_address: "owner@example.com") }
  let(:doc) do
    doc = DesignDoc.create!(owner_user: owner, title: "Directory RFC", markdown: "Alpha beta gamma delta", visibility: "private")
    version = doc.versions.create!(markdown: doc.markdown, version_number: 1, actor_kind: "user", actor_user: owner)
    doc.update!(current_version: version)
    doc
  end

  def suggest!
    DesignDocs::CreateSuggestion.call(
      design_doc: doc, user: owner,
      attributes: { start_offset: 6, end_offset: 10, original_markdown: "beta", proposed_markdown: "bravo" }
    ).suggestion
  end

  it "backfills a thread for a pending suggestion that has none" do
    suggestion = suggest!
    suggestion.update_column(:design_doc_thread_id, nil)

    described_class.call(design_doc: doc)

    expect(suggestion.reload.thread).to be_present
  end

  # Showing a doc runs this; a lock on every read queued each page load behind
  # any in-flight review of the same doc until the lock wait timed out.
  it "does not lock the doc when every pending suggestion already has a thread" do
    suggestion = suggest!
    expect(suggestion.reload.thread).to be_present
    expect(doc).not_to receive(:with_lock)
    expect(doc).not_to receive(:lock!)

    expect(described_class.call(design_doc: doc)).to eq(doc)
  end
end
