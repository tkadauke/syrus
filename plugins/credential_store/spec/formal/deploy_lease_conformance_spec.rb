require "rails_helper"

# Conformance (formal/ORACLE.md): deploy_lease.json records the observable
# acquire/expose/release trace of StepCredentials' nested Broker blocks. The
# stub deliberately behaves like Broker: authorization happens before a lease
# block is entered, and ensure releases every entered block while preserving a
# failure for the caller.
RSpec.describe "DeployLease model conformance" do
  cases = FormalConformance.cases("deploy_lease")

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user:) }
  let(:run) { Factories.job_with_run(user:, repository:).runs.first }

  def requirement(index)
    SyrusYml::DeployCredentialRequirement.new(
      name: "credential-#{index}", credential: "handle-#{index}",
      type: "credential_store.generic", env: "SECRET_#{index}", file_env: nil,
      purpose: nil, tool: nil, target: { url: "https://deploy.example.test/#{index}" }
    )
  end

  cases.each do |example|
    input = example.slice("count", "denied_at", "body_failure_id", "same_run", "fixed_tool", "target_matches")

    it "matches nested lease trace for #{input.inspect}" do
      trace = { "acquired" => [], "exposed" => [], "released" => [], "reraised" => false,
                "reraised_failure_id" => nil }
      requirements = Array.new(input.fetch("count")) { |index| requirement(index) }
      denied_at = input["denied_at"]
      actual_run = run
      provider = Object.new
      provider.define_singleton_method(:with_credentials) do |requirements:, run:, &block|
        CredentialStore::StepCredentials.with_credentials(requirements:, run:, &block)
      end
      allow(Syrus::PluginRegistry).to receive(:providers_for).with(:step_environment).and_return([ provider ])

      allow(CredentialStore::Broker).to receive(:with_credential_env) do |**options, &block|
        index = options.fetch(:credential).delete_prefix("handle-").to_i
        authorized = input.fetch("same_run") && input.fetch("fixed_tool") && input.fetch("target_matches")
        expect(options.fetch(:context).run).to eq(actual_run) if input.fetch("same_run")
        expect(options.fetch(:tool_name)).to eq("credential.exec") if input.fetch("fixed_tool")
        expect(options.fetch(:target)).to eq(requirements[index].target) if input.fetch("target_matches")
        raise CredentialStore::Broker::Denied, "recording stub denied" unless authorized
        raise CredentialStore::Broker::Denied, "recording stub denied" if denied_at == index

        trace["acquired"] << index
        begin
          trace["exposed"] << index
          block.call({ options.fetch(:env_key) => "secret-#{index}" }, {})
        ensure
          trace["released"] << index
        end
      end

      body_failure = RuntimeError.new("deploy body failed") if input["body_failure_id"]
      begin
        Steps::Deploy.new(actual_run).send(:with_leased_credentials, requirements) do |_env, _secrets|
          raise body_failure if body_failure
        end
      rescue StandardError => e
        trace["reraised"] = true
        trace["reraised_failure_id"] = input["body_failure_id"] if e.equal?(body_failure)
      end

      expect(trace).to eq(example.slice("acquired", "exposed", "released", "reraised", "reraised_failure_id"))
    end
  end
end
