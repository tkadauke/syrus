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

  it "releases the MySQL barrier when provider mutation raises" do
    connection = instance_double(ActiveRecord::ConnectionAdapters::AbstractAdapter, adapter_name: "Mysql2")
    allow(connection).to receive(:quote).and_return("'syrus:runtime:lock'")
    expect(connection).to receive(:select_value).with(/GET_LOCK/).ordered.and_return(1)
    expect(connection).to receive(:select_value).with(/RELEASE_LOCK/).ordered.and_return(1)
    allow(ActiveRecord::Base).to receive(:connection).and_return(connection)

    expect { described_class.call(runtime_session) { raise "provider failed" } }.to raise_error("provider failed")
  end
end
