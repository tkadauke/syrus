require "rails_helper"

RSpec.describe RuntimeImageVerificationReevaluationJob do
  it "runs on the cleanup queue" do
    expect(described_class.queue_name).to eq("cleanup")
  end

  it "re-evaluates only due attestations with preloaded build evidence" do
    provider = SyntheticRuntimeImageProvider.new
    namespace = RuntimeImageNamespace.create!(name: "acme/widgets", owner_kind: "test", owner_ref: "1", provider_key: provider.key)
    service = RuntimeImages::Service.new(provider: provider)
    orchestrator = RuntimeImages::Builds::Orchestrator.new
    due = 5.times.map do |index|
      source = RuntimeImages::Builds::SourceCapture.capture(kind: "git", ref: "git://repo", revision: index.to_s.rjust(40, "d"))
      request = orchestrator.submit(namespace: namespace, source: source, recipe: {}, platform: "linux/amd64", requester_kind: "test", requester_ref: "1")
      request, attempt = orchestrator.claim(request.id)
      orchestrator.begin_verifying(attempt)
      image = service.publish(namespace: namespace, source_kind: "test", source_ref: index.to_s, platform: "linux/amd64", payload: "built-#{index}", verification_state: "candidate")
      attest_runtime_image(image, expires_at: 1.minute.ago)
      orchestrator.succeed(attempt) { image }
      evidence = RuntimeImages::Builds::EvidenceRecorder.new.record(request: request, attempt: attempt, evidence: RuntimeImages::Builds::Evidence.new)
      expect(evidence).to be_persisted
      [ request, image, evidence ]
    end

    fresh = service.publish(namespace: namespace, source_kind: "test", source_ref: "fresh", platform: "linux/amd64", payload: "fresh", verification_state: "candidate")
    attest_runtime_image(fresh)
    policy = fresh.runtime_image_verification_attempts.sole.policy_snapshot
    allow(RuntimeImages::Verifications::Policy).to receive(:current).and_return(policy)

    # Stop at verification so no external scanner is launched.
    verified = []
    allow_any_instance_of(RuntimeImages::Builds::Runner).to receive(:verify_candidate) do |_runner, build, candidate, proof, **options|
      verified << [ build, candidate, proof, options.fetch(:policy) ]
    end
    allow_any_instance_of(RuntimeImages::Verifications::Orchestrator).to receive(:verify) do |_runner, candidate, **|
      verified << candidate
    end

    reads = []
    observe = lambda do |*args|
      payload = args.last
      next if payload[:cached] || payload[:name] == "SCHEMA"

      reads << payload[:sql] if payload[:sql].match?(/SELECT .*\b#{RuntimeImageBuildEvidence.table_name}\b/i)
    end
    ActiveSupport::Notifications.subscribed(observe, "sql.active_record") do
      described_class.perform_now(database_version: nil)
    end

    expect(verified).to match_array(due.map { |build| [ *build, policy ] })
    # Allow a second bulk read for adapter differences, while rejecting a read per image.
    expect(reads.size).to be <= 2
    expect(fresh.reload).to be_candidate
  end
end
