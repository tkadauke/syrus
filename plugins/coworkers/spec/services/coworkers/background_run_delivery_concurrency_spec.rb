require "rails_helper"

RSpec.describe "Coworker one-off background delivery concurrency", :ci_only do
  self.use_transactional_tests = false

  before do
    PluginRecord.find_or_create_by!(name: "coworkers").update!(enabled: true, disableable: true)
    @owner = Factories.user
    @repository = Factories.repository(user: @owner)
    @coworker = Coworkers::Coworker.create!(owner_user: @owner, name: "Maya", handle: "maya-delivery-race",
      workspace_repo: @repository.remote_url)
    @chat = ChatSession.create!(user: @owner, repository: @repository, title: "Maya side")
    Coworkers::Chat.create!(coworker: @coworker, chat_session: @chat, role: "side")
    @job = Job.create!(user: @owner, repository: @repository, kind: "coworker_task", priority: "low",
      origin: "coworkers", origin_id: @coworker.id.to_s, issue_title: "One off", issue_body: "Do it")
    @workflow = Coworkers::Workflow.instantiate(job: @job, artifacts: {
      Coworkers::BackgroundRunDestination::ARTIFACT => @chat.id,
      "coworker_one_off_after_run" => "wake"
    })
    @source_run = Run.create!(job: @job, user: @owner,
      step: @workflow.steps.find_by!(kind: "coworker_run"), trigger_kind: "coworker_run", agent_provider: "codex")
    @source_run.update_columns(state: "succeeded", agent_summary: "Finished.", finished_at: Time.current)
  end

  after do
    @repository&.destroy!
    @chat&.destroy! if @chat&.persisted?
    @coworker&.destroy! if @coworker&.persisted?
    Handle.where(handle: "maya-delivery-race").delete_all
    complete_memory_offboarding!(@owner) if @owner&.persisted?
    ActiveRecord::Base.connection_handler.clear_all_connections!
  end

  it "finalizes once and posts one result card when callbacks arrive concurrently" do
    lifecycle = instance_double(Coworkers::ChatWorkspaceLifecycle, finalize_background!: :merged)
    allow(Coworkers::ChatWorkspaceLifecycle).to receive(:new).and_return(lifecycle)
    allow(Syrus::Host::ChatDelivery).to receive(:deliver_next_if_idle!)

    concurrently do
      workflow = Workflow.find(@workflow.id)
      post_run = Run.new(job: Job.find(@job.id), user: @owner,
        step: workflow.steps.find_by!(kind: "post_to_chat"), trigger_kind: "coworker_run")
      Coworkers::PostToChat.new(post_run).call
    end

    expect(@chat.messages.where(role: "assistant").count).to eq(1)
    expect(@workflow.reload.artifact(Coworkers::PostToChat::MESSAGE_ARTIFACT)).to eq(@chat.messages.sole.id)
    expect(lifecycle).to have_received(:finalize_background!).once
  end

  it "queues and dispatches exactly one wake when callbacks arrive concurrently" do
    allow(Syrus::Host::ChatDelivery).to receive(:deliver_next_if_idle!)

    concurrently do
      Coworkers::PostToChat.enqueue_one_off_wake!(
        chat: ChatSession.find(@chat.id), source_run: Run.find(@source_run.id), summary: "Finished.", duration: 2.0
      )
    end

    expect(@chat.chat_queued_messages.count).to eq(1)
    expect(@chat.chat_queued_messages.sole.content).to include("background_run_id" => @source_run.id)
    expect(Syrus::Host::ChatDelivery).to have_received(:deliver_next_if_idle!).once
  end

  it "allows a later callback to retry when the finalization claimant fails" do
    attempts = 0
    lifecycle = instance_double(Coworkers::ChatWorkspaceLifecycle)
    allow(lifecycle).to receive(:finalize_background!) do
      attempts += 1
      raise "finalization interrupted" if attempts == 1

      :merged
    end
    allow(Coworkers::ChatWorkspaceLifecycle).to receive(:new).and_return(lifecycle)
    allow(Syrus::Host::ChatDelivery).to receive(:deliver_next_if_idle!)
    post_run = Run.new(job: @job, user: @owner,
      step: @workflow.steps.find_by!(kind: "post_to_chat"), trigger_kind: "coworker_run")

    expect { Coworkers::PostToChat.new(post_run).call }.to raise_error("finalization interrupted")
    expect(@workflow.reload.artifact(Coworkers::PostToChat::MERGE_ARTIFACT)).to be_nil

    expect { Coworkers::PostToChat.new(post_run).call }.to change(@chat.messages, :count).by(1)
    expect(@workflow.reload.artifact(Coworkers::PostToChat::MERGE_ARTIFACT)).to eq("merged")
    expect(lifecycle).to have_received(:finalize_background!).twice
  end

  def concurrently(&block)
    ready = Queue.new
    start = Queue.new
    errors = Queue.new
    threads = 2.times.map do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection do
          ready << true
          start.pop
          block.call
        rescue StandardError => error
          errors << error
        end
      end
    end
    threads.size.times { ready.pop }
    threads.size.times { start << true }
    threads.each(&:join)
    raise errors.pop unless errors.empty?
  end
end
