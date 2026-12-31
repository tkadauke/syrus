# frozen_string_literal: true

require_relative "../deploy/deploy_helper"
require_relative "../support/concurrent_writer_helper"
require "stringio"

RSpec.describe "Flux deploy formal conformance", :ci_only do
  it "fences a crashed deploy's watchdog and unwind after a later claim" do
    resource = {
      "kind" => "Kustomization",
      "metadata" => { "name" => "apps" },
      "spec" => {
        "suspend" => false,
        "images" => [ { "name" => "registry.example/app", "newTag" => "previous" } ]
      },
      "status" => { "liveRevision" => "previous" }
    }
    fake = DeploySpec::FakeKubectl.new(
      namespace: "flux-system", resources: { "kustomization apps" => resource }
    )
    reporter = Deploy::Reporter.new(out: StringIO.new, err: StringIO.new)
    first_controls = Deploy::ControlStack.new(reporter: reporter)
    second_controls = Deploy::ControlStack.new(reporter: reporter)
    first_context = DeploySpec.context(
      kubectl: fake, flux_kubectl: fake, controls: first_controls,
      reporter: reporter, sha: "first"
    )
    second_context = DeploySpec.context(
      kubectl: fake, flux_kubectl: fake, controls: second_controls,
      reporter: reporter, sha: "second"
    )
    first = Deploy::Flux.new(first_context)
    second = Deploy::Flux.new(second_context)
    registries = [ "registry.example/app" ]
    stale_watchdog_patch = nil

    run_concurrent_writers([
      lambda do |barrier|
        first.suspend!
        first.pin_desired_images!(registries)
        stale_watchdog_patch = first.send(:watchdog_patch)
        barrier.wait(:first_claimed)

        # The rollout converged, but the process crashed before accepting that
        # revision. The watchdog must restore its captured accepted checkpoint,
        # not the now-live revision.
        fake.patch(
          "kustomization", "apps",
          patch: { "status" => { "liveRevision" => "first" } }
        )
        fake.patch("kustomization", "apps", patch: stale_watchdog_patch, type: "json")
        after_watchdog = fake.get_json("kustomization", "apps")
        expect(after_watchdog.dig("status", "liveRevision")).to eq("first")
        expect(after_watchdog.dig("spec", "images", 0, "newTag")).to eq("previous")
        expect { first.accept_desired_images! }
          .to raise_error(RuntimeError)
        expect(fake.get_json("kustomization", "apps")).to eq(after_watchdog)
        barrier.wait(:first_watchdog_finished)
        barrier.wait(:second_claimed)

        expect(fake.patch("kustomization", "apps", patch: stale_watchdog_patch, type: "json"))
          .not_to be_success
        first_controls.unwind
      end,
      lambda do |barrier|
        barrier.wait(:first_claimed)
        barrier.wait(:first_watchdog_finished)
        second.suspend!
        second.pin_desired_images!(registries)
        barrier.wait(:second_claimed)
      end
    ], checkout_connections: false, timeout: 60, barrier_timeout: 60)

    during_second = fake.get_json("kustomization", "apps")
    expect(during_second.dig("spec", "suspend")).to be(true)
    expect(during_second.dig("spec", "images", 0, "newTag")).to eq("second")

    second_controls.unwind
    ended = fake.get_json("kustomization", "apps")
    expect(ended.dig("spec", "suspend")).to be(false)
    expect(ended.dig("spec", "images", 0, "newTag")).to eq("previous")
  end
end
