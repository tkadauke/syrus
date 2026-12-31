module MonitorDeploys
  def record_deploy(target, from: "rev-1", to: "rev-2", at: 1.hour.ago, source: "detected")
    tracker = Monitors::DeployTracker.new
    tracker.call(target, from, source: "detected", now: at - 1.second) if from
    result = tracker.call(target, to, source: source, now: at)
    expect(result).to be_ok
    expect(result.value.event).to be_present
    result.value.event
  end
end
