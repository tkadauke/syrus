require "rails_helper"

RSpec.describe DiffReviewCommentFeedbackSubmission do
  include ActiveJob::TestHelper

  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:job) { Factories.job_record(user: user, repository: repository, state: "implemented", issue_title: "Reviewable diff") }
  let!(:version) { create_version(job: job, index: 1, base_sha: "base-sha", head_sha: "head-sha") }

  before { clear_enqueued_jobs }

  def create_comment(**attrs)
    job.diff_review_comments.create!({
      user: user,
      diff_review_version: version,
      surface: "job_source_diff",
      base_ref: "base-sha",
      head_ref: "head-sha",
      path: "app/models/widget.rb",
      side: "right",
      new_line: 12,
      diff_hunk: "@@ -10,2 +10,3 @@\n def call\n+  true",
      context: { "symbol" => "Widget#call" },
      body: "Please add a regression spec.",
      state: "draft"
    }.merge(attrs))
  end

  def create_version(job:, index:, base_sha:, head_sha:)
    DiffReviewVersion.create!(
      job: job,
      version_index: index,
      base_sha: base_sha,
      head_sha: head_sha,
      base_ref: "main",
      head_ref: "syrus/issue-42",
      source_key: "spec:#{job.id}:#{index}",
      trigger_kind: index == 1 ? "initial" : "chat_feedback",
      label: "Version #{index}",
      reason: index == 1 ? "initial" : "chat_feedback",
      files_snapshot: [],
      metadata: {}
    )
  end

  it "creates chat feedback with readable text and structured diff comment artifacts" do
    first = create_comment
    second = create_comment(path: "app/controllers/widgets_controller.rb", new_line: 7, body: "Guard this action.")

    result = described_class.call(job: job, comment_ids: [ second.id, first.id ], actor: user)

    expect(result).to be_success
    workflow = result.workflow
    expect(workflow).to have_attributes(trigger_kind: "chat_feedback")
    expect(workflow.artifact("chat_feedback")).to include("Please address these 2 diff review comments.")
    expect(workflow.artifact("chat_feedback")).to include("app/models/widget.rb:12")
    expect(workflow.artifact("feedback_source")).to include(
      "kind" => "diff_review_comments",
      "diff_review_comment_ids" => [ second.id, first.id ],
      "diff_review_version_ids" => [ version.id ],
      "submitted_by_user_id" => user.id
    )
    expect(workflow.artifact("diff_comments")).to contain_exactly(
      hash_including(
        "id" => first.id,
        "diff_review_version" => include(
          "id" => version.id,
          "version_index" => 1,
          "base_sha" => "base-sha",
          "head_sha" => "head-sha",
          "trigger_kind" => "initial",
          "label" => "Version 1"
        ),
        "path" => "app/models/widget.rb",
        "side" => "right",
        "new_line" => 12,
        "base_ref" => "base-sha",
        "head_ref" => "head-sha",
        "diff_hunk" => a_string_including("@@ -10,2 +10,3 @@"),
        "context" => { "symbol" => "Widget#call" },
        "body" => "Please add a regression spec."
      ),
      hash_including("id" => second.id, "path" => "app/controllers/widgets_controller.rb", "body" => "Guard this action.")
    )
  end

  it "submits whole-review comments alongside line-anchored comments" do
    line_comment = create_comment
    global_comment = job.diff_review_comments.create!(
      user: user,
      diff_review_version: version,
      surface: "job_source_diff",
      anchor_kind: "review",
      body: "Overall this looks solid, just tighten the naming."
    )

    result = described_class.call(job: job, comment_ids: [ global_comment.id, line_comment.id ], actor: user)

    expect(result).to be_success
    expect(result.workflow.artifact("chat_feedback")).to include("Whole-review comment")
    expect(result.workflow.artifact("chat_feedback")).to include("Overall this looks solid, just tighten the naming.")
    expect(result.workflow.artifact("diff_comments")).to contain_exactly(
      hash_including("id" => line_comment.id, "anchor_kind" => "line", "path" => "app/models/widget.rb"),
      hash_including("id" => global_comment.id, "diff_review_version" => include("id" => version.id), "anchor_kind" => "review", "path" => nil, "line" => nil)
    )
    expect(global_comment.reload).to have_attributes(state: "submitted", workflow: result.workflow)
  end

  it "marks review-note-derived comments in feedback text and structured artifacts" do
    comment = create_comment(
      body: "Please follow up on the review note.",
      context: {
        "source" => "review_note",
        "review_note_id" => 123,
        "review_note_title" => "Check lifecycle",
        "review_note_explanation" => "This range changes lifecycle behavior.",
        "review_note_reason_codes" => [ "state" ],
        "review_note_priority" => "high",
        "review_note_confidence" => 0.82,
        "review_note_range" => {
          "path" => "app/models/widget.rb",
          "side" => "new",
          "start_line" => 10,
          "end_line" => 12
        }
      }
    )

    result = described_class.call(job: job, comment_ids: [ comment.id ], actor: user)

    expect(result).to be_success
    expect(result.workflow.artifact("chat_feedback")).to include("[Review Note] app/models/widget.rb:12")
    expect(result.workflow.artifact("diff_comments")).to contain_exactly(
      hash_including(
        "id" => comment.id,
        "review_note" => {
          "id" => 123,
          "title" => "Check lifecycle",
          "explanation" => "This range changes lifecycle behavior.",
          "reason_codes" => [ "state" ],
          "priority" => "high",
          "confidence" => 0.82,
          "range" => {
            "path" => "app/models/widget.rb",
            "side" => "new",
            "start_line" => 10,
            "end_line" => 12
          }
        }
      )
    )
  end

  it "marks selected comments submitted and links them to the workflow after acceptance" do
    comment = create_comment

    result = described_class.call(job: job, comment_ids: [ comment.id ], actor: user)

    expect(result).to be_success
    expect(comment.reload).to have_attributes(state: "submitted", workflow: result.workflow)
    expect(comment.submitted_at).to be_present
  end

  it "rejects blank selection before creating a workflow" do
    expect {
      result = described_class.call(job: job, comment_ids: [], actor: user)
      expect(result).not_to be_success
      expect(result).to have_attributes(workflow: nil, comments: be_empty)
    }.not_to change { job.workflows.count }
  end

  it "rejects selections with no unresolved comments" do
    comment = create_comment(state: "resolved", resolved_at: Time.current)

    result = described_class.call(job: job, comment_ids: [ comment.id ], actor: user)

    expect(result).not_to be_success
    expect(result).to have_attributes(workflow: nil, comments: be_empty)
    expect(job.workflows.where(trigger_kind: "chat_feedback")).to be_empty
  end

  it "rejects submitted comments whose feedback workflow already succeeded" do
    workflow = Workflow.create!(job: job, user: user, trigger_kind: "chat_feedback", state: "succeeded")
    comment = create_comment(state: "submitted", workflow: workflow, submitted_at: 1.hour.ago)

    result = described_class.call(job: job, comment_ids: [ comment.id ], actor: user)

    expect(result).not_to be_success
    expect(result).to have_attributes(workflow: nil, comments: be_empty)
    expect(job.workflows.where(trigger_kind: "chat_feedback").sole).to eq(workflow)
  end

  it "allows submitted comments to be retried after their feedback workflow fails" do
    workflow = Workflow.create!(job: job, user: user, trigger_kind: "chat_feedback", state: "failed")
    comment = create_comment(state: "submitted", workflow: workflow, submitted_at: 1.hour.ago)

    result = described_class.call(job: job, comment_ids: [ comment.id ], actor: user)

    expect(result).to be_success
    expect(result.workflow).not_to eq(workflow)
    expect(comment.reload.workflow).to eq(result.workflow)
  end

  it "rejects duplicate active chat feedback workflows through the shared guard" do
    comment = create_comment
    active = Workflow.create!(job: job, user: user, trigger_kind: "chat_feedback", state: "running")
    attach_work_unit(active, kind: "chat_feedback", state: "running")

    result = described_class.call(job: job, comment_ids: job.diff_review_comments.pluck(:id), actor: user)

    expect(result).not_to be_success
    expect(result).to have_attributes(workflow: nil, comments: [ comment ])
    expect(job.workflows.where(trigger_kind: "chat_feedback").sole).to eq(active)
  end

  it "unapproves approved jobs through ChatFeedbackSubmission" do
    approved = Factories.job_record(user: user, repository: repository, state: "approved", approved_at: Time.current)
    approved_version = create_version(job: approved, index: 1, base_sha: "approved-base", head_sha: "approved-head")
    comment = create_comment
    comment.update!(job: approved, diff_review_version: approved_version)

    result = described_class.call(job: approved, comment_ids: [ comment.id ], actor: user)

    expect(result).to be_success
    expect(approved.reload).to be_implemented
    expect(approved.approved_at).to be_nil
  end
end
