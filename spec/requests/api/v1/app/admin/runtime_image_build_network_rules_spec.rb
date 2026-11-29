require "rails_helper"

RSpec.describe "App API: admin runtime-image build-network rules", type: :request do
  let!(:admin) { Factories.user(admin: true) }
  let(:user) { Factories.user }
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
  end

  it "rejects non-administrators" do
    sign_in_as(user)
    get path
    expect(response).to have_http_status(:forbidden)
  end
end
