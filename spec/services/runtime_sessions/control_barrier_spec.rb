require "rails_helper"

RSpec.describe RuntimeSessions::ControlBarrier do
  let(:runtime_session) { instance_double(RuntimeSession, id: 42) }

  it "holds and releases a MySQL named lock around provider mutation" do
    connection = instance_double(ActiveRecord::ConnectionAdapters::AbstractAdapter, adapter_name: "Mysql2")
    allow(connection).to receive(:quote).and_return("'syrus:runtime:lock'")
    expect(connection).to receive(:select_value).with(/GET_LOCK/).ordered.and_return(1)
    expect(connection).to receive(:select_value).with(/RELEASE_LOCK/).ordered.and_return(1)
    allow(ActiveRecord::Base).to receive(:connection).and_return(connection)

    called = false
    described_class.call(runtime_session) { called = true }

    expect(called).to be true
  end

  it "does not run provider mutation when the MySQL barrier cannot be acquired" do
    connection = instance_double(ActiveRecord::ConnectionAdapters::AbstractAdapter, adapter_name: "Mysql2")
    allow(connection).to receive(:quote).and_return("'syrus:runtime:lock'")
    expect(connection).to receive(:select_value).with(/GET_LOCK/).and_return(0)
    expect(connection).not_to receive(:select_value).with(/RELEASE_LOCK/)
    allow(ActiveRecord::Base).to receive(:connection).and_return(connection)

    expect { |mutation| described_class.call(runtime_session, &mutation) }
      .to raise_error(described_class::Unavailable, /control barrier is busy/)
  end

  it "bounds local lock acquisition when the barrier is busy" do
    connection = instance_double(ActiveRecord::ConnectionAdapters::AbstractAdapter, adapter_name: "SQLite")
    file = instance_double(File)
    allow(ActiveRecord::Base).to receive(:connection).and_return(connection)
    allow(FileUtils).to receive(:mkdir_p)
    allow(File).to receive(:open).and_yield(file)
    allow(file).to receive(:flock).with(File::LOCK_EX | File::LOCK_NB).and_return(false)
    allow(file).to receive(:flock).with(File::LOCK_UN)
    # Stub this barrier's clock, not Process.clock_gettime: a process-wide
    # stub let another thread take the first value, which pushed the deadline
    # past every later reading. The loop then never ended, and the per-example
    # timeout -- which reads the same clock -- never fired, hanging a CI shard.
    barrier = described_class.new(runtime_session)
    allow(barrier).to receive(:monotonic_now).and_return(0, 2)

    expect { barrier.call { raise "must not run" } }
      .to raise_error(described_class::Unavailable, /control barrier is busy/)
  end

  it "gives up on time while other code reads the monotonic clock between attempts" do
    connection = instance_double(ActiveRecord::ConnectionAdapters::AbstractAdapter, adapter_name: "SQLite")
    file = instance_double(File)
    allow(ActiveRecord::Base).to receive(:connection).and_return(connection)
    allow(FileUtils).to receive(:mkdir_p)
    allow(File).to receive(:open).and_yield(file)
    allow(file).to receive(:flock).with(File::LOCK_EX | File::LOCK_NB) do
      Process.clock_gettime(Process::CLOCK_MONOTONIC) # another reader, as a watchdog thread would be
      false
    end
    allow(file).to receive(:flock).with(File::LOCK_UN)
    barrier = described_class.new(runtime_session)
    allow(barrier).to receive(:monotonic_now).and_return(0, 0.5, 2)

    expect { barrier.call { raise "must not run" } }
      .to raise_error(described_class::Unavailable, /control barrier is busy/)
  end

  # Parallel test workers each have their own SQLite database, with ids
  # starting at 1. The lock file was keyed by session id alone, so a worker
  # holding session 1's barrier made another worker's session 1 "busy".
  it "keys the local barrier by database as well as session id" do
    connection = instance_double(ActiveRecord::ConnectionAdapters::AbstractAdapter, adapter_name: "SQLite")
    allow(ActiveRecord::Base).to receive(:connection).and_return(connection)
    databases = %w[storage/test1.sqlite3 storage/test2.sqlite3]
    configs = databases.map { |database| instance_double(ActiveRecord::DatabaseConfigurations::HashConfig, database:) }
    allow(ActiveRecord::Base).to receive(:connection_db_config).and_return(configs.first)

    inner = nil
    described_class.call(runtime_session) do
      allow(ActiveRecord::Base).to receive(:connection_db_config).and_return(configs.second)
      inner = Thread.new { described_class.call(runtime_session) { :ran } }.value
    end

    expect(inner).to eq(:ran)
  end

  it "keeps the local barrier exclusive within one database" do
    connection = instance_double(ActiveRecord::ConnectionAdapters::AbstractAdapter, adapter_name: "SQLite")
    allow(ActiveRecord::Base).to receive(:connection).and_return(connection)

    expect {
      described_class.call(runtime_session) do
        Thread.new { described_class.call(runtime_session) { raise "must not run" } }.value
      end
    }.to raise_error(described_class::Unavailable, /control barrier is busy/)
  end

  it "releases the MySQL barrier when provider mutation raises" do
    connection = instance_double(ActiveRecord::ConnectionAdapters::AbstractAdapter, adapter_name: "Mysql2")
    allow(connection).to receive(:quote).and_return("'syrus:runtime:lock'")
    expect(connection).to receive(:select_value).with(/GET_LOCK/).ordered.and_return(1)
    expect(connection).to receive(:select_value).with(/RELEASE_LOCK/).ordered.and_return(1)
    allow(ActiveRecord::Base).to receive(:connection).and_return(connection)

    expect { described_class.call(runtime_session) { raise "provider failed" } }.to raise_error("provider failed")
  end
end
