require "rails_helper"

RSpec.describe Coworkers::BranchLifecycle do
  before { ActiveJob::Base.queue_adapter.enqueued_jobs.clear }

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

  let(:owner) { Factories.user }
  let(:coworker) do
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
    allow(SolidQueue::Job.connection).to receive(:table_exists?).with(:solid_queue_jobs).and_return(false)
    expect(SolidQueue::Job).not_to receive(:where)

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
    allow(SolidQueue::Job.connection).to receive(:table_exists?).with(:solid_queue_jobs).and_return(false)
    expect(SolidQueue::Job).not_to receive(:where)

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

  it "archives chats, retires the handle, and keeps the archived workspace branch" do
    chat = ChatSession.create!(user: owner, title: "Maya")
    link = Coworkers::Chat.create!(coworker:, chat_session: chat, role: "main")

    expect(lifecycle.archive!).to eq("coworkers/archived/maya-2026-10-29")
    expect(remote.branches).to contain_exactly("coworkers/archived/maya-2026-10-29")
    expect(chat.chat_participants.find_by!(user_id: owner.id).hidden_at).to be_present
    expect(link.reload).to have_attributes(coworker_id: nil, archived_coworker_name: "Maya", archived_coworker_handle: "maya")
    expect(Handle.find_by!(handle: "maya")).to be_reserved
    expect {
      Coworkers::Coworker.create!(owner_user: owner, name: "Maya II", handle: "maya", workspace_repo: coworker.workspace_repo)
    }.to raise_error(ActiveRecord::RecordInvalid)
  end

  it "does not mutate the archived workspace when deletion is repeated with a stale record" do
    chat = ChatSession.create!(user: owner, title: "Maya")
    Coworkers::Chat.create!(coworker:, chat_session: chat, role: "main")
    archived = lifecycle.archive!

    expect { lifecycle.archive! }.to raise_error(ActiveRecord::RecordNotFound)
    expect(remote.branches).to contain_exactly(archived)
  end

  it "reports every active chat blocker without changing identity or refs" do
    active = ChatSession.create!(user: owner, title: "Active", turn_in_flight: true)
    queued = ChatSession.create!(user: owner, title: "Queued")
    Coworkers::Chat.create!(coworker:, chat_session: active, role: "main")
    Coworkers::Chat.create!(coworker:, chat_session: queued, role: "side")
    queued.chat_queued_messages.create!(content: { "text" => "Later" })

    expect { lifecycle.archive! }.to raise_error(Coworkers::OperationLock::Busy) do |error|
      expect(error.blockers).to include(
        include(kind: "chat_turn", id: active.id),
        include(kind: "queued_message", id: queued.id)
      )
    end
    expect(coworker.reload).to be_persisted
    expect(Handle.find_by!(owner: coworker).handle).to eq("maya")
    expect(remote.branches).to contain_exactly("coworkers/maya")
  end

  it "blocks while a coworker message delivery is queued" do
    sender = Coworkers::Coworker.create!(owner_user: owner, name: "Ada", handle: "ada-delivery", workspace_repo: coworker.workspace_repo)
    Coworkers::MessageDeliveryJob.perform_later(sender.id, coworker.id, "Hello", { "origin_turn_id" => 1, "hop_count" => 1 })

    expect { lifecycle.archive! }.to raise_error(Coworkers::OperationLock::Busy) do |error|
      expect(error.blockers).to include(include(kind: "pending_delivery"))
    end
  end

  it "blocks while a coworker background step is queued before it has a Run" do
    repository = Factories.repository(user: owner)
    coworker.update!(workspace_repo: repository.remote_url)
    job = Job.create!(user: owner, repository:, kind: "coworker_task", priority: "low", origin: "coworkers",
      origin_id: coworker.id.to_s, issue_title: "Queued work", issue_body: "Wait")
    workflow = Coworkers::Workflow.instantiate(job:)
    step = workflow.steps.find_by!(kind: "coworker_run")

    expect(step.runs).to be_empty
    expect { lifecycle.archive! }.to raise_error(Coworkers::OperationLock::Busy) do |error|
      expect(error.blockers).to include(include(kind: "background_run", id: step.id, path: "/workflows/#{workflow.id}"))
    end
  end


  it "restores the home ref and coworker when archive commit fails after deletion" do
    chat = ChatSession.create!(user: owner, title: "Maya")
    link = Coworkers::Chat.create!(coworker:, chat_session: chat, role: "main")
    remote.fail_on = :after_delete

    expect { lifecycle.archive! }.to raise_error("transaction commit failed")
    expect(remote.branches).to contain_exactly("coworkers/maya")
    expect(Coworkers::Coworker.find(coworker.id).handle).to eq("maya")
    expect(Handle.find_by!(owner: coworker).handle).to eq("maya")
    expect(chat.chat_participants.find_by!(user_id: owner.id).hidden_at).to be_nil
    expect(link.reload).to have_attributes(coworker_id: coworker.id, archived_coworker_handle: nil)
  end
end
