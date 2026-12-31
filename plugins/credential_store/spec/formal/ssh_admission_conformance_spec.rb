require "rails_helper"

# Conformance (formal/ORACLE.md): ssh_admission.json is the complete Boolean
# admission decision from SshAdmission.admitted. Each case calls the public
# SshExec entry point with a real credential and observes whether the real SSH
# runner is reached. Thus the fixture checks the Ruby guards, broker custom
# validator, enrolled-key parser, known-hosts construction, and final launch as
# one chain.
RSpec.describe "SSH admission model conformance" do
  cases = FormalConformance.cases("ssh_admission")

  let_it_be(:operator) { Factories.user(admin: false) }
  let_it_be(:repository) { Factories.repository(user: operator) }
  let_it_be(:run) { Factories.job_with_run(user: operator, repository:).runs.first }
  let_it_be(:chat_session) { ChatSession.create!(user: operator, repository:) }
  let(:runner) { double("ssh runner") }
  let(:private_key) { "-----BEGIN OPENSSH PRIVATE KEY-----\nmodel-key\n-----END OPENSSH PRIVATE KEY-----\n" }
  let(:known_host) { "app.example.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGtra2tra2tra2tra2tra2tra2tra2tra2tra2tra2tr" }
  let(:other_known_host) { "other.example.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIGtra2tra2tra2tra2tra2tra2tra2tra2tra2tra2tr" }

  around do |example|
    original = CredentialStore::SshExec.runner
    CredentialStore::SshExec.runner = runner
    example.run
  ensure
    CredentialStore::SshExec.runner = original
  end

  def credential_for(example)
    metadata = { "username" => example.fetch("metadata_matches") ? "deploy" : "someone-else" }
    if example.fetch("enrolled")
      metadata["known_host"] = example.fetch("key_matches") ? known_host : other_known_host
    end

    constraints = if example.fetch("constrained")
      { "allowed_hosts" => [ example.fetch("host_authorized") ? "app.example.com" : "other.example.com" ] }
    else
      {}
    end

    CredentialStore::Credential.create!(
      name: "SSH admission #{SecureRandom.hex(5)}", credential_type: "ssh_private_key",
      scope_type: "repository", scope_id: repository.id, created_by: operator,
      owner_user: operator, payload: private_key, safe_metadata: metadata,
      target_constraints: constraints,
      allowed_surfaces: [ example.fetch("chat") ? "chat" : "workflow" ],
      allowed_tools: [ "credential_store_ssh_exec" ], last_rotated_at: 1.hour.ago
    )
  end

  def context_for(example, arguments)
    return McpToolContext.from_run(run) unless example.fetch("chat")
    return McpToolContext.from_chat_session(chat_session) unless example.fetch("permission_authorized")

    descriptor = CredentialStore::PermissionProvider.capability_descriptor("ssh.execute/risky@v1")
    authorization = {
      "tool_name" => "credential_store_ssh_exec",
      "invocation_fingerprint" => Permissions::InvocationFingerprint.call(descriptor:, arguments:)
    }
    McpToolContext.from_chat_session(chat_session, permission_authorization: authorization)
  end

  it "covers every security-boundary combination and each ordinary guard" do
    fields = %w[chat allow_risky allow_unconstrained risky permission_authorized]
    combinations = cases.map { |example| example.fetch_values(*fields) }.to_set
    [ true, false ].repeated_permutation(fields.size) do |values|
      expect(combinations).to include(values), "Missing SSH admission inputs #{fields.zip(values).to_h}"
    end
    expect(cases.pluck("admitted")).to include(true, false)
  end

  cases.each do |example|
    flags = example.except("admitted").select { |_key, value| value }.keys.join(", ")

    it "#{example.fetch('admitted') ? 'launches' : 'refuses'} for #{flags.presence || 'no flags'}" do
      credential = credential_for(example)
      arguments = {
        credential: credential.id,
        host: example.fetch("input_valid") ? "app.example.com" : "bad host",
        user: "deploy",
        command: example.fetch("risky") ? "rm -rf /tmp/model-probe" : "uptime",
        port: nil,
        allow_unconstrained_host: example.fetch("allow_unconstrained"),
        allow_risky_command: example.fetch("allow_risky")
      }
      context = context_for(example, arguments)
      allow(runner).to receive(:call).and_return(
        CredentialStore::SshRunner::Result.new(stdout: "ok\n", stderr: "", status: 0)
      )

      launched = begin
        CredentialStore::SshExec.call(context:, **arguments)
        true
      rescue CredentialStore::Broker::Error, CredentialStore::SshExec::Error
        false
      end

      expect(launched).to eq(example.fetch("admitted"))
      expect(runner).to have_received(:call).exactly(example.fetch("admitted") ? 1 : 0).times
    end
  end
end
