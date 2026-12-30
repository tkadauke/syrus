require "rails_helper"
require "tmpdir"

RSpec.describe ChatWorkspacePrepareJob do
  include ActiveJob::TestHelper

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user, owner: "acme", name: "widgets") }
  let(:chat_session) { ChatSession.create!(user: user) }

  before do
    @data_root = Dir.mktmpdir("syrus-chatws-prep")
    ENV["SYRUS_DATA_ROOT"] = @data_root
  end

  after do
    ENV.delete("SYRUS_DATA_ROOT")
    FileUtils.rm_rf(@data_root) if @data_root
  end

  def checkout_path
    ChatWorkspace.repo_path_for(chat_session, repository)
  end

  def make_checkout_path
    path = checkout_path
    FileUtils.mkdir_p(path.join(".git").to_s)
    path
  end

  def capture_commands(result)
    executed = []
    allow(ProcessRunner).to receive(:new) do |command:, **|
      runner = double("ProcessRunner")
      allow(runner).to receive(:run) do
        executed << command.last
        result
      end
      runner
    end
    executed
  end

  def success_result
    ProcessRunner::Result.new(
      exit_status: 0, timed_out: false, stopped: false, silent_timed_out: false,
      operator_killed: false, aliveness_failed: false, duration_s: 1.0,
      spawned_process_id: nil
    )
  end

  def failure_result
    ProcessRunner::Result.new(
      exit_status: 1, timed_out: false, stopped: false, silent_timed_out: false,
      operator_killed: false, aliveness_failed: false, duration_s: 1.0,
      spawned_process_id: nil
    )
  end

  it "runs on the chat queue" do
    expect(described_class.new.queue_name).to eq("chat")
  end

  it "shares the chat turn concurrency lock so cleanup waits for preparation to terminate" do
    expect(described_class.concurrency_key.call(chat_session.id, repository.id)).to eq("chat:#{chat_session.id}")
    expect(described_class.concurrency_group).to eq(ChatTurnJob::CONCURRENCY_GROUP)
  end

  it "does not inspect or mutate a soft-deleted chat workspace" do
    chat_session.soft_delete_by!(user)
    expect(RepoPrepPlan).not_to receive(:for)

    described_class.perform_now(chat_session.id, repository.id)

    expect(chat_session.reload.coding_checkout_prepare_status).to be_nil
  end

  it "no-ops when the checkout directory does not exist" do
    expect(RepoPrepPlan).not_to receive(:for)
    expect { described_class.perform_now(chat_session.id, repository.id) }.not_to raise_error
    expect(chat_session.reload.coding_checkout_prepare_status).to eq("failed")
    expect(chat_session.coding_checkout_prepare_failure).to include("checkout not found")
  end

  it "no-ops when the plan has no commands" do
    make_checkout_path
    plan = RepoPrepPlan::Result.new(commands: [], source: ".syrus.yml", note: "opted out")
    allow(RepoPrepPlan).to receive(:for).and_return(plan)

    expect(ProcessRunner).not_to receive(:new)
    expect { described_class.perform_now(chat_session.id, repository.id) }.not_to raise_error
    expect(chat_session.reload.coding_checkout_prepare_status).to eq("succeeded")
    expect(chat_session.coding_checkout_prepare_started_at).to be_present
    expect(chat_session.coding_checkout_prepare_finished_at).to be_present
  end

  it "marks checkout prepare failed when explicit prepare config is invalid" do
    make_checkout_path
    plan = RepoPrepPlan::Result.error(source: ".syrus.yml", message: "prepare: must be an array of strings (got String)")
    allow(RepoPrepPlan).to receive(:for).and_return(plan)

    expect(ProcessRunner).not_to receive(:new)
    expect(Rails.logger).to receive(:error).with(/invalid prepare configuration/)

    described_class.perform_now(chat_session.id, repository.id)

    expect(chat_session.reload.coding_checkout_prepare_status).to eq("failed")
    expect(chat_session.coding_checkout_prepare_failure).to include("invalid prepare configuration")
  end

  it "refreshes relay credentials after a successful prepare" do
    chat_session.update!(repository: repository)
    make_checkout_path
    plan = RepoPrepPlan::Result.new(commands: [], source: ".syrus.yml", note: "opted out")
    allow(RepoPrepPlan).to receive(:for).and_return(plan)

    expect(ChatWorkspace).to receive(:refresh_relay_credentials!).with(chat_session, repository)

    described_class.perform_now(chat_session.id, repository.id)
  end

  it "promotes a deferred goal continuation after successful prepare" do
    chat_session.update!(repository: repository, mode: "coding")
    ChatGoal.create!(
      chat_session: chat_session,
      user: user,
      repository: repository,
      prompt: "Keep implementing",
      mode_snapshot: { "mode" => "coding", "repository_id" => repository.id }
    )
    make_checkout_path
    plan = RepoPrepPlan::Result.new(commands: [], source: ".syrus.yml", note: "opted out")
    allow(RepoPrepPlan).to receive(:for).and_return(plan)
    chat_session.chat_queued_messages.create!(
      content: {
        "text" => "Goal continuation started.",
        "internal_prompt" => "Continue with private goal context.",
        "source" => "goal_continuation",
        "goal_continuation" => true
      }
    )

    expect {
      described_class.perform_now(chat_session.id, repository.id)
    }.to have_enqueued_job(ChatTurnJob).with(chat_session.id, kind_of(Integer))

    expect(chat_session.reload.coding_checkout_prepare_status).to eq("succeeded")
    expect(ChatMessage.where(chat_session: chat_session).last).to have_attributes(role: "system")
  end

  it "records a readiness notice without waking the agent when prepare fails before a goal continuation" do
    chat_session.update!(repository: repository, mode: "coding")
    ChatGoal.create!(
      chat_session: chat_session,
      user: user,
      repository: repository,
      prompt: "Keep implementing",
      mode_snapshot: { "mode" => "coding", "repository_id" => repository.id }
    )
    make_checkout_path
    plan = RepoPrepPlan::Result.new(commands: [ "npm ci" ], source: ".syrus.yml", note: nil)
    allow(RepoPrepPlan).to receive(:for).and_return(plan)
    runner_double = double("ProcessRunner", run: failure_result)
    allow(ProcessRunner).to receive(:new).and_return(runner_double)
    allow(Rails.logger).to receive(:error)
    queued = chat_session.chat_queued_messages.create!(
      content: {
        "text" => "Goal continuation started.",
        "internal_prompt" => "Continue with private goal context.",
        "source" => "goal_continuation",
        "goal_continuation" => true
      }
    )

    expect {
      described_class.perform_now(chat_session.id, repository.id)
    }.not_to have_enqueued_job(ChatTurnJob)

    expect(queued.reload.delivered_at).to be_nil
    expect(chat_session.reload.coding_checkout_prepare_status).to eq("failed")
    message = ChatMessage.where(chat_session: chat_session).last
    expect(message.content).to include(
      "source" => "coding_checkout_readiness",
      "prepare_status" => "failed"
    )
  end

  it "runs each prep command with a scrubbed env, bash wrapper, and 10-minute timeout" do
    path = make_checkout_path
    plan = RepoPrepPlan::Result.new(commands: [ "bundle install" ], source: ".syrus.yml", note: nil)
    allow(RepoPrepPlan).to receive(:for).and_return(plan)

    runner_double = double("ProcessRunner", run: success_result)
    expect(ProcessRunner).to receive(:new).with(
      hash_including(
        command: [ "bash", "-c", "bundle install" ],
        mounts: ProcessRunner.mounts(path),
        timeout: described_class::PER_COMMAND_TIMEOUT,
        kind: "chat_prepare",
        chat_session: chat_session
      )
    ).and_return(runner_double)

    described_class.perform_now(chat_session.id, repository.id)
    expect(chat_session.reload.coding_checkout_prepare_status).to eq("succeeded")
  end

  it "does not finish preparation or recreate relay state when deleted during a running command" do
    chat_session.update!(repository: repository)
    path = make_checkout_path
    plan = RepoPrepPlan::Result.new(commands: [ "bundle install" ], source: ".syrus.yml", note: nil)
    allow(RepoPrepPlan).to receive(:for).and_return(plan)
    runner_double = double("ProcessRunner")
    allow(runner_double).to receive(:run) do
      chat_session.soft_delete_by!(user)
      success_result
    end
    allow(ProcessRunner).to receive(:new).and_return(runner_double)
    expect(ChatWorkspace).not_to receive(:refresh_relay_credentials!)
    expect(ChatQueuedMessagePromoter).not_to receive(:deliver_one_if_idle!)

    described_class.perform_now(chat_session.id, repository.id)

    expect(chat_session.reload).to be_deleted
    expect(chat_session).to have_attributes(
      coding_checkout_prepare_status: "running",
      coding_relay_address: nil,
      coding_relay_token: nil
    )
    expect(path).to exist
  end

  it "forwards :step_environment plugin-contributed env keys into the prepare subprocess" do
    path = make_checkout_path
    plan = RepoPrepPlan::Result.new(commands: [ "bundle install" ], source: ".syrus.yml", note: nil)
    allow(RepoPrepPlan).to receive(:for).and_return(plan)
    ENV["SYRUS_TEST_STEP_ENV_KEY"] = "chat-prep-value"

    fake_provider = Class.new do
      def self.forwarded_env_keys = %w[SYRUS_TEST_STEP_ENV_KEY]

      def self.extra_env(scope:, workspace_path:)
        { "SYRUS_TEST_STEP_ENV_SCOPE" => scope.cache_key }
      end
    end
    allow(Syrus::PluginRegistry).to receive(:providers_for).and_call_original
    allow(Syrus::PluginRegistry).to receive(:providers_for).with(:step_environment).and_return([ fake_provider ])

    captured_env = nil
    runner_double = double("ProcessRunner", run: success_result)
    allow(ProcessRunner).to receive(:new) do |**kwargs|
      captured_env = kwargs[:env]
      runner_double
    end

    described_class.perform_now(chat_session.id, repository.id)

    expect(captured_env["SYRUS_TEST_STEP_ENV_KEY"]).to eq("chat-prep-value")
    expect(captured_env["SYRUS_TEST_STEP_ENV_SCOPE"]).to eq("chat:#{chat_session.id}")
  ensure
    ENV.delete("SYRUS_TEST_STEP_ENV_KEY")
  end

  it "runs all commands when each succeeds" do
    make_checkout_path
    plan = RepoPrepPlan::Result.new(commands: [ "bundle install", "npm ci" ], source: ".syrus.yml", note: nil)
    allow(RepoPrepPlan).to receive(:for).and_return(plan)

    executed = capture_commands(success_result)

    described_class.perform_now(chat_session.id, repository.id)

    expect(executed).to eq(plan.commands)
  end

  context "with a guessed (auto-detected) plan" do
    before do
      make_checkout_path
      plan = RepoPrepPlan::Result.new(
        commands: [ "npm ci" ],
        source: "auto-detect (package-lock.json)",
        note: nil
      )
      allow(RepoPrepPlan).to receive(:for).and_return(plan)
    end

    it "logs a warning on failure and does not raise" do
      runner_double = double("ProcessRunner", run: failure_result)
      allow(ProcessRunner).to receive(:new).and_return(runner_double)

      expect(Rails.logger).to receive(:warn).with(/guessed setup command failed/)
      expect { described_class.perform_now(chat_session.id, repository.id) }.not_to raise_error
      expect(chat_session.reload.coding_checkout_prepare_status).to eq("failed")
      expect(chat_session.coding_checkout_prepare_failure).to include("guessed setup command failed")
    end

    it "stops running further commands after the first guessed failure" do
      two_cmd_plan = RepoPrepPlan::Result.new(
        commands: [ "npm ci", "npm test" ],
        source: "auto-detect (package-lock.json)",
        note: nil
      )
      allow(RepoPrepPlan).to receive(:for).and_return(two_cmd_plan)

      executed = capture_commands(failure_result)

      allow(Rails.logger).to receive(:warn)
      described_class.perform_now(chat_session.id, repository.id)

      expect(executed).to eq([ two_cmd_plan.commands.first ])
    end
  end

  context "with an explicit .syrus.yml plan" do
    before do
      make_checkout_path
      plan = RepoPrepPlan::Result.new(
        commands: [ "bundle install" ],
        source: ".syrus.yml",
        note: nil
      )
      allow(RepoPrepPlan).to receive(:for).and_return(plan)
    end

    it "logs an error on failure and does not raise" do
      runner_double = double("ProcessRunner", run: failure_result)
      allow(ProcessRunner).to receive(:new).and_return(runner_double)

      expect(Rails.logger).to receive(:error).with(/explicit .syrus.yml command failed/)
      expect { described_class.perform_now(chat_session.id, repository.id) }.not_to raise_error
      expect(chat_session.reload.coding_checkout_prepare_status).to eq("failed")
      expect(chat_session.coding_checkout_prepare_failure).to include("explicit .syrus.yml command failed")
    end

    it "stops running further commands after an explicit failure" do
      two_cmd_plan = RepoPrepPlan::Result.new(
        commands: [ "bundle install", "npm ci" ],
        source: ".syrus.yml",
        note: nil
      )
      allow(RepoPrepPlan).to receive(:for).and_return(two_cmd_plan)

      executed = capture_commands(failure_result)

      allow(Rails.logger).to receive(:error)
      described_class.perform_now(chat_session.id, repository.id)

      expect(executed).to eq([ two_cmd_plan.commands.first ])
    end
  end
end
