require "rails_helper"

RSpec.describe "API: /api/v1/admin/pending_actions/invoke", type: :request do
  let_it_be(:admin) { Factories.user(admin: true) }
  let_it_be(:non_admin) { admin; Factories.user(admin: false) }
  let(:admin_token) { admin.generate_api_token! }
  let(:non_admin_token) { non_admin.generate_api_token! }
  let_it_be(:job) { Factories.job_with_run(user: admin) }

  def auth(token) = { "Authorization" => "Bearer #{token}" }
  def parse_body = JSON.parse(response.body)

  around do |example|
    original_registry = PendingActions::REGISTRY.dup
    spec_action_class
    spec_argument_error_action_class
    spec_admin_only_action_class
    spec_chat_required_action_class
    example.run
  ensure
    PendingActions::REGISTRY.replace(original_registry)
  end

  let(:executions) { [] }

  let(:spec_action_class) do
    executed = executions
    Class.new(PendingActions::Base) do
      action_key "spec_api_action"

      define_method(:perform) do
        executed << payload
        Job.find(payload.fetch("job_id"))
      end

      def validate_payload(errors)
        errors.add(:payload, "job_id is required") if payload["job_id"].blank?
      end
    end
  end

  let(:spec_argument_error_action_class) do
    Class.new(PendingActions::Base) do
      action_key "spec_api_argument_error_action"

      def perform
        raise ArgumentError, "Run not found."
      end
    end
  end

  let(:spec_admin_only_action_class) do
    Class.new(PendingActions::Base) do
      action_key "spec_api_admin_only_action"
      admin_only!

      def perform
        nil
      end
    end
  end

  let(:spec_chat_required_action_class) do
    Class.new(PendingActions::Base) do
      action_key "spec_api_chat_required_action"
      requires_chat_session!

      def perform
        nil
      end
    end
  end

  it "invokes an operation by key and returns its result" do
    post "/api/v1/admin/pending_actions/invoke",
         params: {
           action_key: "spec_api_action",
           reason: "operator requested repair",
           payload: { job_id: job.id }
         },
         headers: auth(admin_token)

    expect(response).to have_http_status(:ok)
    expect(executions).to eq([ { "job_id" => job.id.to_s } ])
    expect(parse_body).to include(
      "ok" => true,
      "action_key" => "spec_api_action",
      "result" => include("type" => "Job", "id" => job.id, "slug" => job.slug)
    )
  end

  it "rejects payloads refused by the operation before executing" do
    post "/api/v1/admin/pending_actions/invoke",
         params: {
           action_key: "spec_api_action",
           reason: "operator requested repair",
           payload: {}
         },
         headers: auth(admin_token)

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("invalid_pending_action_payload")
    expect(parse_body.dig("error", "message")).to include("job_id is required")
    expect(executions).to be_empty
  end

  it "requires a reason at the API level" do
    post "/api/v1/admin/pending_actions/invoke",
         params: {
           action_key: "spec_api_action",
           payload: { job_id: job.id }
         },
         headers: auth(admin_token)

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("invalid_pending_action_payload")
    expect(executions).to be_empty
  end

  it "refuses an admin-only operation for a non-admin" do
    post "/api/v1/admin/pending_actions/invoke",
         params: {
           action_key: "spec_api_admin_only_action",
           reason: "operator requested repair",
           payload: {}
         },
         headers: auth(non_admin_token)

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
  end

  it "audits every successful invocation with the acting user, payload, and reason" do
    expect {
      post "/api/v1/admin/pending_actions/invoke",
           params: {
             action_key: "spec_api_action",
             reason: "operator requested repair",
             payload: { job_id: job.id }
           },
           headers: auth(admin_token)
    }.to change(AdminAction, :count).by(1)

    audit = AdminAction.order(:id).last
    expect(audit.user).to eq(admin)
    expect(audit.action).to eq("pending_action_spec_api_action")
    expect(audit.params).to include(
      "action" => "spec_api_action",
      "reason" => "operator requested repair",
      "payload" => { "job_id" => job.id.to_s },
      "result" => { "type" => "Job", "id" => job.id },
      "outcome" => "noop",
      "repository_id" => nil,
      "requested_by" => "operator"
    )
    expect(audit.params.fetch("evidence")).to include("before" => include("sha256"), "after" => include("sha256"))
  end

  it "invokes close_job_successfully through the admin API and audits the enriched payload" do
    closeable_job = Factories.job_record(user: admin, repository: job.repository, issue_number: 43, state: "approved")

    expect {
      post "/api/v1/admin/pending_actions/invoke",
           params: {
             action_key: "close_job_successfully",
             reason: "operator accepted the no-change result",
             payload: {
               job_id: closeable_job.id,
               closure_reason: "no_changes"
             }
           },
           headers: auth(admin_token)
    }.to change(AdminAction, :count).by(1)

    expect(response).to have_http_status(:ok)
    expect(closeable_job.reload).to be_closed
    # The legacy no_changes request is recorded under its canonical name.
    expect(closeable_job.closure_reason).to eq("not_needed")

    audit = AdminAction.order(:id).last
    expect(audit.action).to eq("pending_action_close_job_successfully")
    expect(audit.params).to include(
      "action" => "close_job_successfully",
      "reason" => "operator accepted the no-change result",
      "payload" => include(
        "job_id" => closeable_job.id.to_s,
        "closure_reason" => "no_changes",
        "github_result" => include(
          "status" => "not_applicable",
          "message" => "Job has no tracked PR."
        )
      ),
      "result" => { "type" => "Job", "id" => closeable_job.id },
      "outcome" => "noop",
      "requested_by" => "operator"
    )
  end

  it "returns ArgumentError failures as client errors" do
    post "/api/v1/admin/pending_actions/invoke",
         params: {
           action_key: "spec_api_argument_error_action",
           reason: "operator requested repair",
           payload: {}
         },
         headers: auth(admin_token)

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("pending_action_operation_failed")
    expect(parse_body.dig("error", "message")).to eq("Run not found.")
  end

  it "rejects chat-bound actions instead of reporting false success" do
    repository = Factories.repository(user: admin)

    expect {
      post "/api/v1/admin/pending_actions/invoke",
           params: {
             action_key: "submit_coding_changes",
             reason: "operator requested handoff",
             payload: {
               repository_id: repository.id,
               branch: "feature/api-handoff",
               title: "Submit handoff",
               description: "Capture the chat checkout."
             }
           },
           headers: auth(admin_token)
    }.not_to change(AdminAction, :count)

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("invalid_pending_action_payload")
    expect(parse_body.dig("error", "message")).to include("submit_coding_changes requires a persisted chat pending action")
    expect(ActiveJob::Base.queue_adapter.enqueued_jobs).not_to include(
      include(job: CodingHandoffConfirmJob)
    )
  end

  it "rejects actions declared as chat-bound without a separate API denylist" do
    expect {
      post "/api/v1/admin/pending_actions/invoke",
           params: {
             action_key: "spec_api_chat_required_action",
             reason: "operator requested repair",
             payload: {}
           },
           headers: auth(admin_token)
    }.not_to change(AdminAction, :count)

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("invalid_pending_action_payload")
    expect(parse_body.dig("error", "message")).to include("spec_api_chat_required_action requires a chat session")
  end
end
