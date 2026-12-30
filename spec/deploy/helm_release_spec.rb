# frozen_string_literal: true

require_relative "deploy_helper"
require "stringio"
require "shellwords"

RSpec.describe Deploy::HelmRelease do
  let(:out) { StringIO.new }
  let(:reporter) { Deploy::Reporter.new(out: out, err: StringIO.new) }
  let(:controls) { Deploy::ControlStack.new(reporter: reporter) }

  def release(suspend: false) = { "metadata" => { "annotations" => {} }, "spec" => { "suspend" => suspend } }
  def tag_map(tag) = {
    "metadata" => { "annotations" => {} },
    "data" => { "values.yaml" => "image:\n  tag: #{tag}\n" }
  }

  def build(resources, env: {})
    fake = DeploySpec::FakeKubectl.new(namespace: "syrus-production", resources: resources)
    context = DeploySpec.context(kubectl: fake, config: Deploy::Config.new(env: env), reporter: reporter, controls: controls)
    [ described_class.new(context), fake ]
  end

  it "does nothing on a cluster whose workloads are not Helm-managed" do
    helm, fake = build({})

    helm.suspend!(ttl: 600)
    helm.pin_image_tag!
    helm.resume!
    helm.verify_image_tag!

    expect(fake.writes).to be_empty
    expect(out.string).to include("workloads are not Helm-managed")
  end

  it "suspends with a watchdog that resumes the release if the deploy dies" do
    helm, fake = build({ "helmrelease syrus" => release })

    helm.suspend!(ttl: 600)

    expect(fake.actions).to include("patch helmrelease syrus")
    rbac = fake.writes.first[:manifest]
    expect(rbac.dig("items", 1, "rules")).to include(
      include("resources" => [ "helmreleases" ], "verbs" => %w[get patch]),
      include("resources" => [ "configmaps" ], "verbs" => %w[get patch])
    )
    watchdog = fake.writes.find { |write| write.dig(:manifest, "kind") == "Job" }.fetch(:manifest)
    expect(watchdog.dig("spec", "activeDeadlineSeconds")).to be > 600
    expect(watchdog.dig("spec", "template", "spec", "containers", 0, "args", 0))
      .to include("sleep 600", "patch configmap syrus-image-tag", "patch helmrelease syrus")
    expect(controls.pending).to include("helmrelease/syrus suspension")
    expect(fake.actions.index("apply Job #{watchdog.dig("metadata", "name")}"))
      .to be < fake.actions.index("patch helmrelease syrus")
  end

  # The recovery path must exist before the only write that suspends the
  # release. Otherwise a process exit between those writes strands Flux.
  it "does not suspend when the watchdog cannot be installed" do
    helm, fake = build({
      "helmrelease syrus" => release,
      "configmap syrus-image-tag" => tag_map("old")
    })
    allow(fake).to receive(:apply).and_wrap_original do |original, manifest|
      if manifest["kind"] == "Job"
        Deploy::Shell::Result.new(argv: [ "kubectl", "apply" ], stdout: "", stderr: "denied", status: 1)
      else
        original.call(manifest)
      end
    end

    expect { helm.suspend!(ttl: 600) }.to raise_error(RuntimeError)
    expect(fake.get_json("helmrelease", "syrus").dig("spec", "suspend")).to be(false)
    expect(fake.actions).not_to include("patch helmrelease syrus")
  end

  it "shell-escapes Kubernetes-derived tags in the watchdog command" do
    hostile = "old'; touch /tmp/watchdog-injected; #"
    source = release
    source["metadata"]["annotations"][described_class::CONVERGED_TAG_ANNOTATION] = hostile
    helm, fake = build({ "helmrelease syrus" => source, "configmap syrus-image-tag" => tag_map("old") })

    helm.suspend!(ttl: 600)

    script = fake.writes.find { |write| write.dig(:manifest, "kind") == "Job" }
      .dig(:manifest, "spec", "template", "spec", "containers", 0, "args", 0)
    command = script.lines.find { |line| line.lstrip.start_with?("if kubectl") }.strip.delete_prefix("if ").delete_suffix(" && \\")
    argv = Shellwords.split(command)
    patch = JSON.parse(argv.fetch(argv.index("-p") + 1))
    restored = YAML.safe_load(patch.last.fetch("value"))

    expect(restored.dig("image", "tag")).to eq(hostile)
    expect(command).not_to include("-p '[")
  end

  it "does not interpolate the configured HelmRelease name into watchdog shell messages" do
    hostile = 'syrus$(touch /tmp/watchdog-injected)'
    helm, fake = build(
      { "helmrelease #{hostile}" => release, "configmap syrus-image-tag" => tag_map("old") },
      env: { "HELM_RELEASE" => hostile }
    )

    helm.suspend!(ttl: 600)

    script = fake.writes.find { |write| write.dig(:manifest, "kind") == "Job" }
      .dig(:manifest, "spec", "template", "spec", "containers", 0, "args", 0)
    helm_command = script.lines.find { |line| line.include?("patch helmrelease") }
      .strip.delete_prefix("if ").delete_suffix("; then")
    argv = Shellwords.split(helm_command)

    expect(argv.fetch(argv.index("helmrelease") + 1)).to eq(hostile)
    expect(script.lines.grep(/echo/).map(&:strip)).to eq([
      'echo "watchdog restored and resumed its HelmRelease"',
      'echo "watchdog ownership is stale; leaving the HelmRelease to its current deploy"'
    ])
  end

  # Resuming what an operator suspended would silently undo their decision.
  it "leaves a release the operator suspended suspended" do
    helm, fake = build({ "helmrelease syrus" => release(suspend: true) })

    helm.suspend!(ttl: 600)
    helm.resume!

    expect(fake.writes).to be_empty
  end

  # Regression: a commit SHA of digits around one "e" was written bare, and
  # Helm's YAML 1.2 parser read it as a float, so every workload's image
  # became ...:6.9948637e+15 and new pods failed with InvalidImageName.
  it "writes the image tag as a quoted string so Helm cannot read a SHA as a number" do
    fake = DeploySpec::FakeKubectl.new(namespace: "syrus-production",
      resources: { "helmrelease syrus" => release, "configmap syrus-image-tag" => tag_map("old") })
    context = DeploySpec.context(kubectl: fake, config: Deploy::Config.new(env: {}), reporter: reporter,
      controls: controls, sha: "69948637e8")
    helm = described_class.new(context)

    helm.suspend!(ttl: 600)
    helm.pin_image_tag!

    text = fake.get_json("configmap", "syrus-image-tag").dig("data", "values.yaml")
    tag_node = Psych.parse(text).root.children.last.children.last
    expect(tag_node.value).to eq("69948637e8")
    expect(tag_node.quoted).to be(true)
    expect(helm.current_tag).to eq("69948637e8")
  end

  it "pins the tag without claiming or resuming an operator-suspended release" do
    helm, fake = build({ "helmrelease syrus" => release(suspend: true), "configmap syrus-image-tag" => tag_map("old") })

    helm.suspend!(ttl: 600)
    helm.pin_image_tag!
    helm.verify_image_tag!
    helm.accept_image_tag!
    helm.resume!

    expect(fake.get_json("helmrelease", "syrus").dig("spec", "suspend")).to be(true)
    expect(helm.current_tag).to eq("abc1234")
    expect(fake.actions.grep(/helmrelease/)).to be_empty
  end

  # Regression: Flux re-applied the HelmRelease from git mid-rollout and
  # dropped the suspension and owner annotation a plain `kubectl patch` had
  # written, so the deploy could not accept its own tag and rolled back.
  it "writes every HelmRelease claim, suspension and resume with Flux's own field manager" do
    helm, fake = build({ "helmrelease syrus" => release, "configmap syrus-image-tag" => tag_map("old") })

    helm.suspend!(ttl: 600)
    helm.pin_image_tag!
    helm.verify_image_tag!
    helm.accept_image_tag!
    helm.resume!

    release_patches = fake.writes.select { |write| write.key?(:patch) && write[:action][0..1] == %w[patch helmrelease] }
    expect(release_patches).not_to be_empty
    expect(release_patches.map { |write| write[:field_manager] }).to all(eq("flux-client-side-apply"))
    watchdog = fake.writes.find { |write| write.dig(:manifest, "kind") == "Job" }.fetch(:manifest)
    expect(watchdog.dig("spec", "template", "spec", "containers", 0, "args", 0))
      .to include("patch helmrelease syrus --field-manager flux-client-side-apply")
  end

  it "pins image.tag in the deploy-owned ConfigMap and resumes with a reconcile request" do
    helm, fake = build({ "helmrelease syrus" => release, "configmap syrus-image-tag" => tag_map("old") })

    helm.suspend!(ttl: 600)
    helm.pin_image_tag!
    helm.verify_image_tag!
    helm.accept_image_tag!
    helm.resume!

    expect(helm.current_tag).to eq("abc1234")
    expect(fake.actions).to include(a_string_starting_with("annotate helmrelease syrus reconcile.fluxcd.io/requestedAt="))
    expect(controls.pending).to be_empty
  end

  # Regression: the watchdog slept out its TTL after a clean deploy, so a
  # second deploy inside that window had the release resumed mid-rollout.
  it "takes its own watchdog down once it has resumed the release" do
    helm, fake = build({ "helmrelease syrus" => release })

    helm.suspend!(ttl: 600)
    watchdog = fake.writes.find { |write| write.dig(:manifest, "kind") == "Job" }
      .dig(:manifest, "metadata", "name")
    helm.resume!

    expect(watchdog).to start_with("syrus-helmrelease-resume-")
    expect(fake.actions.last).to eq("delete job #{watchdog}")
  end

  # A failed deploy must leave the release naming what is actually running, or
  # the next upgrade rolls pods onto a revision that never finished deploying.
  it "restores the previous tag when the deploy fails" do
    helm, _fake = build({ "helmrelease syrus" => release, "configmap syrus-image-tag" => tag_map("old") })

    helm.suspend!(ttl: 600)
    helm.pin_image_tag!
    controls.unwind

    expect(helm.current_tag).to eq("old")
  end

  # Regression: the older deploy restored its snapshot and resumed after a
  # newer deploy had taken over, applying an unconverged tag under that deploy.
  it "does not let an older cleanup restore or resume a newer deploy" do
    resources = { "helmrelease syrus" => release, "configmap syrus-image-tag" => tag_map("old") }
    first, fake = build(resources)
    second_controls = Deploy::ControlStack.new(reporter: reporter)
    second_context = DeploySpec.context(
      kubectl: fake, config: Deploy::Config.new(env: {}), reporter: reporter,
      controls: second_controls, sha: "second"
    )
    second = described_class.new(second_context)

    first.suspend!(ttl: 600)
    first.pin_image_tag!
    second.suspend!(ttl: 600)
    second.pin_image_tag!

    controls.unwind

    expect(fake.get_json("helmrelease", "syrus").dig("spec", "suspend")).to be(true)
    expect(second.current_tag).to eq("second")

    second_controls.unwind
    expect(fake.get_json("helmrelease", "syrus").dig("spec", "suspend")).to be(false)
    expect(second.current_tag).to eq("old")
  end

  it "fails verification when the tag is not the revision deployed" do
    helm, fake = build({ "helmrelease syrus" => release, "configmap syrus-image-tag" => tag_map("old") })
    helm.present?
    fake.stub("configmap syrus-image-tag", tag_map("other"))

    expect { helm.verify_image_tag! }.to raise_error(Deploy::Failure) { |error|
      expect(error.detail).to eq("configmap/syrus-image-tag")
    }
    expect(helm.current_tag).to eq("other")
  end
end
