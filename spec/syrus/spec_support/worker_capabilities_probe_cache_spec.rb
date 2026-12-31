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

  it "shows a spec's ProcessRunner stub every probe, answering one it hands on from the capture" do
    first = probe
    allow(ProcessRunner).to receive(:new).and_call_original

    expect(probe).to equal(first)
    expect(probe).to equal(first)
    expect(ProcessRunner).to have_received(:new).twice
  end

  it "gives a probe the answer of a ProcessRunner stub that answers it" do
    probe
    stubbed = double(success?: false, stdout: "", stderr: "", result: double(timed_out?: false))
    allow(ProcessRunner).to receive(:new).and_return(instance_double(ProcessRunner, capture: stubbed))

    expect(probe).to equal(stubbed)
  end

  it "runs the command a ProcessRunner stub swaps in, not the probe it replaced" do
    expect(probe).to be_success
    allow(ProcessRunner).to receive(:new).and_wrap_original do |original, **kwargs|
      original.call(**kwargs, command: [ "false" ])
    end

    expect(probe).not_to be_success
  end

  it "lets a stub of ProcessRunner#capture decide what a probe sees" do
    probe
    stubbed = double(success?: false, stdout: "", stderr: "", result: double(timed_out?: false))
    allow_any_instance_of(ProcessRunner).to receive(:capture).and_return(stubbed)

    expect(probe).to equal(stubbed)
  end

  it "lets a stub of capability_probe decide what detection sees" do
    allow(WorkerCapabilities).to receive(:capability_probe).and_return(double(success?: false, stdout: "", stderr: "", result: nil))

    expect(WorkerCapabilities.send(:command_available?, command)).to be(false)
  end
end
