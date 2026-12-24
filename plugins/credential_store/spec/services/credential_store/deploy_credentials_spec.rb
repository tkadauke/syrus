require "rails_helper"
require "tmpdir"

# Steps::Deploy leasing `.syrus.yml` deploy.credentials through the
# Credential Store's :step_environment credential_leases contribution.
RSpec.describe "deploy credentials through the credential store" do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user: user) }
  let(:job) { Factories.job(user: user, repository: repository) }
  let(:workflow) { Workflows::Deploy.instantiate(job: job) }
  let(:step) { workflow.steps.find_by!(kind: "deploy") }
  let(:run) { step.runs.first || step.runs.create!(job: job, trigger_kind: workflow.trigger_kind) }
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
    allow(handler).to receive(:workspace).and_return(instance_double(WorkflowWorkspace, setup: nil, path: @ws_path))
  end

  def create_credential(name:, payload:, **attrs)
    CredentialStore::Credential.create!({
      name: name, credential_type: "credential_store.generic", scope_type: "repository", scope_id: repository.id,
      created_by: user, owner_user: user, payload: payload, last_rotated_at: 1.hour.ago,
      allowed_tools: [ "credential.exec" ]
    }.merge(attrs))
  end

  def write_config(run_command, credentials)
    yaml = { "deploy" => { "run" => run_command, "credentials" => credentials } }.to_yaml
    File.write(@ws_path.join(".syrus.yml"), yaml)
  end

  it "exposes a leased env var and a leased file to the deploy command only, and audits the leases" do
    create_credential(name: "asc-token", payload: token)
    create_credential(name: "asc-key", payload: key_file)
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
    expect(events.count).to eq(2)
    expect(events.pluck(:purpose).uniq).to eq([ "workflow step command" ])
  end

  it "fails the step with a clear message when the credential is out of scope" do
    other_repository = Factories.repository(user: user)
    create_credential(name: "other-token", payload: token, scope_id: other_repository.id)
    write_config("echo should-not-run", [ { "credential" => "other-token", "type" => "credential_store.generic", "env" => "ASC_TOKEN" } ])

    expect { handler.call }.to raise_error(
      Steps::Base::StepFailed, /deploy credential lease failed: credential credential \(other-token\) could not be leased: credential not found/
    )
    expect(run.reload.job_logs.pluck(:chunk).join("\n")).not_to include("should-not-run\n")
    expect(CredentialStore::CredentialAccessEvent.where(result: "denied").count).to eq(1)
  end

  it "fails the step when the credential has not opted in to the raw wrapper" do
    create_credential(name: "asc-token", payload: token, allowed_tools: [ "deploy.push" ])
    write_config("true", [ { "credential" => "asc-token", "type" => "credential_store.generic", "env" => "ASC_TOKEN" } ])

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, /raw-wrapper opt-in missing/)
  end

  it "rejects a repository-supplied tool so it cannot impersonate a typed consumer" do
    create_credential(name: "asc-token", payload: token)
    write_config(
      "echo should-not-run",
      [ { "credential" => "asc-token", "type" => "credential_store.generic", "env" => "ASC_TOKEN", "tool" => "credential_store_ssh_exec" } ]
    )

    expect { handler.call }.to raise_error(StandardError, /tool: not supported/)
  end

  it "always leases as the raw credential.exec consumer, whatever the requirement names" do
    create_credential(name: "key", payload: "-----BEGIN-----", credential_type: "ssh_private_key", allowed_tools: [ "deploy.push" ])
    requirement = SyrusYml::DeployCredentialRequirement.new(
      name: "key", credential: "key", type: "ssh_private_key", env: "DEPLOY_KEY", file_env: nil,
      purpose: nil, tool: "credential_store_ssh_exec", target: nil
    )

    expect {
      CredentialStore::StepCredentials.with_credentials(requirements: [ requirement ], run: run) { |_env, _secrets| raise "leased" }
    }.to raise_error(Syrus::Plugin::StepEnvironment::CredentialError, /raw-wrapper opt-in missing/)
  end

  it "fails the step when the credential type does not match" do
    create_credential(name: "asc-token", payload: token)
    write_config("true", [ { "credential" => "asc-token", "type" => "token", "env" => "ASC_TOKEN" } ])

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, /incompatible credential type/)
  end

  it "fails the step when the credential does not allow the workflow surface" do
    create_credential(name: "asc-token", payload: token, allowed_surfaces: [ "chat" ])
    write_config("true", [ { "credential" => "asc-token", "type" => "credential_store.generic", "env" => "ASC_TOKEN" } ])

    expect { handler.call }.to raise_error(Steps::Base::StepFailed, /surface not allowed/)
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
      expect(error.message).to include("exit 7")
      expect(error.message).not_to include(token)
      expect(error.message).not_to include(key_file)
    }

    failure = step.reload.details["deploy_failure"]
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
    redactor = ->(text) { text.gsub(secret, Steps::Deploy::REDACTION) }
    hold = secret.length - 1
    buffer = handler.send(:new_log_buffer)
    filler = "x" * (Steps::Deploy::LOG_FLUSH_MAX_BUF - 5)

    handler.send(:stream_buffered_chunk, buffer, filler + secret[0, 6], redactor, hold: hold)
    handler.send(:stream_buffered_chunk, buffer, secret[6..] + "\ndone\n", redactor, hold: hold)
    handler.send(:flush_log_buffer, buffer, redactor)

    logs = run.reload.job_logs.pluck(:chunk).join("\n")
    expect(logs).not_to include(secret)
    expect(logs).not_to include(secret[0, 6])
    expect(logs).to include("[credential redacted]")
  end
end
