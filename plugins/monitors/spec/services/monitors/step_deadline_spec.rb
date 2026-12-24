require "rails_helper"

RSpec.describe "Monitors step type deadlines", :monitors do
  it "reports the longest deadline a step config names, with defaults filled in" do
    expect(Monitors::StepTypes.fetch("http").deadline_ms("method" => "GET", "path" => "/")).to eq(30_000)
    expect(Monitors::StepTypes.fetch("http").deadline_ms("method" => "GET", "path" => "/", "timeout_ms" => 800)).to eq(800)
    expect(Monitors::StepTypes.fetch("poll").deadline_ms("step" => {}, "deadline_ms" => 90_000)).to eq(90_000)
  end

  it "bounds a wait by its duration" do
    expect(Monitors::StepTypes.fetch("wait").deadline_ms("duration_ms" => 2_500)).to eq(2_500)
  end
end
