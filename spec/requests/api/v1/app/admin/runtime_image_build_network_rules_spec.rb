require "rails_helper"

RSpec.describe "App API: admin runtime-image build-network rules", type: :request do
  let_it_be(:admin) { Factories.user(admin: true) }
  let_it_be(:user) { Factories.user }
  let(:path) { "/api/v1/app/admin/runtime_image_build_network_rules" }

  it "lets a signed-in administrator manage rules" do
    sign_in_as(admin)

    post path, params: { source_class: "internal_mirror", host: "mirror.internal", ecosystem: "npm", required: true }
    expect(response).to have_http_status(:created)
    created = response.parsed_body
    expect(created).to include("host" => "mirror.internal", "required" => true, "actor" => "user:#{admin.id}")

    patch "#{path}/#{created.fetch('id')}", params: { enabled: false }
    expect(response.parsed_body).to include("enabled" => false)

    get path
    expect(response.parsed_body.fetch("rules").sole).to include("host" => "mirror.internal")
    expect(response.parsed_body.fetch("source_classes").find { |source| source.fetch("key") == "internal_mirror" })
      .to include("ecosystem_configurable" => true, "ecosystem_required" => false, "ecosystem_options" => nil)

    delete "#{path}/#{created.fetch('id')}"
    expect(response).to have_http_status(:no_content)

    actions = %w[create update delete].map { |verb| "#{verb}_runtime_image_build_network_rule" }
    audits = AdminAction.where(user: admin, action: actions).order(:id)
    expect(audits.map(&:action)).to eq(actions)
    expect(audits[0].params).to include("rule_id" => created.fetch("id"), "before" => nil)
    expect(audits[0].params.dig("after", "host")).to eq("mirror.internal")
    expect(audits[1].params.dig("before", "enabled")).to be(true)
    expect(audits[1].params.dig("after", "enabled")).to be(false)
    expect(audits[2].params.dig("before", "host")).to eq("mirror.internal")
    expect(audits[2].params.fetch("after")).to be_nil
  end

  it "rejects non-administrators" do
    sign_in_as(user)
    get path
    expect(response).to have_http_status(:forbidden)
  end
end
