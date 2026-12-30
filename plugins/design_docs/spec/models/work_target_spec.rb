require "rails_helper"

RSpec.describe DesignDocs::WorkTarget do
  let(:owner) { Factories.user }
  let(:reader) { Factories.user }
  let(:repo) { Factories.repository(user: reader) }
  let(:doc) { DesignDocs::DesignDoc.create!(owner_user: owner, title: "Private design", markdown: "Sensitive", repositories: [ repo ]) }

  it "rechecks private visibility, delegation and plugin availability before returning the title" do
    plugin = PluginRecord.find_or_create_by!(name: "design_docs")
    plugin.update!(enabled: true)
    args = { type: "doc", ids: [ doc.id.to_s ], user: reader, repositories: Repository.where(id: repo.id), delegated: true }
    expect(described_class.resolve_many(**args)&.dig(doc.id.to_s)).to be_nil
    doc.update!(visibility: "public")
    expect(described_class.resolve_many(**args)&.dig(doc.id.to_s)).to include(title: "Private design")
    expect(described_class.resolve_many(**args, repositories: Repository.none)&.dig(doc.id.to_s)).to be_nil
    plugin.update!(enabled: false)
    expect(described_class.resolve_many(**args)&.dig(doc.id.to_s)).to be_nil
  end
end
