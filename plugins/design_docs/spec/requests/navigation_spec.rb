require "rails_helper"
require Rails.root.join("spec/support/shared_examples/navigation_provider")

RSpec.describe "Design Doc navigation without an index", type: :request do
  let(:user) { Factories.user }
  let(:doc) { DesignDocs::DesignDoc.create!(owner_user: user, title: "Release", markdown: "Plan", visibility: "private") }
  let(:provider_id) { "core.slugs" }
  let(:target_id) { "slug:DOC:#{doc.id}" }
  let(:query) { "DOC-#{doc.id}" }
  let(:canonical_url) { "/design_docs/#{doc.id}" }

  before { PluginRecord.find_by(name: "global_search")&.update!(enabled: false) }

  it_behaves_like "a saved navigation destination", "design_docs"
end
