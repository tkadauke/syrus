require "rails_helper"
require_relative "../../support/design_doc_events"

RSpec.describe DesignDocs::CreateSuggestion do
  include DesignDocEvents

  let(:owner) { Factories.user(email_address: "owner@example.com") }
  let(:collaborator) { Factories.user(email_address: "collaborator@example.com") }
  let(:doc) do
    DesignDocs::Create.call(
      user: owner,
      attributes: { title: "Live collaboration", markdown: "Alpha beta", collaborator_user_ids: [ collaborator.id ] }
    ).design_doc
  end

  it "broadcasts a normal suggestion after its transaction commits" do
    events = capture_doc_events(doc)

    described_class.call(
      design_doc: doc,
      user: collaborator,
      attributes: { start_offset: 6, end_offset: 10, original_markdown: "beta", proposed_markdown: "gamma" }
    )

    expect(events).to include(a_hash_including(user: owner, changed: [ "suggestions" ], in_write_transaction: false))
  end

  it "broadcasts both creation and the early-return update branches for autosaves" do
    attributes = {
      autosave: true,
      start_offset: 0,
      end_offset: 10,
      original_markdown: "Alpha beta",
      proposed_markdown: "First draft"
    }

    events = capture_doc_events(doc)
    first = described_class.call(design_doc: doc, user: collaborator, attributes: attributes)
    expect(events.pluck(:user)).to contain_exactly(owner, collaborator)
    expect(events).to all(include(changed: [ "suggestions" ], in_write_transaction: false))

    events.clear
    second = described_class.call(design_doc: doc.reload, user: collaborator, attributes: attributes.merge(proposed_markdown: "Second draft"))

    expect(second.suggestion.id).to eq(first.suggestion.id)
    expect(second.suggestion.proposed_markdown).to eq("Second draft")
    expect(events.pluck(:user)).to contain_exactly(owner, collaborator)
    expect(events).to all(include(changed: [ "suggestions" ], in_write_transaction: false))
  end

  it "checks for a competing overlap only after acquiring the design doc lock" do
    # Simulate a writer finishing just before the lock is granted. A check
    # performed only before the lock would miss the newly pending range.
    attributes = { start_offset: 6, end_offset: 10, original_markdown: "beta", proposed_markdown: "gamma" }
    competing_id = nil
    allow(doc).to receive(:lock!).and_wrap_original do |lock, *args|
      competing_id ||= described_class.call(
        design_doc: DesignDoc.find(doc.id), user: collaborator, attributes: attributes.merge(proposed_markdown: "bravo")
      ).suggestion.id
      lock.call(*args)
    end

    expect {
      described_class.call(design_doc: doc, user: collaborator, attributes: attributes)
    }.to raise_error(DesignDocs::CreateSuggestion::PendingOverlap) { |error|
      expect(error.suggestion.id).to eq(competing_id)
    }

    # The simulated writer shares the rejected transaction and rolls back with it.
    expect(doc.reload.suggestions.where(state: "pending")).to be_empty
  end

  it "preserves an existing pending suggestion when rejecting a competing range" do
    attributes = { start_offset: 6, end_offset: 10, original_markdown: "beta", proposed_markdown: "bravo" }
    competing = described_class.call(design_doc: doc, user: collaborator, attributes: attributes).suggestion

    expect {
      described_class.call(design_doc: doc.reload, user: collaborator, attributes: attributes.merge(proposed_markdown: "gamma"))
    }.to raise_error(described_class::PendingOverlap) { |error| expect(error.suggestion).to eq(competing) }

    expect(doc.suggestions.where(state: "pending")).to contain_exactly(competing)
  end
end
