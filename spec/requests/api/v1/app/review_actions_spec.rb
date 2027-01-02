require "rails_helper"

RSpec.describe "Job review actions", type: :request do
  let(:actor) { Factories.user(admin: true) }
  let(:job) { Factories.job(repository: Factories.repository(user: actor), pr_number: 51, pr_checks_state: "pending") }
  def current = Actions::Review::PullRequest.new(actor, job.reload).identity

  before { sign_in_as(actor) }

  def read(command = nil, query: "", **options)
    body = { account: actor.id, provider: "core.review", route: "/jobs", selection: [], current:, command:, query: }
    post "/api/v1/app/actions/#{command ? 'lookup' : 'discover'}", params: body.merge(options), as: :json
    expect(response).to be_successful
    expect(response.parsed_body.fetch("failed")).to be(false)
    response.parsed_body.fetch("rows")
  end

  it "limits checks to pending or failing heads and rejects a confirmation after the head changes" do
    target = current
    expect(read).to include(include("key" => "recheck_pr_checks", "disabled" => nil))
    job.update!(pr_checks_state: "passing", pr_checks_sha: "a" * 40)
    expect(read).to include(include("key" => "recheck_pr_checks", "disabled" => be_present))
    post "/api/v1/app/jobs/#{job.id}/recheck_pr_checks", params: { review_action: target.merge(account: actor.id) }, as: :json
    expect(response).to have_http_status(:conflict)
  end

  it "resolves a visible link and queues the existing manual feedback poll" do
    target = current
    post "/api/v1/app/review_actions/target", params: { account: actor.id, command: "copy_pr_link", target: }, as: :json
    expect(response.parsed_body).to include("pr_url" => "https://github.com/#{job.repository.slug}/pull/51")
    expect {
      post "/api/v1/app/jobs/#{job.id}/poll_feedback", params: { review_action: target.merge(account: actor.id) }, as: :json
    }.to have_enqueued_job(PollPullRequestJob).with(job.id, manual: true)
    expect(response).to be_successful
  end

  it "refuses a different Run in the path and stops the selected Run" do
    run = job.initial_run
    run.update!(state: "running")
    choice = read("stop_run", query: "RUN-#{run.id}").sole
    body = { review_action: choice.slice("type", "id", "revision").merge(account: actor.id) }
    post "/api/v1/app/jobs/#{job.id}/runs/#{run.id + 1}/stop", params: body, as: :json
    expect(response).to have_http_status(:conflict)
    expect(run.reload).to be_running
    post "/api/v1/app/jobs/#{job.id}/runs/#{run.id}/stop", params: body, as: :json
    expect(run.reload).to be_cancelled
    expect(read("stop_run")).to be_empty
  end

  it "withdraws actioned comments and never substitutes another comment" do
    job.repository.update!(feedback_policy: "confirm")
    comment = job.pr_review_comments.create!(pr_type: "direct", comment_kind: "issue", github_comment_id: 92,
      attributed_to: "member", actionable: true, body: "Fix the heading", comment_created_at: Time.current)
    choice = read("ignore", query: comment.id.to_s).sole
    body = { review_action: choice.slice("type", "id", "revision").merge(account: actor.id) }
    post "/api/v1/app/jobs/#{job.id}/pending_feedback/#{comment.id}/ignore", params: body, as: :json
    expect(comment.reload).to be_ignored
    expect(read("ignore")).to be_empty
    post "/api/v1/app/jobs/#{job.id}/pending_feedback/#{comment.id}/ignore", params: body, as: :json
    expect(response).to have_http_status(:conflict)
  end

  it "allows a reader to copy the PR but withholds execution and rejects forged targets" do
    reader = Factories.user(admin: false)
    job.repository.repository_memberships.create!(user: reader, role: "read")
    sign_in_as(reader)
    rows = read(account: reader.id).pluck("key")
    expect(rows).to include("copy_pr_link", "edit_diff_preferences")
    expect(rows).not_to include("check_mergeability", "poll_feedback", "diagnose")
    post "/api/v1/app/review_actions/target",
      params: { account: reader.id, command: "rebase", target: current }, as: :json
    expect(response).to have_http_status(:conflict)
  end

  it "rejects a now private explicit target and a stale account" do
    choice = read("copy_pr_link", current: nil, query: job.slug).sole
    expect(choice).to include("id" => job.id.to_s)
    sign_in_as(Factories.user(admin: false))
    post "/api/v1/app/review_actions/target",
      params: { account: actor.id, command: "copy_pr_link", target: choice }, as: :json
    expect(response).to have_http_status(:forbidden)
  end

  it "explains an unsatisfied approval without allowing a landing bypass" do
    job.update!(landing_queue_blocked_reason: { "key" => "approval_not_satisfied" })
    expect(read).to include(include("key" => "override_landing_blocker", "disabled" => be_present))
    post "/api/v1/app/jobs/#{job.id}/override_landing_blocker", params: {
      blocker_key: "approval_not_satisfied", reason: "Test", review_action: current.merge(account: actor.id)
    }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(job.reload.landing_blocker_override_key).to be_nil
  end

  it "previews and retries the replacement text associated with the failed comment" do
    failed = Factories.job_record(user: actor, state: "failed", pr_number: 17)
    failed.repository.update!(feedback_policy: "confirm")
    comment = failed.pr_review_comments.create!(pr_type: "direct", comment_kind: "issue", github_comment_id: 93,
      attributed_to: "member", actionable: true, body: "Original", comment_created_at: Time.current)
    original = failed.workflows.create!(trigger_kind: "chat_feedback", state: "failed", artifacts: {
      "chat_feedback" => "Revised guidance", "feedback_source" => { "pr_review_comment_id" => comment.id, "action" => "replace" }
    })
    comment.mark_handling_started!(workflow: original, by: "operator:replace")
    comment.mark_handling_failed!(reason: "rate_limit")
    path = "/api/v1/app/jobs/#{failed.id}/pending_feedback"
    get path
    revision = response.parsed_body.fetch("comments").sole.fetch("review_action_revision")
    target = { type: "feedback", id: comment.id.to_s, revision: }
    post "/api/v1/app/review_actions/target", params: { account: actor.id, command: "retry", target: }, as: :json
    expect(response.parsed_body).to include("body" => "Revised guidance", "workflow_id" => original.id)
    post "#{path}/#{comment.id}/retry", params: { review_action: target.merge(account: actor.id) }, as: :json
    expect(response).to have_http_status(:created)
    expect(comment.reload.handling_workflow).not_to eq(original)
    expect(comment.handling_workflow.artifact("chat_feedback")).to eq("Revised guidance")
  end

  context "with a failed review" do
    let(:actor) { Factories.user(admin: false) }
    let(:job) { Factories.job_record(user: actor, state: "failed", pr_number: 12) }
    let(:workflow) { job.workflows.create!(trigger_kind: "initial", state: "failed", started_at: 1.minute.ago) }
    let!(:implementation) do
      workflow.steps.create!(kind: "implement", position: 1, state: "succeeded")
        .runs.create!(job:, trigger_kind: "initial", state: "succeeded", head_sha: "a" * 40)
    end
    let(:step) do
      workflow.steps.create!(kind: "security_review", position: 2, state: "failed",
        details: { "reviewed_head_sha" => "a" * 40, "required" => true, "failure_code" => "review_evidence_capture_failed" })
    end
    let!(:run) { step.runs.create!(job:, state: "failed", trigger_kind: "initial", agent_summary: "Review report missing") }
    def focus = Actions::Review::Execution.new(actor, run.reload).identity

    it "opens only current evidence and rejects a changed implementation head" do
      expect(read(focus:).pluck("key")).to include("override_outcome", "explain_failure")
      selected = focus
      post "/api/v1/app/review_actions/target", params: { account: actor.id, command: "override_outcome", target: selected }, as: :json
      digest = response.parsed_body.fetch("fingerprints").sole
      implementation.update!(head_sha: "b" * 40)
      expect(read(focus:)).to include(include("key" => "override_outcome", "disabled" => be_present))
      post "/api/v1/app/jobs/#{job.id}/workflow_outcome_overrides", params: {
        review_action: selected.merge(account: actor.id), fingerprint_digest: digest, reason: "Independent review"
      }, as: :json
      expect(response).to have_http_status(:conflict)
      expect(workflow.workflow_outcome_overrides).to be_empty
    end

    it "binds the non-admin operator's decision to the selected evidence" do
      digest = WorkflowOutcomeOverrides::CandidateResolver.for_job(job).sole.fingerprint.digest
      post "/api/v1/app/jobs/#{job.id}/workflow_outcome_overrides", params: {
        review_action: focus.merge(account: actor.id), fingerprint_digest: digest, reason: "Outage verified"
      }, as: :json
      expect(response).to have_http_status(:created)
      expect(workflow.workflow_outcome_overrides.sole).to have_attributes(actor:, step:, reason: "Outage verified")
    end
  end
end
