require "rails_helper"

# Exercise the deploy lease oracle through a real deploy configuration. Observe
# the broker block lifetime because environment leases have no release row.
RSpec.describe "DeployLease model conformance" do
  cases = FormalConformance.cases("deploy_lease")

  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user:) }
  let(:job) { Factories.job_record(user:, repository:) }
  let(:workflow) { Workflows::Deploy.instantiate(job:) }
  let(:step) { workflow.steps.find_by!(kind: "deploy") }
  let(:run) { step.runs.first || Factories.run(step:, job:, trigger_kind: workflow.trigger_kind) }

  def requirement(index, input)
    handle = "handle-#{index}"
    url = "https://deploy.example.test/#{index}"
    CredentialStore::Credential.create!(
      name: handle, credential_type: "credential_store.generic", scope_type: "repository",
      scope_id: input.fetch("same_run") ? repository.id : Factories.repository(user:).id,
      created_by: user, owner_user: user, payload: "secret-#{index}",
      allowed_tools: input.fetch("fixed_tool") ? [ "credential.exec" ] : [],
      revoked_at: input["denied_at"] == index ? Time.current : nil,
      target_constraints: { "allowed_url_prefixes" => [ input.fetch("target_matches") ? url : "https://other.example.test/" ] }
    )
    { "name" => "credential-#{index}", "credential" => handle, "type" => "credential_store.generic",
      "env" => "SECRET_#{index}", "target" => { "url" => url } }
  end

  cases.each do |example|
    input = example.slice("count", "denied_at", "body_failure_id", "same_run", "fixed_tool", "target_matches")

    it "matches nested lease trace for #{input.inspect}" do
      trace = { "acquired" => [], "exposed" => [], "released" => [], "reraised" => false,
                "reraised_failure_id" => nil }
      requirements = Array.new(input.fetch("count")) { |index| requirement(index, input) }
      allow(CredentialStore::Broker).to receive(:with_credential_env).and_wrap_original do |original, **options, &block|
        index = options.fetch(:credential).delete_prefix("handle-").to_i
        expect(options.fetch(:context).run).to eq(run)
        expect(options.fetch(:tool_name)).to eq("credential.exec")
        expect(options.fetch(:target)).to eq(requirements.fetch(index).fetch("target"))
        leased_env = nil
        begin
          original.call(**options) do |env, metadata|
            leased_env = env
            trace["acquired"] << index
            trace["exposed"] << index if env["SECRET_#{index}"] == "secret-#{index}"
            block.call(env, metadata)
          end
        ensure
          trace["released"] << index if leased_env&.empty?
        end
      end

      body_failure = RuntimeError.new("deploy body failed") if input["body_failure_id"]
      allow(ProcessRunner).to receive(:new).and_wrap_original do |original, **options|
        raise body_failure if body_failure && options[:kind] == "deploy"

        original.call(**options)
      end
      Dir.mktmpdir do |dir|
        workspace = WorkflowWorkspace.new(workflow)
        allow(workspace).to receive_messages(setup: nil, path: Pathname.new(dir))
        allow(StepWorkspace).to receive(:for).and_call_original
        allow(StepWorkspace).to receive(:for).with(step, any_args).and_return(workspace)
        config = { "deploy" => { "run" => "true", "credentials" => requirements } }
        File.write(workspace.path.join(".syrus.yml"), config.to_yaml)
        begin
          Steps::Deploy.new(run).call
        rescue Steps::Base::StepFailed, RuntimeError => e
          unless e.equal?(body_failure)
            raise unless e.is_a?(Steps::Base::StepFailed)

            expect(CredentialStore::CredentialAccessEvent.where(run:, action: "lease", result: "denied")).to exist
          end

          trace["reraised"] = true
          trace["reraised_failure_id"] = input["body_failure_id"] if e.equal?(body_failure)
        end
      end

      expect(trace).to eq(example.slice("acquired", "exposed", "released", "reraised", "reraised_failure_id"))
    end
  end
end
