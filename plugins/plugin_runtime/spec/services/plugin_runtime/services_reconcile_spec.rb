require "rails_helper"

RSpec.describe PluginRuntime::Services do
  let(:manager) { "http://plugin-runtime:8080" }
  let(:driver) { PluginRuntime::ManagedDriver.new(client: PluginRuntime::Client.new(url: manager, token: "test")) }

  it "never calls the destructive driver with a partial desired view" do
    wanted = PluginRuntime::DesiredServices::Entry.new(name: "mirror", plugin: "mirror", provider: Class.new)
    allow(PluginRuntime::DesiredServices).to receive(:all).and_return([ wanted ])
    allow(PluginRuntime::DesiredPrivilegedServices).to receive(:all)
      .and_raise(PluginRuntime::DesiredServiceCollection::IncompleteDesiredSet, "definition failed")

    expect { described_class.reconcile!(driver:) }
      .to raise_error(PluginRuntime::DesiredServiceCollection::IncompleteDesiredSet)
    expect(WebMock).not_to have_requested(:any, %r{#{manager}/})
  end

  it "never calls the destructive driver when loading the registry or database fails" do
    allow(PluginRuntime::DesiredServices).to receive(:all).and_raise(ActiveRecord::StatementInvalid, "database unavailable")

    expect { described_class.reconcile!(driver:) }.to raise_error(ActiveRecord::StatementInvalid)
    expect(WebMock).not_to have_requested(:any, %r{#{manager}/})
  end
end
