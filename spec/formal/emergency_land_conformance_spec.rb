require "rails_helper"
require "ostruct"

# The fixture exhausts the model's equality/guard/API booleans and each
# post-merge failure site. The Lean theorem is not bounded by this matrix: it
# quantifies over arbitrary SHA values and arbitrary finite event schedules.
RSpec.describe "EmergencyLand model conformance" do
  cases = FormalConformance.cases("emergency_land")

  let_it_be(:bootstrap_admin) { Factories.user(admin: true) }
  let_it_be(:owner) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: owner, owner: "acme", name: "widgets", default_branch: "main") }
  let_it_be(:chat) { ChatSession.create!(user: owner, repository: repository, mode: "coding") }

  before do
    allow(ChatTurnJob).to receive(:perform_later)
    allow(EmergencyLand::Permission).to receive(:granted?).and_return(true)
  end

  it "covers every modeled protocol input" do
    expect_input_coverage(cases, flags: %w[captured_matches current_matches direct github_merged ready],
      post_merge_event: [ nil, *%w[merge_lock_cleanup_failure audit_failure confirmation_failure reporting_failure] ])
  end

  it "puts the checkout's full head SHA in the real pending action payload" do
    allow(Feature).to receive(:emergency_land_enabled?).and_return(true)
    allow(ChatWorkspace).to receive(:coding_checkout_snapshot).with(chat, repository)
      .and_return(current_branch: "incident-fix", full_head_sha: "a" * 40)
    server = MCP::Server.new(name: "formal-conformance", tools: [ Mcp::Tools::EmergencyLandTool ],
      server_context: { chat_session: chat })

    raw = server.handle_json({ jsonrpc: "2.0", id: 1, method: "tools/call",
      params: { name: "emergency_land", arguments: { title: "Restore", description: "Incident fix" } } }.to_json)
    response = JSON.parse(raw)
    result = JSON.parse(response.dig("result", "content", 0, "text"))
    action = ChatPendingAction.find(result.fetch("pending_action_id"))

    expect(action.payload.fetch("head_sha")).to eq("a" * 40)
    expect(cases.map { |example| example.fetch("pending_sha") }.uniq).to eq([ 1 ])
  end

  it "matches the real lander's head fence and merge result for every fixture partition" do
    partitions = cases.uniq { |example| example.values_at("current_matches", "ready", "github_merged", "post_merge_event") }

    partitions.each do |example|
      job = Factories.job_record(user: owner, repository: repository, state: "implemented",
        branch_name: "syrus/formal-#{SecureRandom.hex(4)}", pr_number: 9)
      client = instance_double(GithubClient)
      allow(Feature).to receive(:emergency_land_enabled?).and_return(example.fetch("ready"))
      allow(job).to receive(:dependencies_satisfied?).and_return(true)
      lander = EmergencyLand::Lander.new(job: job, user: owner, expected_sha: "confirmed", client: client,
        mergeability_poll_interval: 0, mergeability_wait_ceiling: 0)
      allow(lander).to receive(:runtime_retirable?).and_return(true)
      allow(lander).to receive(:ambiguous_branch?).and_return(false)
      allow(lander).to receive(:commits_ahead_of_default_branch?).and_return(true)
      allow(lander).to receive(:open_pull_request!).and_return(9)
      current_sha = example.fetch("current_matches") ? "confirmed" : "moved"
      pull_request = OpenStruct.new(mergeable: true, head: OpenStruct.new(sha: current_sha))
      allow(lander).to receive(:validated_pull_request).and_return(pull_request)
      allow(lander).to receive(:pull_request_matches_job?).and_return(true)
      allow(lander).to receive(:wait_for_mergeability).and_return(pull_request)
      allow(lander).to receive(:retire_zero_run_handoffs!)
      if example["post_merge_event"] == "merge_lock_cleanup_failure"
        unit = instance_double(WorkUnit, reload: nil, terminal?: false)
        allow(unit).to receive(:reload).and_return(unit)
        if example.fetch("github_merged")
          allow(unit).to receive(:mark_terminal!).and_raise(ActiveRecord::StatementInvalid, "cleanup unavailable")
        else
          allow(unit).to receive(:mark_terminal!)
        end
        allow(lander).to receive(:launch_merge_lock_unit!).and_return(unit)
        allow(lander).to receive(:acquire_merge_lock).and_return(true)
      else
        allow(lander).to receive(:with_merge_lock).and_yield
      end
      allow(client).to receive(:merge_pull_request).and_return(
        OpenStruct.new(merged: example.fetch("github_merged"), sha: "landed")
      )
      if example["post_merge_event"] == "audit_failure"
        allow(job).to receive(:update!).and_raise(ActiveRecord::StatementInvalid, "audit unavailable")
      end

      begin
        result = lander.land
        merged = result.success?
      rescue EmergencyLand::Lander::MergeCompletedError
        merged = true
      end

      expected_attempt = example.fetch("merge_attempted")
      expect(client).to have_received(:merge_pull_request).exactly(expected_attempt ? 1 : 0).times
      if expected_attempt
        expect(client).to have_received(:merge_pull_request)
          .with(repository.slug, 9, hash_including(sha: "confirmed"))
      end
      expect(merged).to eq(example.fetch("merged"))
    end
  end

  it "matches confirmation-job finality for the modeled failure partitions" do
    allow(Feature).to receive(:emergency_land_enabled?).and_return(true)
    allow_any_instance_of(EmergencyLandConfirmJob).to receive(:post_message!)

    mismatched = direct_action("a" * 40)
    allow(CodingHandoffCapture).to receive(:capture!).and_return(
      "handoff_branch" => "syrus/formal-mismatch", "head_sha" => ("a" * 40) + "b"
    )
    allow(EmergencyLand::Lander).to receive(:land)
    EmergencyLandConfirmJob.perform_now(mismatched.id)
    expect(EmergencyLand::Lander).not_to have_received(:land)
    expect(Job.order(:id).last).to be_failed
    expect(mismatched.reload).to have_attributes(state: "cancelled", execution_status: "moot")

    merged = direct_action("c" * 40)
    allow(CodingHandoffCapture).to receive(:capture!).and_return(
      "handoff_branch" => "syrus/formal-merged", "head_sha" => "c" * 40
    )
    allow(EmergencyLand::Lander).to receive(:land)
      .and_raise(EmergencyLand::Lander::MergeCompletedError, "merged; audit unavailable")
    EmergencyLandConfirmJob.perform_now(merged.id)
    expect(Job.order(:id).last).not_to be_failed
    expect(merged.reload).to be_confirmed

    expect(cases.select { |example| example.fetch("merged") }.all? { |example| !example.fetch("job_failed") }).to be(true)
  end

  def direct_action(head_sha)
    action = chat.pending_actions.create!(action: "emergency_land", requested_by: "agent", payload: {
      "repository_id" => repository.id, "branch_name" => "incident-fix", "head_sha" => head_sha,
      "title" => "Restore", "description" => "Incident fix"
    })
    action.start_confirmation!(user: owner, status: "queued", step: "Waiting")
    action
  end
end
