require "rails_helper"

RSpec.describe Coworkers::RunJobTool do
  let_it_be(:owner) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: owner) }
  let_it_be(:coworker) do
    Coworkers::Coworker.create!(owner_user: owner, name: "Maya", handle: "maya-one-off", workspace_repo: repository.remote_url)
  end
  let_it_be(:main_chat) { ChatSession.create!(user: owner, repository:, title: "Maya") }
  let_it_be(:side_chat) { ChatSession.create!(user: owner, repository:, title: "Launch") }

  before do
    PluginRecord.find_or_create_by!(name: "coworkers").update!(enabled: true, disableable: true)
    Coworkers::Chat.create!(coworker:, chat_session: main_chat, role: "main")
    Coworkers::Chat.create!(coworker:, chat_session: side_chat, role: "side")
  end

  def payload(response) = JSON.parse(response.content.first.fetch(:text))

  it "launches one Job and Workflow from a side chat without schedule state" do
    response = nil
    task_count = ScheduledTasks::Task.count
    expect do
      response = described_class.call(prompt: "Prepare the launch brief", label: "Launch brief", server_context: { chat_session: side_chat })
    end.to change(Job, :count).by(1).and change(Workflow, :count).by(1)
    expect(ScheduledTasks::Task.count).to eq(task_count)

    job = Job.order(:id).last
    workflow = job.workflows.order(:id).last
    expect(payload(response)).to include(
      "job_id" => job.id, "job_slug" => job.slug, "workflow_id" => workflow.id,
      "workflow_slug" => workflow.slug, "chat_session_id" => side_chat.id, "chat_slug" => "CHAT-#{side_chat.id}"
    )
    expect(workflow.artifact(Coworkers::BackgroundRunDestination::ARTIFACT)).to eq(side_chat.id)
    expect(workflow.runs.sole.prompt).to eq("Prepare the launch brief")
  end

  it "refuses to launch when the coworker lock cannot be acquired" do
    allow(Coworkers::OperationLock).to receive(:with).and_call_original
    allow(Coworkers::OperationLock).to receive(:with).with(coworker, hash_including(wait: 30))
      .and_raise(Coworkers::OperationLock::Busy)
    expect {
      expect(described_class.call(prompt: "Launch", server_context: { chat_session: side_chat })).to be_error
    }.not_to change(Job, :count)
  end

  it "rejects mention, deleted, cross-owner, empty, and oversized destinations or prompts" do
    other = Factories.user
    forged = ChatSession.create!(user: other, title: "Forged")
    expect(described_class.call(prompt: "No", server_context: { chat_session: forged })).to be_error

    mention = ChatSession.create!(user: owner, repository:, title: "Mention")
    Coworkers::Chat.create!(coworker:, chat_session: mention, role: "mention", source_chat_session: main_chat)
    expect(described_class.call(prompt: "No", server_context: { chat_session: mention })).to be_error

    side_chat.soft_delete_by!(owner)
    expect(described_class.call(prompt: "No", server_context: { chat_session: side_chat })).to be_error
    expect(described_class.call(prompt: " ", server_context: { chat_session: main_chat })).to be_error
    expect(described_class.call(prompt: "ü" * (described_class::MAX_PROMPT_LENGTH + 1), server_context: { chat_session: main_chat })).to be_error
    expect(Job.where(kind: "coworker_task")).to be_empty
  end

  it "delivers one result only to the recorded side chat and never falls back" do
    job = Job.create!(user: owner, repository:, kind: "coworker_task", priority: "low", origin: "coworkers",
      origin_id: coworker.id.to_s, issue_title: "One off", issue_body: "Do it")
    workflow = Coworkers::Workflow.instantiate(job:, artifacts: { Coworkers::BackgroundRunDestination::ARTIFACT => side_chat.id })
    source_run = Run.create!(job:, user: owner, step: workflow.steps.find_by!(kind: "coworker_run"),
      trigger_kind: "coworker_run", agent_provider: "codex")
    source_run.update_columns(state: "succeeded", agent_summary: "Finished.", finished_at: Time.current)
    post_run = Run.new(job:, user: owner, step: workflow.steps.find_by!(kind: "post_to_chat"), trigger_kind: "coworker_run")
    allow(Coworkers::ChatWorkspaceLifecycle).to receive(:new).and_call_original
    allow(Coworkers::ChatWorkspaceLifecycle).to receive(:new).with(side_chat)
      .and_return(Coworkers::ChatWorkspaceLifecycle.new(side_chat, remote_url: repository.remote_url))

    2.times { Coworkers::PostToChat.new(post_run).call }
    expect(side_chat.messages.where(role: "assistant").count).to eq(1)
    expect(main_chat.messages).to be_empty

    side_chat.soft_delete_by!(owner)
    workflow.set_artifact!(Coworkers::PostToChat::MESSAGE_ARTIFACT, nil)
    expect { Coworkers::PostToChat.new(post_run).call }.to raise_error(Coworkers::BackgroundRunDestination::Invalid) do |error|
      expect(workflow.reload.artifact("coworker_delivery_error")).to eq(error.message)
    end
    expect(main_chat.messages).to be_empty
  end

  it "queues at most one wake in the recorded side chat" do
    job = Job.create!(user: owner, repository:, kind: "coworker_task", priority: "low", origin: "coworkers",
      origin_id: coworker.id.to_s, issue_title: "One off", issue_body: "Do it")
    workflow = Coworkers::Workflow.instantiate(job:, artifacts: {
      Coworkers::BackgroundRunDestination::ARTIFACT => side_chat.id,
      "coworker_one_off_after_run" => "wake"
    })
    source_run = Run.create!(job:, user: owner, step: workflow.steps.find_by!(kind: "coworker_run"),
      trigger_kind: "coworker_run", agent_provider: "codex")
    source_run.update_columns(state: "succeeded", agent_summary: "Finished.", finished_at: Time.current)
    post_run = Run.new(job:, user: owner, step: workflow.steps.find_by!(kind: "post_to_chat"), trigger_kind: "coworker_run")
    allow(Coworkers::ChatWorkspaceLifecycle).to receive(:new).and_call_original
    allow(Coworkers::ChatWorkspaceLifecycle).to receive(:new).with(side_chat)
      .and_return(Coworkers::ChatWorkspaceLifecycle.new(side_chat, remote_url: repository.remote_url))
    allow(Syrus::Host::ChatDelivery).to receive(:deliver_next_if_idle!)

    2.times { Coworkers::PostToChat.new(post_run).call }

    expect(side_chat.chat_queued_messages.count).to eq(1)
    expect(side_chat.chat_queued_messages.sole.content).to include("background_run_id" => source_run.id)
    expect(main_chat.chat_queued_messages).to be_empty
    expect(Syrus::Host::ChatDelivery).to have_received(:deliver_next_if_idle!).with(side_chat).once
  end

  it "posts a one-off failure to the recorded chat before an agent Run exists" do
    job = Job.create!(user: owner, repository:, kind: "coworker_task", priority: "low", origin: "coworkers",
      origin_id: coworker.id.to_s, issue_title: "One off", issue_body: "Do it")
    workflow = Coworkers::Workflow.instantiate(job:, artifacts: {
      Coworkers::BackgroundRunDestination::ARTIFACT => side_chat.id
    })

    Coworkers::Workflow.after_fail(workflow)

    card = side_chat.messages.where(role: "assistant").sole.content.fetch("background_run")
    expect(card).to include("state" => "failed", "run_id" => nil, "summary" => "Background task failed.")
    expect(main_chat.messages).to be_empty
  end
end
