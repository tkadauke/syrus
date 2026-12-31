require "rails_helper"
require_relative "../../../../support/monitor_definitions"
require_relative "../../../../support/monitor_runs"
require_relative "../../../../support/monitor_ui"

RSpec.describe "Operator API: announcing a deploy of a target", :monitors, type: :request do
  include ActiveJob::TestHelper

  let_it_be(:admin) { Factories.user(admin: true) }
  let_it_be(:member) { Factories.user(admin: false) }
  let(:target) { create_target(name: "announced-#{SecureRandom.hex(3)}") }
  let!(:monitor) { create_monitor_with_version(target: target).tap { |created| created.update!(after_deploy: true) } }
  let(:path) { "/api/v1/admin/monitors/targets/#{target.id}/deploys" }

  let(:bearer) { { "Authorization" => "Bearer #{admin.generate_api_token!}" } }

  def announce(revision, headers: bearer, id_path: path)
    post id_path, params: { revision: revision }.to_json, headers: { "CONTENT_TYPE" => "application/json" }.merge(headers)
  end

  def body = JSON.parse(response.body)

  before { enable_monitors_plugin }

  it "records a deploy event and starts the after-deploy monitors for a pipeline with an API token" do
    announce("r1")
    expect(response).to have_http_status(:created)
    # The first deploy's run is done, so the next deploy can start another.
    first_run = monitor.runs.sole
    first_run.begin_execution!
    first_run.record_pass!

    expect { announce("r2") }.to have_enqueued_job(Monitors::ExecuteRunJob)

    expect(response).to have_http_status(:created)
    expect(body).to include("recorded" => true)
    expect(body["deploy"]).to include("old_revision" => "r1", "new_revision" => "r2", "source" => "announced")
    expect(body["runs"].size).to eq(1)
    expect(Monitors::Run.where(trigger: "deploy", monitor_id: monitor.id).pluck(:target_revision)).to include("r2")
  end

  it "records nothing for the revision the target is already at" do
    announce("r1")

    expect { announce("r1") }.not_to change(Monitors::DeployEvent, :count)

    expect(response).to have_http_status(:ok)
    expect(body).to include("recorded" => false, "deploy" => nil)
  end

  it "is not available without credentials, with a bad token, with a session or to a non-administrator" do
    announce("r1", headers: {})
    expect(response).to have_http_status(:unauthorized)

    announce("r1", headers: { "Authorization" => "Bearer not-a-token" })
    expect(response).to have_http_status(:unauthorized)

    sign_in_as(admin)
    announce("r1", headers: {})
    expect(response).to have_http_status(:unauthorized)

    announce("r1", headers: { "Authorization" => "Bearer #{member.generate_api_token!}" })
    expect(response).to have_http_status(:forbidden)
    expect(Monitors::DeployEvent.count).to eq(0)
    expect(Monitors::Run.where(trigger: "deploy")).to be_empty
  end

  it "refuses a missing or malformed revision with a typed code" do
    announce(nil)
    expect(response).to have_http_status(:unprocessable_content)
    expect(body.dig("error", "code")).to eq("revision_invalid")

    announce({ "sha" => "x" })
    expect(body.dig("error", "issues", 0, "fields")).to eq("reason" => "not_a_string")

    announce("  ")
    expect(body.dig("error", "issues", 0, "fields")).to eq("reason" => "blank")
  end

  it "answers not found for an unknown target and while the plugin is off" do
    announce("r1", id_path: "/api/v1/admin/monitors/targets/0/deploys")
    expect(response).to have_http_status(:not_found)

    PluginRecord.find_by!(name: "monitors").update!(enabled: false)
    announce("r1")
    expect(response).to have_http_status(:not_found)
  end
end
