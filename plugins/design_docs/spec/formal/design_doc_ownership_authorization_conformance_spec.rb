require "rails_helper"

# Conformance for OwnershipAuthorization.lean. The fixture exhausts the two
# actor kinds and all seven Boolean authorization/routing inputs.
RSpec.describe "Design doc ownership authorization model conformance" do
  cases = FormalConformance.cases("design_doc_ownership_authorization")

  around do |example|
    # The exhaustive fixture asserts database-backed policy and routing
    # results, not debug SQL output. Avoid formatting every query and bind
    # while retaining all 256 real persistence paths and expectations.
    Rails.logger.silence { example.run }
  end

  it "matches visibility, policy decisions, and real write/suggest routing" do
    expect(cases.size).to eq(256)

    cases.each_with_index do |example, index|
      owner = Factories.user(email_address: "owner-#{index}@example.com")
      actor = example.fetch("owner") ? owner : Factories.user(
        email_address: "actor-#{index}@example.com",
        admin: example.fetch("admin")
      )
      actor.update!(global_role: "admin") if example.fetch("owner") && example.fetch("admin")
      repository = Factories.repository(user: owner, owner: "formal", name: "design-doc-#{index}")
      doc = DesignDoc.create!(
        owner_user: owner,
        title: "Authorization #{index}",
        markdown: "Original body #{index}",
        visibility: example.fetch("public_doc") ? "public" : "private",
        state: example.fetch("archived") ? "archived" : "draft"
      )
      doc.collaborators.create!(user: actor, role: "editor", added_by_user: owner) if example.fetch("collaborator") && actor != owner
      doc.repositories << repository if example.fetch("public_doc")
      repository.repository_memberships.create!(user: actor, role: "read") if example.fetch("repository_access") && actor != owner

      policy = DesignDocPolicy.new(actor, doc)
      visible = DesignDoc.visible_to(actor).exists?(id: doc.id)
      policy_scope_visible = DesignDocPolicy::Scope.new(actor, DesignDoc).resolve.exists?(id: doc.id)
      attributes = example.fetch("has_markdown") ? { markdown: "Suggested body #{index}" } : { title: "Changed #{index}" }
      attributes[:base_revision] = doc.canonical_revision
      routed = begin
        DesignDocs::Update.call(design_doc: doc, user: actor, attributes: attributes, actor_kind: example.fetch("actor")).mode
      rescue Pundit::NotAuthorizedError
        "denied"
      end

      # Exercise CreateSuggestion directly as well as through Update. It must
      # agree with suggest? and can never mutate the visible canonical body.
      direct_doc = DesignDoc.create!(
        owner_user: owner,
        title: "Direct authorization #{index}",
        markdown: "Direct original #{index}",
        visibility: example.fetch("public_doc") ? "public" : "private",
        state: example.fetch("archived") ? "archived" : "draft"
      )
      direct_doc.collaborators.create!(user: actor, role: "editor", added_by_user: owner) if example.fetch("collaborator") && actor != owner
      direct_doc.repositories << repository if example.fetch("public_doc")
      before = DesignDocs::AnchorMarkers.strip(direct_doc.markdown)
      direct_suggestion_allowed = begin
        DesignDocs::CreateSuggestion.call(
          design_doc: direct_doc,
          user: actor,
          actor_kind: example.fetch("actor"),
          attributes: { start_offset: 0, end_offset: before.length, proposed_markdown: "Direct suggestion #{index}" }
        )
        true
      rescue Pundit::NotAuthorizedError
        false
      end
      expect(DesignDocs::AnchorMarkers.strip(direct_doc.reload.markdown)).to eq(before)

      actual = {
        "visible" => visible,
        "show_allowed" => policy.show?,
        "canonical_write" => example.fetch("actor") == "user" && policy.canonical_write?,
        "suggest" => policy.suggest?,
        "route" => routed
      }
      expected = example.slice("visible", "show_allowed", "canonical_write", "suggest", "route")
      expect(actual).to eq(expected), "case #{example.inspect}"
      expect(policy_scope_visible).to eq(expected.fetch("show_allowed")), "policy scope case #{example.inspect}"
      expect(direct_suggestion_allowed).to eq(expected.fetch("suggest")), "direct suggestion case #{example.inspect}"
    end
  end
end
