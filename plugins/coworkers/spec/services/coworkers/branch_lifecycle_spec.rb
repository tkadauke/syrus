require "rails_helper"

RSpec.describe Coworkers::BranchLifecycle do
  before { ActiveJob::Base.queue_adapter.enqueued_jobs.clear }

  # A plain stand-in: mocking the real model would load its (possibly missing)
  # table, so the guard is checked against a fake that raises if queried.
  def stub_solid_queue_without_tables
    connection = Class.new { def table_exists?(*) = false }.new
    stub_const("SolidQueue::Job", Class.new do
      define_singleton_method(:connection) { connection }
      def self.where(*) = raise("SolidQueue::Job queried without tables")
    end)
  end

  class BranchLifecycleRemoteFake
    attr_reader :branches
    attr_accessor :fail_on

    def initialize(branches)
      @branches = branches.to_set
    end

    def branch_exists?(branch) = branches.include?(branch)

    def copy!(source:, destination:, guard:)
      guard.allow!(source)
      guard.allow!(destination)
      raise "copy failed" if fail_on == :copy
      raise ArgumentError, "destination branch already exists" if branch_exists?(destination)
      branches.add(destination)
    end

    def guarded_delete!(branch, guard:)
      guard.allow!(branch)
      raise "delete failed" if fail_on == :delete
      branches.delete(branch)
      if fail_on == :after_delete
        self.fail_on = nil
        raise "transaction commit failed"
      end
    end
  end

  let_it_be(:owner) { Factories.user }
  let_it_be(:coworker) do
    Coworkers::Coworker.create!(owner_user: owner, name: "Maya", handle: "maya", workspace_repo: "https://github.com/acme/homes.git")
  end
  let(:remote) { BranchLifecycleRemoteFake.new([ "coworkers/maya" ]) }
  subject(:lifecycle) { described_class.new(coworker, remote:, date: Date.new(2026, 10, 29)) }

  it "moves the home branch and handle together" do
    lifecycle.rename!(handle: "maya-renamed")

    expect(remote.branches).to contain_exactly("coworkers/maya-renamed")
    expect(coworker.reload.handle).to eq("maya-renamed")
    expect(Handle.find_by!(owner: coworker).handle).to eq("maya-renamed")
  end

  it "ignores the production queue when its tables are not loaded" do
    stub_solid_queue_without_tables

    lifecycle.rename!(handle: "maya-renamed")

    expect(remote.branches).to contain_exactly("coworkers/maya-renamed")
  end

  it "keeps the old branch and handle when copying fails" do
    remote.fail_on = :copy
    expect { lifecycle.rename!(handle: "maya-renamed") }.to raise_error("copy failed")
    expect(remote.branches).to contain_exactly("coworkers/maya")
    expect(coworker.reload.handle).to eq("maya")
  end

  it "does not query Solid Queue when its tables are unavailable" do
    stub_solid_queue_without_tables

    lifecycle.rename!(handle: "maya-renamed")

    expect(remote.branches).to contain_exactly("coworkers/maya-renamed")
  end

  it "rolls the database and new ref back when deleting the old ref fails" do
    remote.fail_on = :delete
    expect { lifecycle.rename!(handle: "maya-renamed") }.to raise_error("delete failed")
    remote.fail_on = nil
    expect(coworker.reload.handle).to eq("maya")
    expect(Handle.find_by!(owner: coworker).handle).to eq("maya")
  end

  it "removes the new ref and keeps the old identity when the database step fails" do
    allow(HandleRegistry).to receive(:rename!).and_raise(ActiveRecord::RecordInvalid.new(Handle.new))

    expect { lifecycle.rename!(handle: "maya-renamed") }.to raise_error(ActiveRecord::RecordInvalid)
    expect(remote.branches).to contain_exactly("coworkers/maya")
    expect(coworker.reload.handle).to eq("maya")
    expect(Handle.find_by!(owner: coworker).handle).to eq("maya")
  end

  it "restores the old ref when the transaction fails after deleting it" do
    remote.fail_on = :after_delete

    expect { lifecycle.rename!(handle: "maya-renamed") }.to raise_error("transaction commit failed")
    expect(remote.branches).to contain_exactly("coworkers/maya")
    expect(coworker.reload.handle).to eq("maya")
    expect(Handle.find_by!(owner: coworker).handle).to eq("maya")
  end

  it "refuses a rename while a turn is in flight" do
    chat = ChatSession.create!(user: owner, title: "Maya", turn_in_flight: true)
    Coworkers::Chat.create!(coworker:, chat_session: chat, role: "main")

    expect { lifecycle.rename!(handle: "maya-renamed") }.to raise_error(Coworkers::OperationLock::Busy)
    expect(remote.branches).to contain_exactly("coworkers/maya")
  end

  it "does not rename a branch when deletion commits before the operation lock is acquired" do
    allow(Coworkers::OperationLock).to receive(:with).with(coworker) do |_coworker, &block|
      coworker.destroy!
      block.call
    end

    expect { lifecycle.rename!(handle: "maya-renamed") }.to raise_error(ActiveRecord::RecordNotFound)

    expect(remote.branches).to contain_exactly("coworkers/maya")
    expect(Handle.find_by!(handle: "maya")).to be_reserved
    expect(Handle.find_by(handle: "maya-renamed")).to be_nil
  end

  it "archives without destroying identity or moving the workspace branch" do
    chat = ChatSession.create!(user: owner, title: "Maya")
    link = Coworkers::Chat.create!(coworker:, chat_session: chat, role: "main")

    expect(lifecycle.archive!).to eq(coworker)
    expect(remote.branches).to contain_exactly("coworkers/maya")
    expect(coworker.reload).to have_attributes(state: "archived", handle: "maya")
    expect(chat.chat_participants.find_by!(user_id: owner.id).hidden_at).to be_present
    expect(link.reload).to have_attributes(coworker_id: coworker.id)
    expect(Handle.find_by!(handle: "maya").owner).to eq(coworker)
    expect {
      Coworkers::Coworker.create!(owner_user: owner, name: "Maya II", handle: "maya", workspace_repo: coworker.workspace_repo)
    }.to raise_error(ActiveRecord::RecordInvalid)
  end

  it "is idempotent and restores to paused without starting work" do
    chat = ChatSession.create!(user: owner, title: "Maya")
    Coworkers::Chat.create!(coworker:, chat_session: chat, role: "main")
    lifecycle.archive!
    expect(lifecycle.archive!).to eq(coworker)
    expect(lifecycle.restore!).to eq(coworker)
    expect(lifecycle.restore!).to eq(coworker)
    expect(coworker.reload.state).to eq("paused")
    expect(chat.chat_participants.find_by!(user_id: owner.id).hidden_at).to be_nil
    expect(remote.branches).to contain_exactly("coworkers/maya")
  end

  it "restores the same main conversation and keeps schedules and archived side chats paused" do
    chat = ChatSession.create!(user: owner)
    message = chat.messages.create!(role: "user", content: { "text" => "Remember this" })
    link = Coworkers::Chat.create!(coworker:, chat_session: chat, role: "main")
    side = ChatSession.create!(user: owner)
    Coworkers::Chat.create!(coworker:, chat_session: side, role: "side")
    task = ScheduledTasks::Task.create!(user: owner, repository: Factories.repository(user: owner), coworker_id: coworker.id,
      system_key: "journaling", name: "Journaling", kind: "cron", schedule_input: "30 0 * * *",
      schedule_timezone: "UTC", after_run: "quiet", pr_pileup_policy: "skip", auto_approve_mode: "never", state: "scheduled")
    chat.soft_delete_by!(owner)
    side.soft_delete_by!(owner)
    lifecycle.archive!
    lifecycle.restore!

    expect(coworker.reload.state).to eq("paused")
    expect(task.reload.state).to eq("auto_paused")
    expect(link.reload.chat_session).to eq(chat)
    expect(chat.reload).not_to be_deleted
    expect(chat.messages).to include(message)
    expect(chat.chat_participants.find_by!(user: owner).hidden_at).to be_nil
    expect(side.reload).to be_deleted
  end

  it "rejects stale side chat writes when archive wins between reading the parent and mutating" do
    side = ChatSession.create!(user: owner)
    Coworkers::Chat.create!(coworker:, chat_session: side, role: "side")
    side.soft_delete_by!(owner)
    pending = ChatSession.preload(coworker_chat: :coworker).find(side.id)
    expect(pending.independently_archivable?).to be(true)

    lifecycle.archive!
    pending.with_parent_archive_lock(visibility_only: false) { pending.restore_from_archive! }
    participant = pending.chat_participants.find_by!(user: owner)
    pending.with_parent_archive_lock(visibility_only: true) { participant.update!(hidden_at: nil) }
    expect(side.reload).to be_deleted
    expect(participant.reload.hidden_at).to be_present
  end

  it "repairs only deleted main chats of active or paused coworkers, once" do
    chats = %w[active paused archived].map do |state|
      person = Coworkers::Coworker.create!(owner_user: owner, name: state, handle: "test-#{state}", state:, workspace_repo: coworker.workspace_repo)
      chat = ChatSession.create!(user: owner, hidden_at: Time.current)
      Coworkers::Chat.create!(coworker: person, chat_session: chat, role: "main")
      chat.soft_delete_by!(owner)
      chat
    end
    side = ChatSession.create!(user: owner)
    Coworkers::Chat.create!(coworker:, chat_session: side, role: "side")
    side.soft_delete_by!(owner)
    2.times { Coworkers::BranchLifecycle.repair_main_chats! }
    chats.first(2).each do |chat|
      expect(chat.reload).not_to be_deleted
      expect(chat.chat_participants.find_by!(user: owner).hidden_at).to be_nil
    end
    expect(chats.last.reload).to be_deleted
    expect(side.reload).to be_deleted
  end

  it "preserves queued chat content while archived and after restoration to paused" do
    chat = ChatSession.create!(user: owner, title: "Maya")
    Coworkers::Chat.create!(coworker:, chat_session: chat, role: "main")
    queued = chat.chat_queued_messages.create!(content: { "text" => "Inspect this later" })
    allow(Syrus::Plugin::ChatIntegration).to receive(:contributions).and_call_original
    allow(Syrus::Plugin::ChatIntegration).to receive(:contributions)
      .with(:queue_promotion_gates).and_return([ Coworkers::QueuePromotionGate ])

    lifecycle.archive!
    expect(ChatQueuedMessagePromoter.deliver_one_if_idle!(chat)).to be(false)
    expect(queued.reload.delivered_at).to be_nil
    expect(chat.messages).to be_empty

    lifecycle.restore!
    expect(ChatQueuedMessagePromoter.deliver_one_if_idle!(chat)).to be(false)
    expect(queued.reload.delivered_at).to be_nil
    expect(chat.messages).to be_empty
  end

  it "preserves queued content for a legacy archived coworker identity" do
    chat = ChatSession.create!(user: owner, title: "Maya")
    link = Coworkers::Chat.create!(coworker:, chat_session: chat, role: "main")
    link.update_columns(
      coworker_id: nil,
      archived_coworker_name: coworker.name,
      archived_coworker_handle: coworker.handle,
      archived_coworker_accent_hex: coworker.accent_hex,
      archived_coworker_avatar_key: coworker.avatar_key
    )
    queued = chat.chat_queued_messages.create!(content: { "text" => "Keep this history" })
    allow(Syrus::Plugin::ChatIntegration).to receive(:contributions).and_call_original
    allow(Syrus::Plugin::ChatIntegration).to receive(:contributions)
      .with(:queue_promotion_gates).and_return([ Coworkers::QueuePromotionGate ])

    expect(ChatQueuedMessagePromoter.deliver_one_if_idle!(chat)).to be(false)
    expect(queued.reload.delivered_at).to be_nil
    expect(chat.messages).to be_empty
    expect(link.reload).to be_archived_identity
  end

  it "reports every active chat blocker without changing identity or refs" do
    active = ChatSession.create!(user: owner, title: "Active", turn_in_flight: true)
    queued = ChatSession.create!(user: owner, title: "Queued")
    Coworkers::Chat.create!(coworker:, chat_session: active, role: "main")
    Coworkers::Chat.create!(coworker:, chat_session: queued, role: "side")
    queued.chat_queued_messages.create!(content: { "text" => "Later" })

    expect { lifecycle.archive! }.to raise_error(Coworkers::OperationLock::Busy) do |error|
      expect(error.blockers).to include(
        include(kind: "chat_turn", id: active.id)
      )
    end
    expect(coworker.reload).to be_persisted
    expect(Handle.find_by!(owner: coworker).handle).to eq("maya")
    expect(remote.branches).to contain_exactly("coworkers/maya")
  end

  it "does not block while a coworker message delivery is queued" do
    sender = Coworkers::Coworker.create!(owner_user: owner, name: "Ada", handle: "ada-delivery", workspace_repo: coworker.workspace_repo)
    Coworkers::MessageDeliveryJob.perform_later(sender.id, coworker.id, "Hello", { "origin_turn_id" => 1, "hop_count" => 1 })

    expect { lifecycle.archive! }.to change { coworker.reload.state }.from("active").to("archived")
  end

  it "cancels a queued coworker background step before it has a Run" do
    repository = Factories.repository(user: owner)
    coworker.update!(workspace_repo: repository.remote_url)
    job = Job.create!(user: owner, repository:, kind: "coworker_task", priority: "low", origin: "coworkers",
      origin_id: coworker.id.to_s, issue_title: "Queued work", issue_body: "Wait")
    workflow = Coworkers::Workflow.instantiate(job:)
    step = workflow.steps.find_by!(kind: "coworker_run")

    expect(step.runs).to be_empty
    lifecycle.archive!
    expect(step.reload.state).to eq("cancelled")
  end
end
