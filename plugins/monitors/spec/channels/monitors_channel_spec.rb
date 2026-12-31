require "rails_helper"
require_relative "../support/monitor_definitions"
require_relative "../support/monitor_runs"
require_relative "../support/monitor_ui"

RSpec.describe MonitorsChannel, :monitors, type: :channel do
  let_it_be(:admin) { Factories.user(admin: true) }
  let(:monitor) do
    create_monitor_with_version(name: "live", definition: definition(health_step("id" => "one"), health_step("id" => "two")))
  end

  before { enable_monitors_plugin }

  it "streams run progress to signed-in operators" do
    stub_connection current_user: admin

    subscribe

    expect(subscription).to be_confirmed
    expect(subscription).to have_stream_from(Monitors::RunBroadcaster::STREAM)
  end

  it "streams run progress to members" do
    stub_connection current_user: Factories.user(admin: false)

    subscribe

    expect(subscription).to be_confirmed
    expect(subscription).to have_stream_from(Monitors::RunBroadcaster::STREAM)
  end

  it "rejects subscriptions while the plugin is disabled" do
    stub_connection current_user: admin
    PluginRecord.find_by!(name: "monitors").update!(enabled: false)

    subscribe

    expect(subscription).to be_rejected
  end

  describe "live step progress" do
    it "broadcasts when a run is queued, starts, records a step result and ends" do
      expect { create_run(monitor) }
        .to have_broadcasted_to(Monitors::RunBroadcaster::STREAM).with(hash_including(type: "run", run: hash_including(state: "queued")))

      run = Monitors::Run.last
      api = Monitors::RunnerApi.new(run, worker_hostname: "worker-1")

      expect { api.start }
        .to have_broadcasted_to(Monitors::RunBroadcaster::STREAM)
        .with(hash_including(run: hash_including(state: "running", completed_steps: 0, current_step: hash_including(step_id: "one"))))

      expect { api.record_step_result(step_id: "one", outcome: "passed", fields: {}, duration_ms: 5, position: 0) }
        .to have_broadcasted_to(Monitors::RunBroadcaster::STREAM)
        .with(hash_including(run: hash_including(state: "running", completed_steps: 1, total_steps: 2, current_step: hash_including(step_id: "two"))))

      api.record_step_result(step_id: "two", outcome: "passed", fields: {}, duration_ms: 5, position: 1)
      expect { api.finish(outcome: "completed") }
        .to have_broadcasted_to(Monitors::RunBroadcaster::STREAM)
        .with(hash_including(run: hash_including(state: "passed", completed_steps: 2, current_step: nil)))
    end

    it "does not broadcast a dry run" do
      expect { Monitors::RunLauncher.new.dry_run(target: create_target(name: "dry"), definition: definition) }
        .not_to have_broadcasted_to(Monitors::RunBroadcaster::STREAM)
    end

    it "never lets a failing broadcast change the run" do
      allow(ActionCable.server).to receive(:broadcast).and_raise(RuntimeError, "cable down")

      expect { create_run(monitor) }.not_to raise_error
      expect(Monitors::Run.count).to eq(1)
    end
  end
end
