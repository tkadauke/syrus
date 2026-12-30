require_relative "kube_api_stubs"

module KubeToolExamples
  include KubeApiStubs

  def cluster_chat(user: Factories.user(admin: true), **attributes)
    ChatSession.create!(user:, **attributes)
  end

  def cluster_coworker(owner, handle)
    Coworkers::Coworker.create!(owner_user: owner, name: "Gilfoyle", handle:,
      workspace_repo: "https://github.com/example/workspace.git")
  end

  def kube_credential(user:, payload:, **attributes)
    CredentialStore::Credential.create!({
      name: "kubeconfig-#{SecureRandom.hex(4)}", credential_type: K8sCluster::ClusterCredential::CREDENTIAL_TYPE,
      scope_type: "instance", created_by: user, owner_user: user, payload:,
      safe_metadata: {}, target_constraints: {}, allowed_surfaces: %w[admin workflow chat],
      allowed_tools: K8sCluster::ClusterCredential::ALLOWED_TOOLS, last_rotated_at: 1.hour.ago
    }.merge(attributes))
  end

  def cluster_team(name, member)
    Team.create!(name:).tap { |team| team.team_memberships.create!(user: member, role: "member") }
  end

  def capture_cluster_audits
    entries = []
    allow(Rails.logger).to receive(:info).and_wrap_original do |original, *args, &block|
      message = args.first.to_s
      if message.start_with?("[K8sCluster::AgenticAudit] ")
        entries << JSON.parse(message.split(" ", 2).last, symbolize_names: true)
      end
      original.call(*args, &block)
    end
    entries
  end

  def expect_tool_error(response, error_class)
    expect(response.error?).to be(true)
    # MCP returns prose only. Check the audited exception type and that the
    # caller receives its diagnostic, independent of the wording.
    diagnostic = response.content.first.fetch(:text).delete_prefix("Error: ")
    expect(diagnostic).to be_present
    expect(audits).to include(hash_including(outcome: "error", error: "#{error_class}: #{diagnostic}"))
  end

  def stub_resource_list(path, name, **fields)
    stub_kube_get("#{cluster.api_server_url}/#{path}", { items: [ { metadata: { name:, namespace: "default" }, **fields } ] })
  end

  def stub_resource_patch(path, original)
    url = "#{cluster.api_server_url}/#{path}"
    stub_kube_get(url, original)
    stub_request(:patch, url).to_return do |request|
      { headers: { "Content-Type" => "application/json" }, body: original.deep_stringify_keys.deep_merge(JSON.parse(request.body)).to_json }
    end
  end
end
