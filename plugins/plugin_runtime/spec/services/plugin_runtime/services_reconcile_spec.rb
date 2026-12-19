require "rails_helper"

RSpec.describe PluginRuntime::Services do
  it "never calls the destructive driver with a partial desired view" do
    wanted = instance_double(PluginRuntime::DesiredServiceCollection::Entry)
    driver = instance_double(PluginRuntime::ManagedDriver)
    allow(PluginRuntime::DesiredServices).to receive(:all).and_return([ wanted ])
    allow(PluginRuntime::DesiredPrivilegedServices).to receive(:all)
      .and_raise(PluginRuntime::DesiredServiceCollection::IncompleteDesiredSet, "definition failed")

    expect(driver).not_to receive(:reconcile)

    expect { described_class.reconcile!(driver:) }
      .to raise_error(PluginRuntime::DesiredServiceCollection::IncompleteDesiredSet, /definition failed/)
  end

  it "never calls the destructive driver when loading the registry or database fails" do
    driver = instance_double(PluginRuntime::ManagedDriver)
    allow(PluginRuntime::DesiredServices).to receive(:all).and_raise(ActiveRecord::StatementInvalid, "database unavailable")

    expect(driver).not_to receive(:reconcile)

    expect { described_class.reconcile!(driver:) }.to raise_error(ActiveRecord::StatementInvalid, /database unavailable/)
  end
end
