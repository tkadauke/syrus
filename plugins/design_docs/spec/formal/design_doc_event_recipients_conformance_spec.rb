require "rails_helper"

# Conformance for EventRecipients.lean. Pointwise equality for an arbitrary
# user lifts to exact equality of the recipient and reader sets.
RSpec.describe "Design doc event recipient model conformance" do
  cases = FormalConformance.cases("design_doc_event_recipients")

  it "matches the real broadcaster recipient selection and visible_to scope" do
    flags = %w[collaborator direct_repository_member linked_repository owner public_doc team_repository_member]
    expect(cases.map { |example| example.fetch_values(*flags) }).to match_array([ true, false ].repeated_permutation(flags.size).to_a)

    cases.each_with_index do |example, index|
      owner = Factories.user(email_address: "event-owner-#{index}@example.com")
      actor = example.fetch("owner") ? owner : Factories.user(email_address: "event-actor-#{index}@example.com")
      repository = Factories.repository(user: owner, owner: "formal-events", name: "design-doc-#{index}")
      doc = DesignDoc.create!(
        owner_user: owner,
        title: "Event recipients #{index}",
        markdown: "Body #{index}",
        visibility: example.fetch("public_doc") ? "public" : "private"
      )
      doc.collaborators.create!(user: actor, role: "viewer", added_by_user: owner) if example.fetch("collaborator") && actor != owner
      doc.repositories << repository if example.fetch("linked_repository")
      if example.fetch("direct_repository_member") && actor != owner
        repository.repository_memberships.create!(user: actor, role: "read")
      end
      if example.fetch("team_repository_member") && actor != owner
        team = Team.create!(name: "Event team #{index}")
        team.team_memberships.create!(user: actor, role: "member")
        team.team_repositories.create!(repository: repository, role: "read")
      end

      recipients = []
      allow(AppEvents).to receive(:broadcast).and_call_original
      allow(AppEvents).to receive(:broadcast).with(hash_including(type: "design_doc.updated", id: doc.id)) do |user:, **|
        recipients << user.id
      end
      DesignDocs::CommentBroadcaster.call(design_doc: doc, changed: [ "comments" ])

      receives_event = recipients.include?(actor.id)
      can_read = DesignDoc.visible_to(actor).exists?(id: doc.id)

      expect(receives_event).to eq(example.fetch("receives_event")), "broadcast case #{example.inspect}"
      expect(can_read).to eq(example.fetch("can_read")), "visibility case #{example.inspect}"
      expect(receives_event).to eq(can_read), "recipient/read mismatch #{example.inspect}"
    end
  end
end
