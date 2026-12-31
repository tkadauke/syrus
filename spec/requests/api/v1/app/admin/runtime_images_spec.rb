require "rails_helper"

RSpec.describe "API: /api/v1/app/admin/runtime_images", type: :request do
  let_it_be(:admin) { Factories.user(admin: true) }
  let(:path) { "/api/v1/app/admin/runtime_images" }

  it "requires an administrator" do
    get path
    expect(response).to have_http_status(:unauthorized)
    sign_in_as(Factories.user)
    get path
    expect(response).to have_http_status(:forbidden)
  end

  it "returns bounded operational summaries without restricted evidence" do
    RuntimeImageAuditEvent.create!(event_type: "reconcile.orphan_digest", outcome: "detected",
                                   digest: "sha256:#{'a' * 64}", details: { "proposed" => "inspect" })
    sign_in_as(admin)

    get path

    expect(response).to have_http_status(:ok)
    body = response.parsed_body
    expect(body.fetch("reconciliation")).to include("orphans" => 1)
    expect(body).to include("scanner", "revocations", "incompatible_environments")
    expect(body.to_json).not_to include("scan_report", "sbom", "build_log")
  end

  it "queues and audits reconciliation" do
    sign_in_as(admin)
    expect { post "#{path}/reconcile" }.to have_enqueued_job(RuntimeImageReconcileJob)
    expect(response).to have_http_status(:accepted)
    expect(AdminAction.where(action: "reconcile_runtime_images")).to exist
  end

  it "exports a bounded CSV audit trail" do
    RuntimeImageAuditEvent.create!(event_type: "publish", outcome: "ok", actor: "operator")
    sign_in_as(admin)
    get "#{path}/audit.csv"
    expect(response).to have_http_status(:ok)
    expect(response.media_type).to eq("text/csv")
    expect(response.body).to include(%q("occurred_at","event_type","outcome"), %q("publish","ok"))
  end
end
