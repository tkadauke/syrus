require "rails_helper"
require "tmpdir"

# Steps::Deploy leasing `.syrus.yml` deploy.credentials through the
# Credential Store's :step_environment credential_leases contribution.
RSpec.describe "deploy credentials through the credential store" do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:job) { Factories.job(user: user, repository: repository) }
  let(:workflow) { Workflows::Deploy.instantiate(job: job) }
  let(:step) { workflow.steps.find_by!(kind: "deploy") }
  let(:run) { step.runs.first || Factories.run(step:, job:, trigger_kind: workflow.trigger_kind) }
  let(:handler) { Steps::Deploy.new(run) }
  let(:token) { "asc-api-token-0123456789" }
  let(:key_file) { "-----key-file-material-987654-----" }

  around do |example|
    Dir.mktmpdir("syrus-deploy-creds") do |dir|
      @ws_path = Pathname.new(dir)
      example.run
    end
  end

  before do
    # Use the temporary checkout in place of a remote clone.
    workspace = WorkflowWorkspace.new(workflow)
    allow(workspace).to receive_messages(setup: nil, path: @ws_path)
    allow(StepWorkspace).to receive(:for).and_call_original
    allow(StepWorkspace).to receive(:for).with(step, any_args).and_return(workspace)
  end

  def create_credential(name:, payload:, **attrs)
    CredentialStore::Credential.create!({
      name: name, credential_type: "credential_store.generic", scope_type: "repository", scope_id: repository.id,
      created_by: user, owner_user: user, payload: payload, last_rotated_at: 1.hour.ago,
      allowed_tools: [ "credential.exec" ]
    }.merge(attrs))
  end

  def expect_denial(reason)
    event = CredentialStore::CredentialAccessEvent.where(run_id: run.id, result: "denied").sole
    expect(event).to have_attributes(denial_reason: reason, tool_name: "credential.exec")
  end

  def write_config(run_command, credentials)
    yaml = { "deploy" => { "run" => run_command, "credentials" => credentials } }.to_yaml
    File.write(@ws_path.join(".syrus.yml"), yaml)
  end

  it "exposes a leased env var and a leased file to the deploy command only, and audits the leases" do
    env_credential = create_credential(name: "asc-token", payload: token)
    file_credential = create_credential(name: "asc-key", payload: key_file)
    write_config(
      'test "$ASC_TOKEN" = "' + token + '" && cat "$ASC_KEY_FILE" > "$PWD/seen-key" && echo "len=${#ASC_TOKEN}"',
      [
        { "credential" => "asc-token", "type" => "credential_store.generic", "env" => "ASC_TOKEN", "name" => "token" },
        { "credential" => "asc-key", "type" => "credential_store.generic", "file_env" => "ASC_KEY_FILE", "name" => "key" }
      ]
    )

    handler.call

    expect(File.read(@ws_path.join("seen-key"))).to eq(key_file)
    expect(run.reload.job_logs.pluck(:chunk).join("\n")).to include("len=#{token.length}")
    events = CredentialStore::CredentialAccessEvent.where(run_id: run.id, action: "lease", result: "allowed")
    expect(events.pluck(:credential_id)).to contain_exactly(env_credential.id, file_credential.id)
    expect(events).to all(have_attributes(purpose: "workflow step command"))
  end

  it "fails the step with a clear message when the credential is out of scope" do
    other_repository = Factories.repository(user: user)
    create_credential(name: "other-token", payload: token, scope_id: other_repository.id)
    write_config("echo should-not-run", [ { "credential" => "other-token", "type" => "credential_store.generic", "env" => "ASC_TOKEN" } ])

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.message).to include("other-token")
    }
    expect(run.reload.job_logs.pluck(:chunk).join("\n")).not_to include("should-not-run\n")
    expect_denial("credential not found")
  end

  it "fails the step when the credential has not opted in to the raw wrapper" do
    create_credential(name: "asc-token", payload: token, allowed_tools: [ "deploy.push" ])
    write_config("true", [ { "credential" => "asc-token", "type" => "credential_store.generic", "env" => "ASC_TOKEN" } ])

    expect { handler.call }.to raise_error(Steps::Base::StepFailed)
    expect_denial("raw-wrapper opt-in missing")
  end

  it "rejects a repository-supplied tool so it cannot impersonate a typed consumer" do
    create_credential(name: "asc-token", payload: token)
    write_config(
      "echo should-not-run",
      [ { "credential" => "asc-token", "type" => "credential_store.generic", "env" => "ASC_TOKEN", "tool" => "credential_store_ssh_exec" } ]
    )

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.cause).to be_a(SyrusYml::ParseError)
    }
    expect(CredentialStore::CredentialAccessEvent.where(run_id: run.id)).to be_empty
  end

  it "always leases as the raw credential.exec consumer, whatever the requirement names" do
    create_credential(name: "key", payload: "-----BEGIN-----", credential_type: "ssh_private_key", allowed_tools: [ "deploy.push" ])
    requirement = SyrusYml::DeployCredentialRequirement.new(
      name: "key", credential: "key", type: "ssh_private_key", env: "DEPLOY_KEY", file_env: nil,
      purpose: nil, tool: "credential_store_ssh_exec", target: nil
    )

    expect {
      CredentialStore::StepCredentials.with_credentials(requirements: [ requirement ], run: run) { |_env, _secrets| raise "leased" }
    }.to raise_error(Syrus::Plugin::StepEnvironment::CredentialError)
    expect_denial("raw-wrapper opt-in missing")
  end

  it "fails the step when the credential type does not match" do
    create_credential(name: "asc-token", payload: token)
    write_config("true", [ { "credential" => "asc-token", "type" => "token", "env" => "ASC_TOKEN" } ])

    expect { handler.call }.to raise_error(Steps::Base::StepFailed)
    expect_denial("incompatible credential type")
  end

  it "fails the step when the credential does not allow the workflow surface" do
    create_credential(name: "asc-token", payload: token, allowed_surfaces: [ "chat" ])
    write_config("true", [ { "credential" => "asc-token", "type" => "credential_store.generic", "env" => "ASC_TOKEN" } ])

    expect { handler.call }.to raise_error(Steps::Base::StepFailed)
    expect_denial("surface not allowed")
  end

  it "keeps secret values out of the Job log, the failure artifact and the output tail" do
    create_credential(name: "asc-token", payload: token)
    create_credential(name: "asc-key", payload: key_file)
    write_config(
      'echo "token=$ASC_TOKEN"; echo "again $ASC_TOKEN"; cat "$ASC_KEY_FILE"; echo; exit 7',
      [
        { "credential" => "asc-token", "type" => "credential_store.generic", "env" => "ASC_TOKEN", "name" => "token" },
        { "credential" => "asc-key", "type" => "credential_store.generic", "file_env" => "ASC_KEY_FILE", "name" => "key" }
      ]
    )

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.message).not_to include(token)
      expect(error.message).not_to include(key_file)
    }

    failure = step.reload.details["deploy_failure"]
    expect(failure.fetch("exit_status")).to eq(7)
    expect(failure["output_tail"]).to include("[credential redacted]")
    expect(failure.to_json).not_to include(token)
    expect(failure.to_json).not_to include(key_file)
    expect(workflow.reload.artifact("deploy_failure").to_json).not_to include(token)
    logs = run.reload.job_logs.pluck(:chunk).join("\n")
    expect(logs).not_to include(token)
    expect(logs).not_to include(key_file)
    expect(logs).to include("[credential redacted]")
  end
  it "redacts a very short secret from the log, failure artifact and message" do
    create_credential(name: "short", payload: "abc")
    write_config(
      'echo "value=$SHORT_SECRET"; exit 3',
      [ { "credential" => "short", "type" => "credential_store.generic", "env" => "SHORT_SECRET", "name" => "short" } ]
    )

    expect { handler.call }.to raise_error(Steps::Base::StepFailed) { |error|
      expect(error.message).not_to include("value=abc")
    }
    expect(step.reload.details["deploy_failure"].to_json).not_to include("value=abc")
    expect(run.reload.job_logs.pluck(:chunk).join("\n")).not_to include("value=abc")
  end

  it "does not leak a secret split across a size-triggered log flush" do
    secret = "SPLIT-SECRET-VALUE-123"
    create_credential(name: "split", payload: secret)
    write_config('printf %s "$SPLIT"', [ { "credential" => "split", "type" => "credential_store.generic", "env" => "SPLIT" } ])
    # Control the process output boundary so OS pipe buffering cannot coalesce the two chunks.
    allow(ProcessRunner).to receive(:new).and_wrap_original do |original, **options|
      if options[:kind] == "deploy"
        emit = options.fetch(:on_output_chunk)
        options[:on_output_chunk] = lambda do |chunk|
          emit.call("x" * Steps::Deploy::LOG_FLUSH_MAX_BUF + chunk[0, 6])
          emit.call(chunk[6..] + "\ndone\n")
        end
      end
      original.call(**options)
    end
    handler.call

    logs = run.reload.job_logs.pluck(:chunk).join("\n")
    expect(logs).not_to include(secret)
    expect(logs).not_to include(secret[0, 6])
    expect(logs).to include("[credential redacted]")
  end
end
