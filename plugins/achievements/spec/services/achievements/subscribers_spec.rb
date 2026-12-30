require "rails_helper"
require_relative "../../support/unlock_writes"

RSpec.describe Achievements::Subscribers do
  include ActiveJob::TestHelper

  let(:event) do
    Syrus::DomainEvent.new(name: "job.created", payload: { job_id: 1, user_id: Factories.user.id, kind: "direct", origin: "operator" })
  end

  it "subscribes only to events the evaluators understand, all of which core declares" do
    expect(described_class.subscriptions.keys).to contain_exactly(*Achievements::EventAdapters.event_names)
    expect(described_class.subscriptions.keys).to all(satisfy { |name| Syrus::Events.known?(name) })
  end

  it "evaluates events while enabled" do
    PluginRecord.find_or_create_by!(name: "achievements").update!(enabled: true, disableable: true)

    expect { described_class.on_event(event) }.to change { Achievements::Unlock.where(definition_key: "honor.genesis", subject_id: 1).count }.by(1)
  end

  it "does nothing once the plugin is disabled" do
    PluginRecord.find_or_create_by!(name: "achievements").update!(enabled: false, disableable: true)

    expect { described_class.on_event(event) }.not_to change(Achievements::Unlock, :count)
  end

  it "is registered with core's event delivery only while the plugin is enabled" do
    PluginRecord.find_or_create_by!(name: "achievements").update!(enabled: true, disableable: true)
    expect(Syrus::Events.subscribers_for("job.closed").map { |provider, _| provider.to_s }).to include("Achievements::Subscribers")

    PluginRecord.find_by!(name: "achievements").update!(enabled: false)
    expect(Syrus::Events.subscribers_for("job.closed").map { |provider, _| provider.to_s }).not_to include("Achievements::Subscribers")
  end

  it "receives epic.upserted payload with the state and origin it needs from core" do
    PluginRecord.find_or_create_by!(name: "achievements").update!(enabled: true, disableable: true)
    epic = Factories.epic(origin: "operator")

    expect { epic.update!(title: "Updated epic") }.to have_enqueued_job(DomainEventJob).with(
      "epic.upserted", hash_including("epic_id" => epic.id, "state" => epic.state, "origin" => epic.origin), "Achievements::Subscribers"
    )
  end
end

RSpec.describe Achievements::Subscribers, "transient failures" do
  include ActiveJob::TestHelper

  let(:event) do
    Syrus::DomainEvent.new(name: "job.created", payload: { job_id: 1, user_id: Factories.user.id, kind: "direct", origin: "operator" })
  end

  include Achievements::UnlockWrites

  before { PluginRecord.find_or_create_by!(name: "achievements").update!(enabled: true, disableable: true) }

  it "schedules a retry instead of losing the event when persistence fails" do
    before_next_unlock_insert { raise ActiveRecord::StatementInvalid, "connection lost" }
    allow(Rails.logger).to receive(:error)

    expect { described_class.on_event(event) }
      .to have_enqueued_job(Achievements::EvaluationRetryJob).with("job.created", hash_including("job_id" => 1), String)
  end

  it "recovers the unlock when the retry job runs after the failure clears" do
    expect do
      perform_enqueued_jobs(only: Achievements::EvaluationRetryJob) do
        before_next_unlock_insert { raise ActiveRecord::StatementInvalid, "connection lost" }
        allow(Rails.logger).to receive(:error)
        described_class.on_event(event)
      end
    end.to change { Achievements::Unlock.where(definition_key: "honor.genesis", subject_id: 1).count }.by(1)
    expect(performed_jobs.pluck(:job)).to include(Achievements::EvaluationRetryJob)
  end

  it "retries through the real DomainEventJob delivery path" do
    before_next_unlock_insert { raise ActiveRecord::StatementInvalid, "connection lost" }
    allow(Rails.logger).to receive(:error)

    expect { DomainEventJob.perform_now("job.created", event.payload, "Achievements::Subscribers") }
      .to have_enqueued_job(Achievements::EvaluationRetryJob)
  end

  it "does not retry a disabled plugin's event" do
    PluginRecord.find_by!(name: "achievements").update!(enabled: false)

    expect { Achievements::EvaluationRetryJob.perform_now("job.created", event.payload, Time.current.iso8601) }
      .not_to change(Achievements::Unlock, :count)
  end
end
