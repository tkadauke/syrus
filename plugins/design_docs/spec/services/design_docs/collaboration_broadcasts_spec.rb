require "rails_helper"
require_relative "../../support/design_doc_events"

RSpec.describe "Design Doc collaboration broadcasts" do
  include DesignDocEvents

  let(:owner) { Factories.user(email_address: "owner@example.com") }
  let(:collaborator) { Factories.user(email_address: "collaborator@example.com") }
  let(:doc) do
    DesignDocs::Create.call(
      user: owner,
      attributes: { title: "Live collaboration", markdown: "Alpha beta", collaborator_user_ids: [ collaborator.id ] }
    ).design_doc
  end

  it "broadcasts accepted and rejected suggestion state after commit" do
    accepted = DesignDocs::CreateSuggestion.call(
      design_doc: doc,
      user: collaborator,
      attributes: { start_offset: 6, end_offset: 10, original_markdown: "beta", proposed_markdown: "gamma" }
    ).suggestion
    events = capture_doc_events(doc)

    DesignDocs::ReviewSuggestion.accept(suggestion: accepted, user: owner)
    expect(events).to include(a_hash_including(user: collaborator, changed: %w[suggestions markdown], in_write_transaction: false))

    rejected = DesignDocs::CreateSuggestion.call(
      design_doc: doc.reload,
      user: collaborator,
      attributes: { start_offset: 0, end_offset: 5, original_markdown: "Alpha", proposed_markdown: "Omega" }
    ).suggestion
    events.clear

    DesignDocs::ReviewSuggestion.reject(suggestion: rejected, user: owner)
    expect(events).to include(a_hash_including(user: collaborator, changed: [ "suggestions" ], in_write_transaction: false))
  end

  it "broadcasts resolved discussion state after commit" do
    thread = DesignDocs::CreateComment.call(
      design_doc: doc,
      user: collaborator,
      attributes: { body: "Discuss this", start_offset: 0, end_offset: 5, selected_markdown: "Alpha" }
    ).thread
    events = capture_doc_events(doc)

    DesignDocs::ResolveThread.call(thread: thread, user: owner)
    expect(events).to include(a_hash_including(user: collaborator, changed: [ "threads" ], in_write_transaction: false))
  end

  it "scopes public document events to owners, collaborators, and attached repository members" do
    repository_member = Factories.user(email_address: "member@example.com")
    outsider = Factories.user(email_address: "outsider@example.com")
    repository = Factories.repository(user: owner, owner: "acme", name: "widgets")
    RepositoryMembership.create!(repository: repository, user: repository_member, role: "read")
    doc.update!(visibility: "public")
    doc.design_doc_repositories.create!(repository: repository)
    events = capture_doc_events(doc)

    DesignDocs::CommentBroadcaster.call(design_doc: doc, changed: [ "suggestions" ])

    expect(events.pluck(:user)).to contain_exactly(owner, collaborator, repository_member)
    expect(events).to all(include(changed: [ "suggestions" ]))
    expect(events.pluck(:user)).not_to include(outsider)
  end
end
