require "rails_helper"

RSpec.describe App::JobRollupBroadcasts, :app_events do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:job) { Factories.job(repository: repository, user: user) }

  before do
    job
    allow(AppEvents).to receive(:broadcast)
    allow_any_instance_of(Job).to receive(:deliver_app_chat_job_status_updates)
  end

  it "sends the rollup at once outside a coalescing block" do
    described_class.job_updated(job, changed: [ "run.updated" ])

    expect(AppEvents).to have_received(:broadcast)
      .with(hash_including(type: "job.updated", id: job.id, changed: [ "run.updated" ])).once
  end

  it "sends one rollup per Job, with every change, and one chat status, when the block ends" do
    chat = ChatSession.create!(user: user)
    ChatAttachment.create!(chat_session: chat, attachable: job)
    events = []
    allow(AppEvents).to receive(:broadcast) { |**event| events << event }

    described_class.coalescing do
      described_class.job_updated(job, changed: [ "workflow.created", "state" ])
      described_class.chat_status(job)
      described_class.job_updated(job, changed: [ "run.updated", "state" ])
      described_class.chat_status(job)

      expect(events).to be_empty
    end

    expect(events.select { |event| event[:type] == "job.updated" })
      .to contain_exactly(hash_including(id: job.id, changed: [ "workflow.created", "state", "run.updated" ]))
    expect(events.select { |event| event.dig(:payload, :action) == "job_status_changed" })
      .to contain_exactly(hash_including(type: "chat.updated", id: chat.id, payload: hash_including(job_id: job.id)))
  end

  it "sends each Job's status to every chat it belongs to, once per Job" do
    sibling = Factories.job(repository: repository, user: user)
    chat = ChatSession.create!(user: user)
    other_chat = ChatSession.create!(user: user)
    ChatAttachment.create!(chat_session: chat, attachable: job)
    ChatAttachment.create!(chat_session: chat, attachable: sibling)
    job.update!(linked_chat: other_chat)
    events = []
    allow(AppEvents).to receive(:broadcast) { |**event| events << event }

    described_class.coalescing do
      described_class.chat_status(job)
      described_class.chat_status(sibling)
    end

    statuses = events.select { |event| event.dig(:payload, :action) == "job_status_changed" }
    expect(statuses.map { |event| [ event[:id], event.dig(:payload, :job_id) ] })
      .to contain_exactly([ chat.id, job.id ], [ chat.id, sibling.id ], [ other_chat.id, job.id ])
    expect(statuses).to all(include(user: user, type: "chat.updated"))
  end

  it "records and sends no rollup while app events are silenced" do
    status_deliveries = 0
    allow_any_instance_of(Job).to receive(:deliver_app_chat_job_status_updates) { status_deliveries += 1 }
    AppEvents.silenced = true

    described_class.job_updated(job, changed: [ "run.updated" ])
    described_class.coalescing do
      described_class.job_updated(job, changed: [ "workflow.created" ])
      described_class.chat_status(job)
    end

    expect(AppEvents).not_to have_received(:broadcast).with(hash_including(type: "job.updated", id: job.id))
    expect(status_deliveries).to eq(0)
  end

  it "still sends the recorded rollups when the block raises" do
    error = ArgumentError.new("boom")
    expect {
      described_class.coalescing do
        described_class.job_updated(job, changed: [ "state" ])
        raise error
      end
    }.to raise_error(ArgumentError) { |raised| expect(raised).to equal(error) }

    expect(AppEvents).to have_received(:broadcast).with(hash_including(type: "job.updated", id: job.id)).once
  end

  it "flushes only at the outermost block" do
    described_class.coalescing do
      described_class.coalescing { described_class.job_updated(job, changed: [ "state" ]) }

      expect(AppEvents).not_to have_received(:broadcast).with(hash_including(type: "job.updated", id: job.id))
    end

    expect(AppEvents).to have_received(:broadcast).with(hash_including(type: "job.updated", id: job.id)).once
  end
end
