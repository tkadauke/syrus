require "rails_helper"

RSpec.describe "App API pending feedback", type: :request do
  let_it_be(:user) { Factories.user }
  let_it_be(:repo) { Factories.repository(user: user, owner: "acme", name: "widgets", feedback_policy: "confirm") }
  let(:job_state) { "implemented" }
  let(:job) do
    Factories.job(
      repository: repo,
      issue_number: 42,
      issue_title: "Fix bridge",
      pr_number: 7,
      state: job_state
    )
  end

  def parse_body = JSON.parse(response.body)

  def submitted_feedback_for(comment)
    workflow = job.workflows.find(parse_body.fetch("workflow").fetch("id"))
    expect(workflow.trigger_kind).to eq("chat_feedback")
    expect(comment.reload.handling_workflow_id).to eq(workflow.id)
    workflow
  end

  def next_github_comment_id
    @next_github_comment_id ||= 10_000
    @next_github_comment_id += 1
  end

  def make_pr_comment(**attrs)
    PrReviewComment.create!({
      job: job,
      pr_type: "direct",
      comment_kind: "issue",
      github_comment_id: next_github_comment_id,
      github_handle: "reviewer",
      attributed_to: "external",
      actionable: true,
      body: "Please add tests",
      actioned_at: nil,
      actioned_by: nil,
      comment_created_at: 1.hour.ago
    }.merge(attrs))
  end

  before { sign_in_as(user) }

  describe "GET /api/v1/app/jobs/:job_id/pending_feedback" do
    it "filters non-pending comments in SQL" do
      make_pr_comment(actionable: true, handling_state: "handled", handled_at: Time.current)

      pending = make_pr_comment
      queries = capture_performance_budget { get "/api/v1/app/jobs/#{job.id}/pending_feedback" }

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("comments").pluck("id")).to contain_exactly(pending.id)
      expect(queries[:queries]).to include(a_string_matching(/FROM [`"]?pr_review_comments.*WHERE .*handling_state/i))
    end
    it "returns pending (unactioned, actionable, non-job-owner) comments" do
      comment = make_pr_comment(attributed_to: "external", actionable: true)
      make_pr_comment(attributed_to: "external", actionable: false)
      make_pr_comment(attributed_to: "job_owner", actionable: true)
      make_pr_comment(attributed_to: "external", actioned_at: Time.current, actioned_by: "auto_poll")

      get "/api/v1/app/jobs/#{job.id}/pending_feedback"

      expect(response).to have_http_status(:ok)
      body = parse_body
      expect(body["comments"].size).to eq(1)
      expect(body["comments"].first["id"]).to eq(comment.id)
      expect(body["comments"].first["attributed_to"]).to eq("external")
      expect(body["comments"].first["github_handle"]).to eq("reviewer")
      expect(body["feedback_policy"]).to eq("confirm")
    end

    it "returns failed retryable handling when policy is auto" do
      repo.update!(feedback_policy: "auto")
      make_pr_comment
      failed_workflow = Workflow.create!(job: job, trigger_kind: "pr_comment", state: "failed", agent_provider: "claude")
      retryable = make_pr_comment(
        handling_state: "failed",
        handling_workflow: failed_workflow,
        handling_failed_at: Time.current,
        handling_failure_reason: "rate_limit"
      )

      get "/api/v1/app/jobs/#{job.id}/pending_feedback"

      expect(response).to have_http_status(:ok)
      expect(parse_body.fetch("comments").map { |comment| comment.fetch("id") }).to eq([ retryable.id ])
      expect(parse_body.dig("comments", 0, "retryable")).to be(true)
    end

    it "401s when signed out" do
      sign_out

      get "/api/v1/app/jobs/#{job.id}/pending_feedback"

      expect(response).to have_http_status(:unauthorized)
    end
  end

  describe "POST /api/v1/app/jobs/:job_id/pending_feedback/:id/apply" do
    %w[implemented failed].each do |state|
      context "when the job is #{state}" do
        let(:job_state) { state }

        it "submits the comment body as feedback and marks handling active" do
          comment = make_pr_comment(body: "Add error handling please")

          post "/api/v1/app/jobs/#{job.id}/pending_feedback/#{comment.id}/apply"

          expect(response).to have_http_status(:created)
          expect(parse_body["message"]).to eq("Feedback applied.")
          workflow = submitted_feedback_for(comment)
          expect(comment.actioned_at).to be_nil
          expect(comment.actioned_by).to eq("operator:apply")
          expect(comment.handling_state).to eq("active")

          expect(workflow.artifacts).to include(
            "chat_feedback" => "Add error handling please",
            "feedback_source" => include("action" => "apply", "pr_review_comment_id" => comment.id)
          )
        end
      end
    end

    it "returns 404 for already-actioned comments" do
      comment = make_pr_comment(actioned_at: Time.current, actioned_by: "operator:ignore")

      post "/api/v1/app/jobs/#{job.id}/pending_feedback/#{comment.id}/apply"

      expect(response).to have_http_status(:not_found)
    end

    it "returns failed handling comments as pending and retryable" do
      workflow = Workflow.create!(job: job, trigger_kind: "chat_feedback", state: "failed")
      comment = make_pr_comment(
        actioned_at: nil,
        actioned_by: "operator:apply",
        handling_workflow: workflow,
        handling_state: "failed",
        handling_failed_at: 5.minutes.ago,
        handling_failure_reason: "rate_limit"
      )

      get "/api/v1/app/jobs/#{job.id}/pending_feedback"

      expect(response).to have_http_status(:ok)
      payload = parse_body["comments"].sole
      expect(payload["id"]).to eq(comment.id)
      expect(payload["handling_state"]).to eq("failed")
      expect(payload["handling_failure_reason"]).to eq("rate_limit")
      expect(payload["retryable"]).to be true
    end

    it "returns error when ChatFeedbackSubmission fails" do
      comment = make_pr_comment
      job.update!(state: "running")

      post "/api/v1/app/jobs/#{job.id}/pending_feedback/#{comment.id}/apply"

      expect(response).to have_http_status(:unprocessable_content)
    end
  end

  describe "POST /api/v1/app/jobs/:job_id/pending_feedback/:id/ignore" do
    it "marks the comment as ignored without creating a workflow" do
      comment = make_pr_comment

      expect { post "/api/v1/app/jobs/#{job.id}/pending_feedback/#{comment.id}/ignore" }
        .not_to change { [ job.workflows.count, job.job_chat_feedbacks.count ] }

      expect(response).to have_http_status(:ok)
      comment.reload
      expect(comment.actioned_by).to eq("operator:ignore")
      expect(comment.actioned_at).to be_present
      expect(comment.ignored_at).to be_present
      expect(parse_body.keys).to contain_exactly("v", "job", "actions")
      expect(parse_body.fetch("job")).to eq("id" => job.id)
    end

    it "returns 404 for already-actioned comments" do
      comment = make_pr_comment(actioned_at: Time.current, actioned_by: "auto_poll")

      post "/api/v1/app/jobs/#{job.id}/pending_feedback/#{comment.id}/ignore"

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "POST /api/v1/app/jobs/:job_id/pending_feedback/:id/replace" do
    %w[implemented failed].each do |state|
      context "when the job is #{state}" do
        let(:job_state) { state }

        it "submits custom text as feedback and marks handling active" do
          comment = make_pr_comment(body: "Original reviewer text")

          post "/api/v1/app/jobs/#{job.id}/pending_feedback/#{comment.id}/replace",
               params: { body: "Operator's rewritten instruction" }

          expect(response).to have_http_status(:created)
          expect(parse_body["message"]).to include("replacement")

          workflow = submitted_feedback_for(comment)
          expect(comment.actioned_by).to eq("operator:replace")
          expect(comment.actioned_at).to be_nil
          expect(comment.handling_state).to eq("active")

          expect(workflow.artifacts).to include(
            "chat_feedback" => "Operator's rewritten instruction",
            "feedback_source" => include("action" => "replace", "pr_review_comment_id" => comment.id)
          )
        end
      end
    end

    it "returns 422 when body is blank" do
      comment = make_pr_comment

      post "/api/v1/app/jobs/#{job.id}/pending_feedback/#{comment.id}/replace",
           params: { body: "" }

      expect(response).to have_http_status(:unprocessable_content)
      expect(comment.reload.actioned_at).to be_nil
    end
  end

  describe "POST /api/v1/app/jobs/:job_id/pending_feedback/:id/retry" do
    %w[implemented failed].each do |state|
      context "when the job is #{state}" do
        let(:job_state) { state }

        it "retries failed operator-applied feedback without retyping it" do
          comment = make_pr_comment
          original = job.workflows.create!(
            user: job.user,
            trigger_kind: "chat_feedback",
            state: "failed",
            artifacts: {
              "chat_feedback" => "Original feedback",
              "feedback_source" => { "pr_review_comment_id" => comment.id, "action" => "apply" }
            }
          )
          comment.mark_handling_started!(workflow: original, by: "operator:apply")
          comment.mark_handling_failed!(reason: "rate_limit")

          post "/api/v1/app/jobs/#{job.id}/pending_feedback/#{comment.id}/retry"

          expect(response).to have_http_status(:created)
          expect(parse_body["message"]).to eq("Retry addressing PR feedback started.")
          workflow = submitted_feedback_for(comment)
          expect(workflow).not_to eq(original)
          expect(workflow.artifacts).to include(
            "chat_feedback" => "Original feedback",
            "feedback_source" => include("action" => "retry", "pr_review_comment_id" => comment.id)
          )
          expect(comment.handling_state).to eq("active")
          expect(comment.actioned_by).to eq("operator:retry")
        end
      end
    end

    it "re-dispatches a Workflows::ExternalPrFeedback workflow when the original was external_pr_feedback" do
      allow(RepoAdversarialReviewPlan).to receive(:for_job).and_return(
        RepoAdversarialReviewPlan::Result.new(rounds: 0, source: "none", note: "disabled", criteria: [])
      )
      original = Workflow.create!(
        job: job,
        trigger_kind: "external_pr_feedback",
        state: "failed",
        artifacts: { "pr_comments" => [ { "author" => "reviewer", "body" => "Please add tests" } ] }
      )
      comment = make_pr_comment(
        handling_workflow: original,
        handling_state: "failed",
        handling_failed_at: Time.current,
        handling_failure_reason: "rate_limit"
      )
      original.update!(artifacts: original.artifacts.merge("pr_review_comment_ids" => [ comment.id ]))

      post "/api/v1/app/jobs/#{job.id}/pending_feedback/#{comment.id}/retry"

      expect(response).to have_http_status(:created)
      new_workflow = Workflow.find(parse_body["workflow"]["id"])
      expect(new_workflow.trigger_kind).to eq("external_pr_feedback")
      expect(new_workflow.work_unit).to be_present
      expect(comment.reload.handling_state).to eq("active")
      expect(comment.actioned_by).to eq("operator:retry")
    end

    it "blocks duplicate retries while the same comment has an active workflow" do
      original = Workflow.create!(job: job, trigger_kind: "chat_feedback", state: "failed")
      comment = make_pr_comment(
        handling_workflow: original,
        handling_state: "failed",
        handling_failed_at: Time.current,
        handling_failure_reason: "rate_limit"
      )
      attach_work_unit(Workflow.create!(
        job: job,
        trigger_kind: "chat_feedback",
        state: "running",
        artifacts: { "feedback_source" => { "pr_review_comment_id" => comment.id } }
      ))

      expect { post "/api/v1/app/jobs/#{job.id}/pending_feedback/#{comment.id}/retry" }
        .not_to change { [ job.workflows.count, job.job_chat_feedbacks.count ] }

      expect(response).to have_http_status(:conflict)
    end

    it "blocks duplicate retries when a WorkUnit-owned workflow references the same comment" do
      original = Workflow.create!(job: job, trigger_kind: "chat_feedback", state: "failed")
      comment = make_pr_comment(
        handling_workflow: original,
        handling_state: "failed",
        handling_failed_at: Time.current,
        handling_failure_reason: "rate_limit"
      )
      workflow = Workflow.create!(
        job: job,
        trigger_kind: "chat_feedback",
        state: "running",
        artifacts: { "feedback_source" => { "pr_review_comment_id" => comment.id } }
      )
      attach_work_unit(workflow)

      expect { post "/api/v1/app/jobs/#{job.id}/pending_feedback/#{comment.id}/retry" }
        .not_to change { [ job.workflows.count, job.job_chat_feedbacks.count ] }

      expect(response).to have_http_status(:conflict)
    end

    it "retains a work_kind retry behind an unrelated active WorkUnit" do
      # `active_feedback_workflow_for?` only flags a conflict
      # when the active workflow references *this* comment. An unrelated
      # active feedback workflow for the same job still shares the
      # "job:<id>" lock, so the retry must materialize and wait its turn.
      other_comment = make_pr_comment(handling_state: "active")
      attach_work_unit(Workflow.create!(
        job: job,
        trigger_kind: "pr_comment",
        state: "running",
        artifacts: { "pr_review_comment_ids" => [ other_comment.id ] }
      ))

      original = Workflow.create!(
        job: job,
        trigger_kind: "external_pr_feedback",
        state: "failed",
        artifacts: { "pr_comments" => [ { "author" => "reviewer", "body" => "Please add tests" } ] }
      )
      comment = make_pr_comment(
        handling_workflow: original,
        handling_state: "failed",
        handling_failed_at: Time.current,
        handling_failure_reason: "rate_limit"
      )
      original.update!(artifacts: original.artifacts.merge("pr_review_comment_ids" => [ comment.id ]))

      post "/api/v1/app/jobs/#{job.id}/pending_feedback/#{comment.id}/retry"

      expect(response).to have_http_status(:created)
      workflow = Workflow.find(parse_body["workflow"]["id"])
      expect(workflow.work_unit.reload).to have_attributes(
        state: "blocked",
        blocked_reason: WorkUnits::Gates::ActiveWorkLock::REASON
      )
      expect(comment.reload.handling_state).to eq("active")
    end
  end

  def sign_out
    delete "/session"
  end
end
