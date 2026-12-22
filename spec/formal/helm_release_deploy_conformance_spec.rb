# frozen_string_literal: true

require_relative "../deploy/deploy_helper"
require_relative "../support/concurrent_writer_helper"
require "stringio"

RSpec.describe "HelmRelease deploy formal conformance", :ci_only do
  def release
    { "metadata" => { "annotations" => {} }, "spec" => { "suspend" => false } }
  end

  def tag_map(tag)
    {
      "metadata" => { "annotations" => {} },
      "data" => { "values.yaml" => "image:\n  tag: #{tag}\n" }
    }
  end

  it "fences an older restore and resume after a later deploy claims the release" do
    fake = DeploySpec::FakeKubectl.new(
      namespace: "syrus-production",
      resources: {
        "helmrelease syrus" => release,
        "configmap syrus-image-tag" => tag_map("previous")
      }
    )
    reporter = Deploy::Reporter.new(out: StringIO.new, err: StringIO.new)
    first_controls = Deploy::ControlStack.new(reporter: reporter)
    second_controls = Deploy::ControlStack.new(reporter: reporter)
    first = Deploy::HelmRelease.new(DeploySpec.context(
      kubectl: fake, controls: first_controls, reporter: reporter, sha: "first"
    ))
    second = Deploy::HelmRelease.new(DeploySpec.context(
      kubectl: fake, controls: second_controls, reporter: reporter, sha: "second"
    ))

    run_concurrent_writers([
      lambda do |barrier|
        first.suspend!(ttl: 600)
        first.pin_image_tag!
        barrier.wait(:first_pinned)
        barrier.wait(:second_pinned)
        first_controls.unwind
      end,
      lambda do |barrier|
        barrier.wait(:first_pinned)
        second.suspend!(ttl: 600)
        second.pin_image_tag!
        barrier.wait(:second_pinned)
      end
    ], checkout_connections: false)

    claimed = fake.get_json("helmrelease", "syrus")
    expect(claimed.dig("spec", "suspend")).to be(true)
    expect(second.current_tag).to eq("second")

    second_controls.unwind
    ended = fake.get_json("helmrelease", "syrus")
    expect(ended.dig("spec", "suspend")).to be(false)
    expect(second.current_tag).to eq("previous")
  end
end
