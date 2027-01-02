require "rails_helper"

RSpec.describe "Job workspace actions", type: :request do
  let(:user) { Factories.user }
  let(:repo) { Factories.repository(user:) }
  let(:job) { Factories.job_record(repository: repo, state: "implemented") }
  let(:workflow) { Workflow.create!(job:, trigger_kind: "initial") }
  let(:warning) do
    WorkflowWarnings.record!(workflow:, kind: "grader_side_effect", title: "Unexpected files", evidence: {}, suggested_prompt: "Clean up")
  end

  before { sign_in_as(user) }

  def read(group, record = 0, command: nil, query: "", actor: user)
    focus = { id: job.id.to_s, type: "job_#{group}", revision: "#{record}.1" }
    body = { account: actor.id, provider: "core.job_workspace", route: "/jobs/#{job.id}", selection: [], focus:, command:, query: }
    post "/api/v1/app/actions/#{command ? 'lookup' : 'discover'}", params: body, as: :json
    expect(response).to have_http_status(:ok)
    expect(response.parsed_body.fetch("failed")).to be(false)
    response.parsed_body.fetch("rows")
  end

  it "scopes source access and job chat to the signed-in operator" do
    expect(read("source").pluck("key")).to include("copyPath", "discuss", "createJob")
    other = Factories.user
    sign_in_as(other)
    expect(read("source", actor: other)).to be_empty
  end

  it "requires an exact review version and an eligible stage for feedback" do
    version = DiffReviewVersions::Creator.call(job:, base_sha: "base", head_sha: "head", source_key: "spec", trigger_kind: "initial", files: [])
    expect(read("diff", version.id).pluck("key")).to include("submitReview", "addComment", "explain")
    expect(read("diff", -1)).to be_empty
    job.update!(state: "running")
    expect(read("diff", version.id).pluck("key")).not_to include("submitReview")
  end

  it "submits the confirmed draft revision to the feedback workflow" do
    version = DiffReviewVersions::Creator.call(job:, base_sha: "base", head_sha: "head", source_key: "spec", trigger_kind: "initial", files: [])
    draft = job.diff_review_comments.create!(diff_review_version: version, user:, surface: "job_review",
      path: "file.rb", side: "left", old_line: 3, body: "Please revise")
    path = "/api/v1/app/jobs/#{job.id}/diff_review_comments"
    get path, params: { diff_review_version_id: version.id }, as: :json
    revision = response.parsed_body.fetch("comments").sole.fetch("updated_at")
    post "#{path}/submit", params: { diff_review_version_id: version.id, comment_ids: [ draft.id ],
      action_revisions: { draft.id.to_s => revision } }, as: :json
    expect(response).to have_http_status(:created)
    expect(draft.reload.workflow.artifact("diff_comments").sole).to include("id" => draft.id, "side" => "left", "old_line" => 3)
  end

  %i[edit resolve delete].each do |change|
    it "rejects the whole confirmation when a draft changes during submission (#{change})" do
      version = DiffReviewVersions::Creator.call(job:, base_sha: "base", head_sha: "head", source_key: "spec", trigger_kind: "initial", files: [])
      drafts = %w[first second].map do |body|
        job.diff_review_comments.create!(diff_review_version: version, user:, surface: "job_review",
          path: "file.rb", side: "right", new_line: 2, body:)
      end
      revisions = drafts.to_h { |draft| [ draft.id.to_s, draft.updated_at.iso8601(6) ] }

      # Let another request win after the controller accepts the selection but before submission takes its locks.
      allow(DiffReviewCommentFeedbackSubmission).to receive(:call).and_wrap_original do |submit, **args, &block|
        drafts.last.update!(body: "Unconfirmed") if change == :edit
        drafts.last.resolve! if change == :resolve
        drafts.last.destroy! if change == :delete
        submit.call(**args, &block)
      end

      post "/api/v1/app/jobs/#{job.id}/diff_review_comments/submit", params: {
        diff_review_version_id: version.id, comment_ids: drafts.map(&:id), action_revisions: revisions
      }, as: :json
      expect(response).to have_http_status(:conflict)
      expect(job.workflows.where(trigger_kind: "chat_feedback")).to be_empty
      expect(drafts.first.reload.state).to eq("draft")
    end
  end

  it "rejects edited or foreign drafts and never submits a surviving subset" do
    version = DiffReviewVersions::Creator.call(job:, base_sha: "base", head_sha: "head", source_key: "spec", trigger_kind: "initial", files: [])
    attrs = { diff_review_version: version, surface: "job_review", path: "file.rb", side: "right", new_line: 2, body: "Draft" }
    mine = job.diff_review_comments.create!(**attrs, user:)
    other = job.diff_review_comments.create!(**attrs, user: Factories.user)
    path = "/api/v1/app/jobs/#{job.id}/diff_review_comments"
    revisions = [ mine, other ].to_h { |comment| [ comment.id.to_s, comment.updated_at.iso8601(6) ] }
    delete "#{path}/#{other.id}", params: { diff_review_version_id: version.id, action_revision: revisions[other.id.to_s] }, as: :json
    expect(response).to have_http_status(:conflict)
    post "#{path}/submit", params: { diff_review_version_id: version.id, comment_ids: [ mine.id, other.id ], action_revisions: revisions }, as: :json
    expect(response).to have_http_status(:conflict)
    post "#{path}/submit", params: { diff_review_version_id: version.id, comment_ids: [ mine.id ], action_revisions: revisions }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(mine.reload.state).to eq("draft")
    mine.update!(body: "Edited")
    delete "#{path}/#{mine.id}", params: { diff_review_version_id: version.id, action_revision: revisions[mine.id.to_s] }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(mine.reload.body).to eq("Edited")
    delete "#{path}/#{mine.id}", params: { diff_review_version_id: version.id, action_revision: mine.updated_at.iso8601(6) }, as: :json
    expect(response).to have_http_status(:ok)
    expect(job.diff_review_comments.reload).to contain_exactly(other)
  end

  it "keeps a replacement preview safe from an old stop or log request" do
    env = job.preview_environments.create!(state: "running")
    expect(read("delivery", env.id).pluck("key")).to include("stopPreview", "copyPreview", "previewLogs")
    expect(read("delivery", env.id + 1).pluck("key")).not_to include("stopPreview", "startPreview")
    path = "/api/v1/app/jobs/#{job.id}/preview"
    get "#{path}/logs", params: { preview_id: env.id + 1 }, as: :json
    expect(response).to have_http_status(:not_found)
    delete path, params: { preview_id: (env.id + 1).to_s }, as: :json
    expect(response).to have_http_status(:not_found)
    expect(env.reload.state).to eq("running")
    delete path, params: { preview_id: env.id.to_s }, as: :json
    expect(env.reload.state).to eq("stopping")
  end

  it "withdraws a cached fallback preview when the last provider is disabled" do
    # The plugin registry is the external capability boundary.
    allow(Syrus::Plugin::PreviewProvider).to receive(:configured?).and_return(true)
    stub_repository_content(repo, files: {})
    cache = ActiveSupport::Cache::MemoryStore.new
    allow(Rails).to receive(:cache).and_return(cache)
    App::PreviewProjectsSnapshot.refresh!(job)
    expect(read("delivery").pluck("key")).to include("startPreview")
    allow(Syrus::Plugin::PreviewProvider).to receive(:configured?).and_return(false)
    expect(read("delivery").pluck("key")).not_to include("startPreview")
    post "/api/v1/app/jobs/#{job.id}/preview", params: { project_id: "repo" }, as: :json
    expect(response).to have_http_status(:unprocessable_content)
    expect(job.preview_environments).to be_empty
  end

  it "requires deployment configuration and preserves the approval and revision checks" do
    cache = ActiveSupport::Cache::MemoryStore.new
    allow(Rails).to receive(:cache).and_return(cache)
    expect(read("delivery").pluck("key")).not_to include("deploy")
    stub_repository_content(repo, files: { ".syrus.yml" => "deploy:\n  run: bin/deploy\n" })
    result = RepoDefaultBranchSyrusYml.new(repository: repo, user:).resolve
    RepoDefaultBranchSyrusYmlCache.new(repository: repo, user:).write(result:, revision: "current")
    expect(read("delivery")).to include(include("key" => "deploy", "disabled" => be_present))
    post "/api/v1/app/jobs/#{job.id}/deploy", params: { expected_revision: job.entity_revision + 1 }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(job.workflows.where(trigger_kind: "deploy")).to be_empty
  end

  it "binds warning choices to the operation, job and reviewed revision" do
    warning
    expect(read("workflow").pluck("key")).to contain_exactly("followUp", "dismiss")
    choice = read("workflow", command: "dismiss", query: "Unexpected").sole
    expect(choice.fetch("id")).to eq(warning.id.to_s)
    expect(read("workflow", command: "skipReview")).to be_empty
    warning.update!(title: "New evidence")
    post "/api/v1/app/jobs/#{job.id}/workflow_warnings/#{warning.id}/dismiss",
      params: { from_actions: true, action_revision: choice.fetch("revision") }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(warning.reload).to be_pending
    warning.dismiss!
    expect(read("workflow")).to be_empty
  end

  it "does not file a follow-up when dismissal wins before the filing lock" do
    allow(WorkflowWarnings::FileFixJob).to receive(:call).and_wrap_original do |file, **args, &block|
      warning.dismiss!
      file.call(**args, &block)
    end

    post "/api/v1/app/jobs/#{job.id}/workflow_warnings/#{warning.id}/file_job",
      params: { from_actions: true, action_revision: warning.updated_at.iso8601(6), prompt: "Fix it" }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(warning.reload.created_job).to be_nil
  end

  it "keeps the warning pending when a retry starts before skip takes the lock" do
    job.update!(pr_number: 12)
    warning.update!(kind: PostImplementationReviewFailure::KIND)
    allow(PostImplementationReviewRecovery).to receive(:skip).and_wrap_original do |skip, **args, &block|
      Workflow.create!(job:, trigger_kind: "manual_post_implementation_review", state: "running")
      skip.call(**args, &block)
    end

    post "/api/v1/app/jobs/#{job.id}/workflow_warnings/#{warning.id}/skip_review",
      params: { from_actions: true, action_revision: warning.updated_at.iso8601(6) }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(warning.reload).to be_pending
  end

  it "does not retry a warning skipped before the retry lock" do
    job.update!(pr_number: 12)
    warning.update!(kind: PostImplementationReviewFailure::KIND)
    allow(PostImplementationReviewRecovery).to receive(:retry).and_wrap_original do |retry_review, **args, &block|
      PostImplementationReviewRecovery.skip(warning:, actor: user)
      retry_review.call(**args, &block)
    end

    post "/api/v1/app/jobs/#{job.id}/workflow_warnings/#{warning.id}/retry_review",
      params: { from_actions: true, action_revision: warning.updated_at.iso8601(6) }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(job.workflows.where(trigger_kind: "manual_post_implementation_review")).to be_empty
  end

  it "reserves recovery for failed post-implementation reviews with retry gated on a PR" do
    warning.update!(kind: PostImplementationReviewFailure::KIND)
    keys = read("workflow", warning.id).pluck("key")
    expect(keys).to include("skipReview")
    expect(keys & %w[retryReview dismiss]).to be_empty
    job.update!(pr_number: 12)
    expect(read("workflow", warning.id).pluck("key")).to include("retryReview")
    Workflow.create!(job:, trigger_kind: "manual_post_implementation_review", state: "running")
    expect(read("workflow", warning.id)).to include(include("key" => "retryReview", "disabled" => be_present))
    post "/api/v1/app/jobs/#{job.id}/workflow_warnings/#{warning.id}/skip_review",
      params: { from_actions: true, action_revision: warning.updated_at.iso8601(6) }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(warning.reload).to be_pending
  end
end
