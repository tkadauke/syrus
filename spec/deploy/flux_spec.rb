# frozen_string_literal: true

require_relative "deploy_helper"
require "stringio"

RSpec.describe Deploy::Flux do
  let(:out) { StringIO.new }
  let(:err) { StringIO.new }
  let(:reporter) { Deploy::Reporter.new(out: out, err: err) }
  let(:controls) { Deploy::ControlStack.new(reporter: reporter) }
  let(:registries) { [ "ghcr.io/tkadauke/syrus", "ghcr.io/tkadauke/syrus-plugin-git-mirror" ] }

  def kustomization(suspend: false, images: [])
    { "kind" => "Kustomization", "metadata" => { "name" => "apps" },
      "spec" => { "suspend" => suspend, "images" => images } }
  end

  def build(resources, env: {})
    fake = DeploySpec::FakeKubectl.new(namespace: "flux-system", resources: resources)
    context = DeploySpec.context(
      kubectl: fake, flux_kubectl: fake, config: Deploy::Config.new(env: env),
      reporter: reporter, controls: controls
    )
    [ described_class.new(context), fake ]
  end

  def patched_value(write, path)
    write.fetch(:patch).find { |operation| operation["path"] == path }.fetch("value")
  end

  describe "when there is no Flux in the cluster" do
    it "proceeds without suspending anything" do
      flux, fake = build({})

      flux.suspend!
      flux.pin_desired_images!(registries)
      flux.verify_desired_images!(registries)

      expect(fake.writes).to be_empty
      expect(out.string).to include("not found in 'flux-system' — proceeding without suspend")
    end
  end

  describe "suspending" do
    it "patches suspend, registers the resume, and leaves a watchdog behind" do
      flux, fake = build({ "kustomization apps" => kustomization })

      flux.configure_ttl!(4)
      flux.suspend!

      rbac = fake.writes.first[:manifest]
      expect(rbac.fetch("items").map { |item| item.fetch("kind") })
        .to eq(%w[ServiceAccount Role RoleBinding])
      expect(rbac.dig("items", 1, "rules", 0, "verbs")).to eq(%w[get patch])
      expect(fake.actions).to include("patch kustomization apps")
      expect(fake.actions.last).to start_with("apply Job syrus-flux-resume-")
      expect(controls.pending).to include("flux kustomization/apps suspension")
    end

    # An in-process handler does not run if the laptop sleeps, the terminal
    # closes, or the process is killed with -9. A suspension nobody lifts stops
    # a cluster reconciling indefinitely and nothing alerts on it.
    it "gives the watchdog a TTL covering the whole deploy budget" do
      flux, fake = build({ "kustomization apps" => kustomization })

      flux.configure_ttl!(4)
      flux.suspend!

      watchdog = fake.writes.last[:manifest]
      budget = Deploy::Config.new(env: {}).flux_suspend_budget_seconds(4)
      expect(watchdog.dig("spec", "activeDeadlineSeconds")).to be > budget
      expect(watchdog.dig("spec", "template", "spec", "containers", 0, "args", 0))
        .to include("sleep #{budget}", '"path":"/spec/suspend","value":false')
    end

    it "warns when the operator's TTL is shorter than the deploy needs" do
      flux, _fake = build({ "kustomization apps" => kustomization }, env: { "FLUX_SUSPEND_TTL" => "60" })

      flux.configure_ttl!(4)

      expect(err.string).to include("FLUX_SUSPEND_TTL=60s is below the computed deploy budget")
    end

    # Resuming what this deploy did not suspend would silently undo a decision
    # the script knows nothing about.
    it "leaves an operator's own suspension in place, and does not resume it" do
      flux, fake = build({ "kustomization apps" => kustomization(suspend: true) })

      flux.suspend!
      flux.resume!

      expect(fake.writes).to be_empty
      expect(out.string).to include("was already suspended — leaving it suspended")
    end
  end

  describe "pinning the desired images" do
    # Updating desired state before live state is what makes resuming a no-op
    # instead of a second rollout: Flux comes back, compares, and finds the pod
    # template it would have written already running.
    it "replaces our overrides and keeps everybody else's" do
      existing = [ { "name" => "ghcr.io/tkadauke/syrus", "newTag" => "old" },
                   { "name" => "ghcr.io/other/thing", "newTag" => "v1" } ]
      flux, fake = build({ "kustomization apps" => kustomization(images: existing) })

      flux.suspend!
      flux.pin_desired_images!(registries)

      images = patched_value(fake.writes.select { |write| write[:type] == "json" }.last, "/spec/images")
      expect(images).to include({ "name" => "ghcr.io/other/thing", "newTag" => "v1" })
      expect(images).to include({ "name" => "ghcr.io/tkadauke/syrus", "newTag" => "abc1234" })
      expect(images).to include({ "name" => "ghcr.io/tkadauke/syrus-plugin-git-mirror", "newTag" => "abc1234" })
      expect(images.count { |image| image["name"] == "ghcr.io/tkadauke/syrus" }).to eq(1)
    end

    it "uses the field manager Flux's own client-side apply uses" do
      flux, fake = build({ "kustomization apps" => kustomization })

      flux.suspend!
      flux.pin_desired_images!(registries)

      expect(fake.writes.select { |write| write[:type] == "json" }.last[:field_manager]).to eq("flux-client-side-apply")
    end

    # A failed deploy must leave the desired state naming the revision that is
    # actually running, not the one that did not finish rolling out.
    it "restores the previous overrides when the deploy unwinds" do
      existing = [ { "name" => "ghcr.io/tkadauke/syrus", "newTag" => "previous" } ]
      flux, fake = build({ "kustomization apps" => kustomization(images: existing) })

      flux.suspend!
      flux.pin_desired_images!(registries)
      controls.unwind

      image_write = fake.writes.reverse.find do |write|
        write[:patch].is_a?(Array) && write[:patch].any? { |operation| operation["path"] == "/spec/images" }
      end
      expect(patched_value(image_write, "/spec/images")).to eq(existing)
    end

    # On the happy path the pin is the state we want to keep, so the restore
    # has to be retired or the stack would undo a good deploy.
    it "keeps the new overrides once the rollout is verified" do
      flux, fake = build({ "kustomization apps" => kustomization })

      flux.suspend!
      flux.pin_desired_images!(registries)
      flux.accept_desired_images!
      image_writes_before = fake.writes.count do |write|
        write[:patch].is_a?(Array) && write[:patch].any? { |operation| operation["path"] == "/spec/images" }
      end
      controls.unwind

      image_writes_after = fake.writes.count do |write|
        write[:patch].is_a?(Array) && write[:patch].any? { |operation| operation["path"] == "/spec/images" }
      end
      expect(image_writes_after).to eq(image_writes_before)
    end
  end

  # Regression: Flux's kustomize-controller strips fields that kubectl's own
  # field managers own whenever the parent Kustomization reconciles. A
  # deploy's suspension written with a plain `kubectl patch` vanished
  # mid-rollout, and the deploy rolled itself back as superseded.
  it "writes every claim, suspension and resume with Flux's own field manager" do
    flux, fake = build({ "kustomization apps" => kustomization })

    flux.configure_ttl!(1)
    flux.suspend!
    flux.resume!

    kustomization_patches = fake.writes.select { |write| write.key?(:patch) }
    expect(kustomization_patches).not_to be_empty
    expect(kustomization_patches.map { |write| write[:field_manager] }).to all(eq("flux-client-side-apply"))
    watchdog = fake.writes.find { |write| write.dig(:manifest, "kind") == "Job" }.fetch(:manifest)
    expect(watchdog.dig("spec", "template", "spec", "containers", 0, "args").join(" "))
      .to include("--field-manager flux-client-side-apply")
  end

  describe "resuming" do
    it "patches suspend off and asks for an immediate reconcile" do
      flux, fake = build({ "kustomization apps" => kustomization })

      flux.configure_ttl!(1)
      flux.suspend!
      flux.resume!

      expect(fake.actions).to include(a_string_starting_with("annotate kustomization apps reconcile.fluxcd.io/requestedAt="))
      expect(controls.pending).not_to include("flux kustomization/apps suspension")
    end

    # Regression: the watchdog slept out its TTL after a clean deploy, so a
    # second deploy inside that window had Flux resumed mid-rollout.
    it "takes its own watchdog down once it has resumed" do
      flux, fake = build({ "kustomization apps" => kustomization })

      flux.configure_ttl!(1)
      flux.suspend!
      watchdog = fake.writes.last[:manifest].dig("metadata", "name")
      flux.resume!

      expect(watchdog).to start_with("syrus-flux-resume-")
      expect(fake.actions.last).to eq("delete job #{watchdog}")
    end

    it "revokes its watchdog atomically when a normal deploy resumes" do
      previous = [ { "name" => registries.first, "newTag" => "previous" } ]
      flux, fake = build({ "kustomization apps" => kustomization(images: previous) })
      flux.configure_ttl!(1)
      flux.suspend!
      stale_patch = flux.send(:watchdog_patch)
      flux.pin_desired_images!(registries)
      flux.accept_desired_images!
      flux.resume!

      expect(fake.patch("kustomization", "apps", patch: stale_patch, type: "json"))
        .not_to be_success
      expect(fake.get_json("kustomization", "apps").dig("spec", "images", 0, "newTag"))
        .to eq("abc1234")
    end

    it "does not let a stale watchdog resume a later deploy" do
      resource = kustomization
      first, fake = build({ "kustomization apps" => resource })
      first.configure_ttl!(1)
      first.suspend!
      stale_patch = first.send(:watchdog_patch)

      # The first watchdog completed, then its Job deletion was delayed while
      # another deploy claimed the Kustomization.
      expect(fake.patch("kustomization", "apps", patch: stale_patch, type: "json")).to be_success
      second = described_class.new(first.context)
      second.configure_ttl!(1)
      second.suspend!

      expect(fake.patch("kustomization", "apps", patch: stale_patch, type: "json")).not_to be_success
      expect(fake.get_json("kustomization", "apps").dig("spec", "suspend")).to be(true)
    end

    it "restores the captured converged images before resuming after a crash" do
      previous = [ { "name" => registries.first, "newTag" => "previous" } ]
      flux, fake = build({ "kustomization apps" => kustomization(images: previous) })
      flux.configure_ttl!(1)
      flux.suspend!
      flux.pin_desired_images!(registries)

      # The workload can finish rolling after the checkpoint was captured but
      # before the process accepts it. Cleanup still restores the checkpoint.
      fake.patch(
        "kustomization", "apps",
        patch: { "status" => { "liveRevision" => "abc1234" } }
      )

      result = fake.patch(
        "kustomization", "apps", patch: flux.send(:watchdog_patch), type: "json"
      )

      expect(result).to be_success
      resource = fake.get_json("kustomization", "apps")
      expect(resource.dig("spec", "suspend")).to be(false)
      expect(resource.dig("spec", "images")).to eq(previous)
      expect(resource.dig("status", "liveRevision")).to eq("abc1234")
      expect { flux.accept_desired_images! }
        .to raise_error("another deploy superseded this Flux rollout")
    end

    it "prevents a superseded deploy from restoring images over the current owner" do
      previous = [ { "name" => registries.first, "newTag" => "previous" } ]
      resource = kustomization(images: previous)
      first, fake = build({ "kustomization apps" => resource })
      first.suspend!
      first.pin_desired_images!(registries)

      # Model a later deploy claim; the old process then enters its ensure
      # cleanup and must decline rather than restore its snapshot.
      fake.patch(
        "kustomization", "apps",
        patch: { "metadata" => { "annotations" => { described_class::OWNER_ANNOTATION => "later-deploy" } } }
      )
      controls.unwind

      expect(patched_value(fake.writes.select { |write| write[:type] == "json" }.last, "/spec/images"))
        .not_to eq(previous)
      expect(err.string).to include("another deploy owns the Flux rollout")
    end
  end

  describe "verifying the desired images" do
    it "accepts overrides that name this revision" do
      images = registries.map { |name| { "name" => name, "newTag" => "abc1234" } }
      flux, _fake = build({ "kustomization apps" => kustomization(images: images) })

      expect { flux.verify_desired_images!(registries) }.not_to raise_error
    end

    # Without this, a pin that silently failed leaves Flux's next reconcile to
    # roll the cluster back to the previous image minutes after the deploy
    # reported success.
    it "fails when an override did not land, naming the image" do
      images = [ { "name" => "ghcr.io/tkadauke/syrus", "newTag" => "abc1234" } ]
      flux, _fake = build({ "kustomization apps" => kustomization(images: images) })

      expect { flux.verify_desired_images!(registries) }
        .to raise_error(Deploy::Failure, /do not include expected revision tags/) { |error|
          expect(error.detail).to include("syrus-plugin-git-mirror:abc1234")
        }
    end

    # The pin was recorded, not applied, so the live overrides still name the
    # previously deployed revision. That is the dry run behaving correctly.
    it "is skipped in a dry run" do
      fake = DeploySpec::FakeKubectl.new(namespace: "flux-system",
        resources: { "kustomization apps" => kustomization })
      context = DeploySpec.context(kubectl: fake, flux_kubectl: fake, reporter: reporter,
        controls: controls, dry_run: true)

      expect { described_class.new(context).verify_desired_images!(registries) }.not_to raise_error
    end
  end
end
