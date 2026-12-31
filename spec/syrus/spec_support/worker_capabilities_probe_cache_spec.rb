require "rails_helper"

# spec/support/worker_capabilities_detection_cache.rb keeps each capability
# probe's capture for the process. It must save the subprocesses without
# taking detection away from the specs that stub it.
RSpec.describe WorkerCapabilitiesProbeCache do
  let(:command) { [ "true" ] }

  def probe = WorkerCapabilities.send(:capability_probe, command)

  it "answers a probe asked again after a detection reset from the first capture" do
    first = probe
    WorkerCapabilities.reset_detection_cache!

    expect(probe).to equal(first)
    expect(first).to be_success
  end

  it "probes again when PATH changes" do
    first = probe
    path = ENV.fetch("PATH")
    begin
      ENV["PATH"] = "#{path}:/nonexistent-probe-cache-dir"
      expect(probe).not_to equal(first)
    ensure
      ENV["PATH"] = path
    end
  end

  it "probes through a spec's ProcessRunner stub" do
    probe
    allow(ProcessRunner).to receive(:new).and_call_original

    expect(probe).not_to equal(probe)
    expect(ProcessRunner).to have_received(:new).twice
  end

  it "lets a stub of capability_probe decide what detection sees" do
    allow(WorkerCapabilities).to receive(:capability_probe).and_return(double(success?: false, stdout: "", stderr: "", result: nil))

    expect(WorkerCapabilities.send(:command_available?, command)).to be(false)
  end
end
