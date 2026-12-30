require "rails_helper"

RSpec.describe DataRootDiskUsageRefreshJob, type: :job do
  it "refreshes the shared data-root disk usage snapshot" do
    cache = ActiveSupport::Cache::MemoryStore.new
    allow(Rails).to receive(:cache).and_return(cache)
    output = "Filesystem 1024-blocks Used Available Capacity Mounted on\n/dev/test 10000 8000 2000 80% /data\n"
    capture = double("df output", success?: true, stdout: output)
    allow_any_instance_of(ProcessRunner).to receive(:capture).and_return(capture)

    described_class.perform_now

    expect(DataRootDiskUsage.current).to have_attributes(
      path: WorkflowWorkspace.data_root.to_s, used_percent: 80, available_bytes: 2000.kilobytes
    )
  end
end
