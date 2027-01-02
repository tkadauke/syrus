require "rails_helper"

RSpec.describe "Job review actions", type: :request do
  let(:actor) { Factories.user(admin: true) }
  let(:job) { Factories.job(repository: Factories.repository(user: actor), pr_number: 51, pr_checks_state: "pending") }
  def current = Actions::Review::PullRequest.new(actor, job.reload).identity

  before { sign_in_as(actor) }

  def read(command = nil, query: "", **options)
    body = { account: actor.id, provider: "core.review", route: "/jobs", selection: [], command:, query: }
    body[:current] = current unless options.key?(:current)
    post "/api/v1/app/actions/#{command ? 'lookup' : 'discover'}", params: body.merge(options), as: :json
    expect(response).to be_successful
    expect(response.parsed_body.fetch("failed")).to be(false)
    response.parsed_body.fetch("rows")
  end

  it "finds the operator's PR and pending comment behind visible read-only peers" do
    owner = Factories.user(admin: false)
    selected = Factories.job_record(user: owner, state: "implemented", pr_number: 8)
    selected.repository.update!(feedback_policy: "confirm")
    other = Factories.job_record(state: "implemented", pr_number: 9)
    other.repository.repository_memberships.create!(user: owner, role: "read")
    comments = [ selected, other ].map do |parent|
      parent.pr_review_comments.create!(pr_type: "direct", comment_kind: "issue", github_comment_id: 94,
        attributed_to: "member", actionable: true, body: "Update the docs", comment_created_at: Time.current)
    end
    sign_in_as(owner)
    expect(read("poll_feedback", account: owner.id, current: nil).pluck("id")).to contain_exactly(selected.id.to_s)
    expect(read("apply", account: owner.id, current: nil).pluck("id")).to contain_exactly(comments.first.id.to_s)
    selected.repository.update!(feedback_policy: "auto")
    expect(read("apply", account: owner.id, current: nil)).to be_empty
  end

  it "queues fresh mergeability and check polls for the selected PR" do
    expect {
      post "/api/v1/app/jobs/#{job.id}/check_mergeability", params: { review_action: current.merge(account: actor.id) }, as: :json
    }.to have_enqueued_job(PollRebaseJob).with(job.id, bypass_cache: true)
    expect {
      post "/api/v1/app/jobs/#{job.id}/recheck_pr_checks", params: { review_action: current.merge(account: actor.id) }, as: :json
    }.to have_enqueued_job(PollPullRequestJob).with(job.id, manual: true)
  end

  it "permits a new one-time decision after consumption but rejects a changed head and a duplicate" do
    repo = Factories.repository(user: actor, auto_merge_enabled: true, main_branch_health_enabled: true)
    selected = Factories.job_record(repository: repo, state: "approved", pr_number: 7, branch_name: "review",
      pr_mergeable: true, pr_mergeable_checked_at: Time.current, github_mergeable_state: "clean",
      mergeability_checked_at: Time.current, mergeability_base_sha: "base", mergeability_head_sha: "head",
      pr_checks_checked_at: Time.current, pr_checks_state: "failing", pr_checks_sha: "head",
      pr_checks_base_sha: "base", pr_checks_failing_names: [ "lint" ],
      landing_blocker_override_key: "pr_checks_failing_inherited", landing_blocker_override_used_at: 1.hour.ago)
    LandingQueueProcessor.refresh_snapshot!(Job.visible_to(actor).where(id: selected.id))
    target = -> { Actions::Review::PullRequest.new(actor, selected.reload).identity.merge(account: actor.id) }
    body = { blocker_key: "pr_checks_failing_base_unknown", reason: "Reviewed missing baseline", review_action: target.call }
    path = "/api/v1/app/jobs/#{selected.id}/override_landing_blocker"
    expect(selected.landing_queue_blocked_reason).to include("key" => body[:blocker_key])
    selected.update!(pr_checks_sha: "other")
    post path, params: body, as: :json
    expect(response).to have_http_status(:conflict)
    selected.update!(pr_checks_sha: "head")
    expect {
      post path, params: body.merge(review_action: target.call), as: :json
    }.to have_enqueued_job(LandingQueueProcessorJob)
    expect(selected.reload).to have_attributes(landing_blocker_override_used_at: nil, landing_blocker_override_reason: body[:reason])
    post path, params: body.merge(review_action: target.call), as: :json
    expect(response).to have_http_status(:conflict)
  end

  it "starts a rebase on the selected pull request" do
    selected = Factories.job_record(user: actor, state: "implemented", pr_number: 17, branch_name: "work")
    guard = Actions::Review::PullRequest.new(actor, selected).identity.merge(account: actor.id)
    expect {
      post "/api/v1/app/jobs/#{selected.id}/rebase", params: { review_action: guard }, as: :json
    }.to change { selected.workflows.where(trigger_kind: "rebase").count }.by(1)
  end

  it "retries ingestion of a blocked external pull request" do
    selected = Factories.job(user: actor, repository: Factories.repository(user: actor), state: "implemented", kind: "external_pr", issue_number: nil,
      external_pr_number: 17, external_pr_fork: false, branch_name: "work")
    selected.update_columns(state: "failed")
    selected.workflows.create!(trigger_kind: "external_pr_ingest", state: "failed")
    guard = Actions::Review::PullRequest.new(actor, selected).identity.merge(account: actor.id)
    expect {
      post "/api/v1/app/jobs/#{selected.id}/retry_pr_ingestion", params: { review_action: guard }, as: :json
    }.to change { selected.workflows.where(trigger_kind: "external_pr_ingest").count }.by(1)
  end

  %w[apply replace].each do |action|
    it "starts work with the selected comment's #{action} instructions" do
      selected = Factories.job_record(user: actor, state: "implemented", pr_number: 15)
      selected.repository.update!(feedback_policy: "confirm")
      comment = selected.pr_review_comments.create!(pr_type: "direct", comment_kind: "issue", github_comment_id: 94,
        attributed_to: "member", actionable: true, body: "Original", comment_created_at: Time.current)
      guard = Actions::Review::Feedback.new(actor, comment).identity.merge(account: actor.id)
      post "/api/v1/app/jobs/#{selected.id}/pending_feedback/#{comment.id}/#{action}",
        params: { review_action: guard, body: "Edited" }, as: :json
      expect(response).to have_http_status(:created)
      expect(comment.reload.handling_workflow.artifact("chat_feedback")).to eq(action == "apply" ? "Original" : "Edited")
    end
  end

  context "with a failed attempt" do
    let(:job) do
      Factories.job_with_run(user: actor, state: "failed",
        workflow_attrs: { state: "failed", started_at: 2.minutes.ago, finished_at: 1.minute.ago },
        step_attrs: { position: 1, state: "failed", finished_at: 1.minute.ago },
        run_attrs: { state: "failed", finished_at: 1.minute.ago })
    end
    let(:workflow) { job.latest_workflow }
    let(:run) { workflow.latest_run }
    let(:guard) { Actions::Review::Execution.new(actor, run).identity.merge(account: actor.id) }
    let(:path) { "/api/v1/app/jobs/#{job.id}/workflows/#{workflow.id}/retry_step" }

    it "resumes the exact provider session" do
      ProviderSession.create!(resumable: run, run:, session_id: "session-1", provider: job.agent_provider)
      post "/api/v1/app/jobs/#{job.id}/resume", params: { review_action: guard, source_run_id: run.id }, as: :json
      expect(response).to be_successful
      expect(workflow.reload.latest_run.parent_session_id).to eq("session-1")
    end

    it "describes the recovery and carries guidance to the next attempt of that step" do
      post "/api/v1/app/review_actions/target", params: { account: actor.id, command: "retry_step", target: guard }, as: :json
      expect(response.parsed_body).to include("step_id" => run.step_id, "consequence" => be_present)
      expect {
        post path, params: { review_action: guard, retry_context: "Fix the clock dependency" }, as: :json
      }.to change { run.step.runs.count }.by(1)
      expect(workflow.reload.artifact("replay_context")).to include("Fix the clock dependency")
    end

    it "rejects a stale grader batch and queues only the reviewed snapshot" do
      allow(Feature).to receive(:distributed_workflow_dag_enabled?).and_return(true)
      allow(WorkflowSourceSnapshots::RerunPublisher).to receive(:ensure!)
      allow(RunQueueResolver).to receive(:resolve_candidate).and_return(
        RunQueueResolver::Decision.new(queue_name: "runs", requirements: {}, sticky_resume: false, blocked_reason: nil, details: {})
      )
      snapshot = WorkflowSourceSnapshots.record!(workflow:, creator_step: run.step, source_ref: "refs/syrus/snapshot",
        source_sha: "a" * 40, tree_sha: "b" * 40)
      run.step.update!(kind: "grader", placement_policy: Step::PlacementPolicy::IMMUTABLE_SOURCE_CHECKOUT,
        details: { "name" => "lint", "source_snapshot_id" => snapshot.id, "timed_out" => true })
      workflow.steps.create!(kind: "grader_collect", position: 2, state: "failed")
      target = current
      post "/api/v1/app/review_actions/target", params: { account: actor.id, command: "rerun_graders", target: }, as: :json
      expect(response.parsed_body).to include("graders" => [ "lint" ], "head" => snapshot.source_sha)
      body = { review_action: target.merge(account: actor.id), mode: "rerun_graders", batch: response.parsed_body.fetch("batch") }
      post path, params: body.merge(batch: "stale"), as: :json
      expect(response).to have_http_status(:conflict)
      expect { post path, params: body, as: :json }.to change { run.step.runs.count }.by(1)
      expect(run.step.reload.details["source_snapshot_id"]).to eq(snapshot.id)
    end
  end

  it "keeps older eligible transcripts discoverable behind a page of empty runs" do
    older = Factories.run(job:, state: "succeeded")
    JobLog.append!(run: older, chunk: "ready")
    Actions::Catalog::MAX.times { Factories.run(job:, state: "succeeded") }
    expect(read("copy_transcript", query: older.id.to_s).pluck("id")).to include(older.id.to_s)
    expect(read("download_artifact").pluck("id")).to include(older.id.to_s)
  end

  it "batches run identity and artifact reads across picker choices" do
    first = job.initial_run
    JobLog.append!(run: first, chunk: "initial")
    count_reads = lambda do
      count = 0
      listener = ->(*args) { count += 1 if args.last[:sql].match?(/\ASELECT/i) }
      ActiveSupport::Notifications.subscribed(listener, "sql.active_record") do
        expect(read("copy_run_identifier").pluck("id")).to include(first.id.to_s)
        expect(read("download_artifact").pluck("id")).to include(first.id.to_s)
      end
      count
    end
    read
    small = count_reads.call
    15.times { JobLog.append!(run: Factories.run(job:, state: "succeeded"), chunk: "done") }
    # Per picker allow one extra association preload and two framework reads, never one query per run.
    expect(count_reads.call).to be <= small + 6
  end

  it "queues a diagnostic only for the selected active run" do
    run = job.initial_run
    guard = Actions::Review::Execution.new(actor, run).identity.merge(account: actor.id)
    expect {
      post "/api/v1/app/jobs/#{job.id}/runs/#{run.id}/diagnose", params: { review_action: guard }, as: :json
    }.to have_enqueued_job(DiagnoseRunJob).with(run.id)
  end

  context "with unfinished branch output" do
    let(:job) { Factories.job_record(user: actor, state: "failed", branch_name: "work", pr_number: 12) }
    let!(:workflow) { job.workflows.create!(trigger_kind: "initial", state: "failed") }

    def submit(action)
      post "/api/v1/app/jobs/#{job.id}/workflows/#{workflow.id}/#{action}",
        params: { review_action: current.merge(account: actor.id) }, as: :json
    end

    it "offers the first uncommitted edits and rechecks the workspace before pushing" do
      Dir.mktmpdir do |dir|
        allow(WorkflowWorkspace).to receive(:path_for).and_call_original
        allow(WorkflowWorkspace).to receive(:path_for).with(workflow).and_return(Pathname(dir))
        GitRunner.new.run("init", chdir: dir)
        expect(read.pluck("key")).not_to include("push_commits")
        edit = Pathname(dir).join("unfinished.txt")
        edit.write("draft")
        expect(read.pluck("key")).to include("push_commits")
        expect { submit("push_commits") }.to have_enqueued_job(PushPendingCommitsJob).with(workflow.id)
        edit.delete
        submit("push_commits")
        expect(response).to have_http_status(:conflict)
      end
    end

    it "queues replacement of the reviewed remote branch only once" do
      workflow.set_artifact!("branch_divergence", { "branch" => "work", "remote_sha" => "remote", "local_sha" => "local" })
      expect { submit("force_push_branch") }.to have_enqueued_job(BranchDivergenceRecoveryJob).with(workflow.id, actor.id)
      submit("force_push_branch")
      expect(response).to have_http_status(:conflict)
    end

    it "records the decision to keep the remote output" do
      workflow.set_artifact!("branch_divergence", { "branch" => "work", "remote_sha" => "remote", "local_sha" => "local" })
      submit("discard_branch_output")
      expect(workflow.reload.artifact("branch_divergence_recovery")).to include("action" => "discarded")
    end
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
