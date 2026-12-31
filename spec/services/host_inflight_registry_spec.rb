require "rails_helper"

RSpec.describe HostInflightRegistry do
  subject(:registry) { described_class.new("syrus-registry-spec") }

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:job) { Factories.job_record(user: user, repository: repository, state: "queued") }
  let(:workflow) { Workflows::Initial.instantiate(job: job, agent_provider: "codex") }

  def queued_run
    workflow.first_step.runs.create!(job: job, trigger_kind: workflow.trigger_kind, agent_provider: workflow.agent_provider)
  end

  before { registry.reset! }
  after { registry.reset! }

  it "shares entries with another instance of the same name, as a second worker process would" do
    run = queued_run
    registry.record!(run.id, 3)

    expect(described_class.new("syrus-registry-spec").live_entries).to eq(run.id => 3)
  end

  it "drops entries whose Run is terminal" do
    run = queued_run
    registry.record!(run.id, 3)
    run.update_columns(state: "succeeded")

    expect(registry.live_entries).to be_empty
  end

  it "drops entries whose recording process is gone" do
    run = queued_run
    dead_pid = Process.spawn("true")
    Process.wait(dead_pid)
    File.write(registry.path, JSON.generate(run.id.to_s => { "value" => 3, "pid" => dead_pid }))

    expect(registry.live_entries).to be_empty
    expect(JSON.parse(File.read(registry.path))).to be_empty
  end

  it "is reentrant within a thread" do
    expect(registry.with_lock { registry.with_lock { :inner } }).to eq(:inner)
  end

  it "excludes another process while held" do
    reader, writer = IO.pipe
    registry.with_lock do
      pid = fork do
        reader.close
        File.open(registry.lock_path, File::RDWR) do |file|
          writer.write(file.flock(File::LOCK_EX | File::LOCK_NB) ? "acquired" : "blocked")
        end
        exit!(0)
      end
      writer.close
      Process.wait(pid)
    end

    expect(reader.read).to eq("blocked")
  end
end
