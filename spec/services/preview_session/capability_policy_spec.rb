require "rails_helper"


RSpec.describe PreviewSession::Policy, "capability grants" do
  it "denies every device and external asset origin unless granted" do
    policy = described_class.for("interactive")

    expect(policy.permissions_policy).to include("camera=()", "microphone=()", "geolocation=()")
    expect(policy.iframe_allow).to eq("")
    expect(policy.content_security_policy).not_to include("https://")
  end

  it "allows exactly the granted features, on the header and the iframe attribute alike" do
    policy = described_class.for("interactive", devices: %w[ geolocation camera screen-wake-lock ])

    expect(policy.permissions_policy).to include("camera=*", "geolocation=*", "microphone=()", "screen-wake-lock=()")
    expect(policy.iframe_allow).to eq("camera *; geolocation *")
    expect(policy.iframe_sandbox).to eq("allow-scripts")
  end

  it "drops asset origins that could inject CSP directives" do
    policy = described_class.for("interactive", asset_origins: [ "https://ok.example.com", "https://a.com; script-src *", "*", "javascript:", "https://x.com 'unsafe-eval'" ])

    expect(policy.asset_origins).to eq([ "https://ok.example.com" ])
    expect(policy.content_security_policy).not_to include("script-src *")
  end

  it "never lets static previews be widened or ask for anything" do
    policy = described_class.for("static", devices: [ "camera" ], asset_origins: [ "https://cdn.example.com" ])

    expect(policy.brokers_capabilities?).to be(false)
    expect(policy.permissions_policy).to include("camera=()")
    expect(policy.content_security_policy).not_to include("cdn.example.com")
    expect(described_class.for("interactive").brokers_capabilities?).to be(true)
  end
end

RSpec.describe PreviewSession::Bootstrap do
  it "goes right after the head tag, or after the doctype, or first" do
    expect(described_class.inject("<html><head lang=en><title>x</title></head></html>")).to start_with("<html><head lang=en><script data-syrus-preview-bootstrap>")
    expect(described_class.inject("<!DOCTYPE html><p>hi</p>")).to start_with("<!DOCTYPE html><script data-syrus-preview-bootstrap>")
    expect(described_class.inject("<p>hi</p>")).to start_with("<script data-syrus-preview-bootstrap>")
  end

  it "cannot be closed early by its own source" do
    expect(described_class.script).not_to include("</")
  end

  it "only posts to its parent frame and holds no credentials of its own" do
    expect(described_class.script).to include("window.parent")
    expect(described_class.script).not_to match(/document\.cookie|localStorage|sessionStorage|Authorization/)
  end
end
