require "rails_helper"

RSpec.describe "API: /api/v1/app/credential_store/credentials", type: :request do
  let_it_be(:admin) { Factories.user(admin: true) }
  let(:operator) { Factories.user(admin: false, email_address: "operator@example.com") }
  let(:other_user) { Factories.user(admin: false, email_address: "other@example.com") }
  let(:repository) { Factories.repository(user: operator, owner: "acme", name: "widgets") }
  let(:team) do
    Team.create!(name: "Deployers").tap do |created|
      created.team_memberships.create!(user: operator, role: "owner")
    end
  end

  def parse_body = JSON.parse(response.body)

  def create_credential(**attrs)
    CredentialStore::Credential.create!({
      name: "Deploy token",
      credential_type: "credential_store.generic",
      scope_type: "user",
      scope_id: operator.id,
      created_by: admin,
      owner_user: operator,
      payload: "secret-token",
      safe_metadata: { "host" => "github.com", "username" => "deploy-bot" },
      target_constraints: { "allowed_hosts" => [ "github.com" ] },
      allowed_surfaces: [ "workflow" ],
      allowed_tools: [ "git.push" ],
      last_rotated_at: 1.hour.ago
    }.merge(attrs))
  end

  it "lists only visible credentials and never returns payload material" do
    visible = create_credential(scope_type: "user", scope_id: operator.id, payload: "visible-secret")
    hidden = create_credential(scope_type: "user", scope_id: other_user.id, owner_user: other_user, payload: "hidden-secret")
    CredentialStore::CredentialAccessEvent.record!(
      credential: visible,
      user: operator,
      surface: "workflow",
      action: "use",
      result: "allowed",
      purpose: "deploy"
    )

    sign_in_as(operator)
    get "/api/v1/app/credential_store/credentials"

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body.fetch("credentials").map { |credential| credential.fetch("id") }).to eq([ visible.id ])
    expect(body.dig("credentials", 0, "last_access")).to include(
      "action" => "use",
      "surface" => "workflow",
      "result" => "allowed"
    )
    expect(response.body).not_to include("visible-secret")
    expect(response.body).not_to include("hidden-secret")
    expect(body.dig("credentials", 0)).not_to have_key("payload")
    expect(hidden.reload.payload).to eq("hidden-secret")
  end

  it "serves the management page and sidebar entry outside the admin-only route" do
    sign_in_as(operator)

    get "/credential_store"
    expect(response).to have_http_status(:ok)

    get "/api/v1/app/sidebar_pages"
    expect(response).to have_http_status(:ok)
    page = parse_body.fetch("pages").find { |entry| entry.fetch("id") == "credential_store.credentials" }
    expect(page).to include(
      "path" => "/credential_store",
      "component" => "credential_store/CredentialStoreAdmin",
      "icon" => "lock"
    )
  end

  it "batches scope labels and last access metadata when listing credentials" do
    sign_in_as(operator)
    credentials = []
    measure = lambda do |additional|
      additional.times do
        credential = create_credential(name: "Repo token #{credentials.size}", scope_type: "repository", scope_id: repository.id)
        credentials << credential
        CredentialStore::CredentialAccessEvent.record!(credential:, user: operator, surface: "workflow", action: "use", result: "allowed")
      end

      queries = capture_sql { get "/api/v1/app/credential_store/credentials" }
      expect(response).to have_http_status(:ok)
      rows = parse_body.fetch("credentials")
      expect(rows.pluck("id")).to match_array(credentials.map(&:id))
      expect(rows).to all(include("scope_label" => be_present, "last_access" => include("action" => "use")))
      %w[credential_store_credential_access_events repositories].map do |table|
        queries.count { |sql| sql.match?(/FROM ["`]?#{table}\b/i) }
      end
    end

    baseline = measure.call(1)
    expect(measure.call(5)).to eq(baseline)
  end

  it "does not return payload material from show" do
    credential = create_credential(payload: "show-secret")

    sign_in_as(operator)
    get "/api/v1/app/credential_store/credentials/#{credential.id}"

    expect(response).to have_http_status(:ok)
    expect(parse_body.dig("credential", "id")).to eq(credential.id)
    expect(parse_body.fetch("credential")).not_to have_key("payload")
    expect(parse_body).not_to have_key("options")
    expect(response.body).not_to include("show-secret")
  end

  it "supports conditional index requests with an ETag" do
    create_credential
    sign_in_as(operator)

    get "/api/v1/app/credential_store/credentials"
    etag = response.headers.fetch("ETag")
    get "/api/v1/app/credential_store/credentials", headers: { "If-None-Match" => etag }

    expect(response).to have_http_status(:not_modified)
    expect(response.body).to be_empty
  end

  it "probes, previews, and explicitly confirms SSH host keys without auditing key material" do
    credential = create_credential(credential_type: "ssh_private_key", safe_metadata: { "host" => "example.test", "username" => "deploy" })
    key_data = "AAAAC3NzaC1lZDI1NTE5AAAAIGtra2tra2tra2tra2tra2tra2tra2tra2tra2tra2tr"
    CredentialStore::SshHostKeyEnrollment.runner = ->(**) { CredentialStore::SshRunner::Result.new(stdout: "example.test ssh-ed25519 #{key_data}\n", stderr: "", status: 0) }
    sign_in_as(operator)

    post "/api/v1/app/credential_store/ssh_host_keys/probe", params: { enrollment: { credential_id: credential.id, host: "example.test", port: 22 } }
    expect(response).to have_http_status(:ok)
    enrollment = parse_body.fetch("enrollment")
    expect(enrollment).to include("key_type" => "ssh-ed25519", "known_host" => "example.test ssh-ed25519 #{key_data}")
    expect(credential.reload.safe_metadata).not_to have_key("known_host")

    post "/api/v1/app/credential_store/ssh_host_keys/confirm", params: { enrollment: { credential_id: credential.id, host: "example.test", port: 22, known_host: enrollment.fetch("known_host") } }
    expect(response).to have_http_status(:ok)
    expect(credential.reload.safe_metadata).to include("known_host" => enrollment.fetch("known_host"), "fingerprint" => enrollment.fetch("fingerprint"))
    expect(CredentialStore::CredentialAccessEvent.last.metadata).to include("operation" => "ssh_host_key_enrollment", "fingerprint" => enrollment.fetch("fingerprint"))
    expect(CredentialStore::CredentialAccessEvent.last.metadata.to_json).not_to include(key_data)
  ensure
    CredentialStore::SshHostKeyEnrollment.runner = nil
  end

  it "validates manual host keys and denies enrollment for an unmanaged scope" do
    key_data = "AAAAC3NzaC1lZDI1NTE5AAAAIGtra2tra2tra2tra2tra2tra2tra2tra2tra2tra2tr"
    sign_in_as(operator)
    post "/api/v1/app/credential_store/ssh_host_keys/inspect", params: { enrollment: { scope_type: "user", scope_id: operator.id, host: "example.test", port: 22, known_host: "example.test ssh-ed25519 #{key_data}" } }
    expect(response).to have_http_status(:ok)

    post "/api/v1/app/credential_store/ssh_host_keys/inspect", params: { enrollment: { scope_type: "user", scope_id: other_user.id, host: "example.test", port: 22, known_host: "example.test ssh-ed25519 #{key_data}" } }
    expect(response).to have_http_status(:forbidden)
    expect(CredentialStore::CredentialAccessEvent.last).to have_attributes(result: "denied", denial_reason: "not authorized to enroll an SSH host key")
  end

  it "authorizes user-scoped credentials to the referenced user or an admin" do
    sign_in_as(operator)

    post "/api/v1/app/credential_store/credentials", params: {
      credential: credential_params(scope_type: "user", scope_id: operator.id, payload: "mine")
    }
    expect(response).to have_http_status(:created)

    post "/api/v1/app/credential_store/credentials", params: {
      credential: credential_params(scope_type: "user", scope_id: other_user.id, payload: "theirs")
    }
    expect(response).to have_http_status(:forbidden)

    sign_in_as(admin)
    post "/api/v1/app/credential_store/credentials", params: {
      credential: credential_params(scope_type: "user", scope_id: other_user.id, payload: "admin-created")
    }
    expect(response).to have_http_status(:created)
  end

  it "authorizes repository-scoped credentials to repository admins" do
    reader = Factories.user(admin: false, email_address: "reader@example.com")
    repository.repository_memberships.create!(user: reader, role: "read")

    sign_in_as(reader)
    post "/api/v1/app/credential_store/credentials", params: {
      credential: credential_params(scope_type: "repository", scope_id: repository.id, payload: "reader-secret")
    }
    expect(response).to have_http_status(:forbidden)

    sign_in_as(operator)
    post "/api/v1/app/credential_store/credentials", params: {
      credential: credential_params(scope_type: "repository", scope_id: repository.id, payload: "repo-secret")
    }
    expect(response).to have_http_status(:created)
  end

  it "authorizes team-scoped credentials to team owners" do
    member = Factories.user(admin: false, email_address: "member@example.com")
    team.team_memberships.create!(user: member, role: "member")

    sign_in_as(member)
    post "/api/v1/app/credential_store/credentials", params: {
      credential: credential_params(scope_type: "team", scope_id: team.id, payload: "member-secret")
    }
    expect(response).to have_http_status(:forbidden)

    sign_in_as(operator)
    post "/api/v1/app/credential_store/credentials", params: {
      credential: credential_params(scope_type: "team", scope_id: team.id, payload: "team-secret")
    }
    expect(response).to have_http_status(:created)
  end

  it "authorizes instance-scoped credentials to global admins only" do
    sign_in_as(operator)
    get "/api/v1/app/credential_store/credentials"
    expect(parse_body.dig("options", "scopes").map { |scope| scope.fetch("value") }).not_to include("instance")

    post "/api/v1/app/credential_store/credentials", params: {
      credential: credential_params(scope_type: "instance", scope_id: nil, payload: "instance-secret")
    }
    expect(response).to have_http_status(:forbidden)

    sign_in_as(admin)
    get "/api/v1/app/credential_store/credentials"
    expect(parse_body.dig("options", "scopes").map { |scope| scope.fetch("value") }).to include("instance")

    post "/api/v1/app/credential_store/credentials", params: {
      credential: credential_params(scope_type: "instance", scope_id: nil, payload: "instance-secret")
    }
    expect(response).to have_http_status(:created)
  end

  it "rotates and revokes without displaying old or new payloads" do
    credential = create_credential(payload: "old-secret")

    sign_in_as(operator)
    post "/api/v1/app/credential_store/credentials/#{credential.id}/rotate", params: {
      credential: { payload: "new-secret" }
    }

    expect(response).to have_http_status(:ok)
    expect(credential.reload.payload).to eq("new-secret")
    expect(parse_body).to include("v", "credential", "message")
    expect(parse_body.fetch("credential")).not_to have_key("payload")
    expect(response.body).not_to include("old-secret")
    expect(response.body).not_to include("new-secret")

    post "/api/v1/app/credential_store/credentials/#{credential.id}/revoke"

    expect(response).to have_http_status(:ok)
    expect(credential.reload).to be_revoked
    expect(parse_body.fetch("credential")).to include("id" => credential.id, "revoked_at" => a_string_matching(/\A\d{4}-/))
    expect(parse_body).to include("v", "credential", "message")
    expect(parse_body.fetch("credential")).not_to have_key("payload")
    expect(response.body).not_to include("old-secret", "new-secret")
  end

  it "audits credential creation and privilege-affecting updates without payload material" do
    sign_in_as(operator)
    post "/api/v1/app/credential_store/credentials", params: {
      credential: credential_params(scope_type: "repository", scope_id: repository.id, payload: "created-secret")
    }

    credential = CredentialStore::Credential.order(:id).last
    created = CredentialStore::CredentialAccessEvent.last
    expect(created).to have_attributes(action: "create", result: "allowed", user: operator)
    expect(created.metadata).to include("before" => nil, "payload_replaced" => true)
    expect(created.metadata.to_json).not_to include("created-secret")

    patch "/api/v1/app/credential_store/credentials/#{credential.id}", params: {
      credential: credential_params(scope_type: "repository", scope_id: repository.id, payload: "").merge(
        allowed_tools: [ "git.push", "deploy.push" ],
        target_constraints: { allowed_hosts: [ "github.com", "api.example.com" ] }
      )
    }

    expect(response).to have_http_status(:ok)
    updated = CredentialStore::CredentialAccessEvent.last
    expect(updated).to have_attributes(action: "update", result: "allowed", user: operator)
    expect(updated.metadata.dig("before", "allowed_tools")).to eq([ "git.push" ])
    expect(updated.metadata.dig("after", "allowed_tools")).to eq([ "git.push", "deploy.push" ])
    expect(updated.metadata).to include("payload_replaced" => false)
  end

  it "limits invariant grants to credential managers and retains the existing scope" do
    credential = create_credential(credential_type: "mysql_db_browser.connection", allowed_tools: [ "mysql_db_browser_admin" ])
    path = "/api/v1/app/credential_store/credentials/#{credential.id}"
    sign_in_as(other_user)
    patch path, params: { credential: { invariant_access: "preview" } }, as: :json
    expect(response).to have_http_status(:not_found)
    expect(credential.reload.allowed_tools).to eq([ "mysql_db_browser_admin" ])

    sign_in_as(operator)
    patch path, params: { credential: { invariant_access: "preview" } }, as: :json
    expect(response).to have_http_status(:ok)
    expect(credential.reload).to have_attributes(scope_id: operator.id, scope_type: "user",
      allowed_tools: %w[mysql_db_browser_admin data_invariants])
  end

  it "refuses to edit allowed tools for a plugin-managed credential" do
    credential = create_credential(
      credential_type: "k8s_cluster.kubeconfig",
      allowed_tools: [ "k8s_cluster.exec" ]
    )
    sign_in_as(operator)

    patch "/api/v1/app/credential_store/credentials/#{credential.id}", params: {
      credential: { allowed_tools: [ "credential.exec" ] }
    }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("managed_credential_allowed_tools")
    expect(credential.reload.allowed_tools).to eq([ "k8s_cluster.exec" ])

    patch "/api/v1/app/credential_store/credentials/#{credential.id}", params: {
      credential: { credential_type: "credential_store.generic", allowed_tools: [ "credential.exec" ] }
    }

    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("managed_credential_type")
    expect(credential.reload.credential_type).to eq("k8s_cluster.kubeconfig")
  end

  it "creates plugin-managed credentials only without raw wrapper grants" do
    sign_in_as(operator)

    post "/api/v1/app/credential_store/credentials", params: {
      credential: credential_params(
        scope_type: "user",
        scope_id: operator.id,
        payload: "managed-secret"
      ).merge(name: "Managed without wrapper field", credential_type: "k8s_cluster.kubeconfig").except(:allowed_tools)
    }
    expect(response).to have_http_status(:created)
    expect(parse_body.dig("credential", "allowed_tools")).to eq([])

    post "/api/v1/app/credential_store/credentials", params: {
      credential: credential_params(
        scope_type: "user",
        scope_id: operator.id,
        payload: "managed-secret"
      ).merge(name: "Managed with empty wrappers", credential_type: "k8s_cluster.kubeconfig", allowed_tools: [])
    }, as: :json
    expect(response).to have_http_status(:created)

    post "/api/v1/app/credential_store/credentials", params: {
      credential: credential_params(
        scope_type: "user",
        scope_id: operator.id,
        payload: "managed-secret"
      ).merge(name: "Managed with raw wrapper", credential_type: "k8s_cluster.kubeconfig", allowed_tools: [ "credential.exec" ])
    }
    expect(response).to have_http_status(:unprocessable_content)
    expect(parse_body.dig("error", "code")).to eq("managed_credential_allowed_tools")
  end

  it "does not allow an operator to move an editable credential into an unauthorized scope" do
    credential = create_credential(scope_type: "user", scope_id: operator.id)

    sign_in_as(operator)
    patch "/api/v1/app/credential_store/credentials/#{credential.id}", params: {
      credential: credential_params(scope_type: "instance", scope_id: nil, payload: "")
    }

    expect(response).to have_http_status(:forbidden)
    expect(credential.reload.scope_type).to eq("user")
  end

  it "exposes default and enabled plugin credential type names only" do
    PluginRecord.find_by!(name: "k8s_cluster").update!(enabled: false)
    sign_in_as(admin)

    get "/api/v1/app/credential_store/credentials"
    names = parse_body.dig("options", "credential_types").map { |entry| entry.fetch("name") }
    expect(names).to include("credential_store.generic")
    expect(names).not_to include("k8s_cluster.kubeconfig")

    PluginRecord.find_by!(name: "k8s_cluster").update!(enabled: true)
    get "/api/v1/app/credential_store/credentials"
    names = parse_body.dig("options", "credential_types").map { |entry| entry.fetch("name") }
    expect(names).to include("k8s_cluster.kubeconfig")
  end

  it "reports inferred typed consumers separately from explicit wrapper grants" do
    credential = create_credential(
      credential_type: "ssh_private_key",
      allowed_tools: [ "credential.ssh-agent", "ha.core.info", "credential_store_stale" ]
    )
    sign_in_as(admin)

    get "/api/v1/app/credential_store/credentials"

    row = parse_body.fetch("credentials").find { |candidate| candidate.fetch("id") == credential.id }
    expect(row).to include(
      "effective_typed_consumers" => include("credential_store_ssh_exec"),
      "explicit_wrapper_grants" => [ "credential.ssh-agent" ]
    )
    registry = CredentialStore::ConsumerRegistry
    expect(row.fetch("effective_typed_consumers")).to match_array(registry.typed_for("ssh_private_key").map(&:name))
    wrappers = parse_body.dig("options", "credential_wrappers").pluck("name")
    expect(wrappers).to include("credential.exec", "credential.ssh-agent")
    expect(wrappers).to match_array(registry.consumers.values.select { |consumer| consumer.kind == :raw_wrapper }.map(&:name))
  end

  it "returns plugin_disabled when the credential store plugin is disabled" do
    PluginRecord.find_by!(name: "credential_store").update!(enabled: false)

    sign_in_as(admin)
    get "/api/v1/app/credential_store/credentials"

    expect(response).to have_http_status(:not_found)
    expect(parse_body.dig("error", "code")).to eq("plugin_disabled")
  ensure
    PluginRecord.find_by(name: "credential_store")&.update!(enabled: true)
  end

  it "issues metadata-only broker leases through runtime CLI authentication" do
    job = Factories.job_with_run(user: operator, repository: repository, run_attrs: { state: "running" })
    run = job.runs.first
    credential = create_credential(
      scope_type: "repository",
      scope_id: repository.id,
      credential_type: "credential_store.url_token",
      payload: "lease-secret-token",
      allowed_surfaces: [ "workflow" ],
      allowed_tools: [ "deploy.push" ],
      target_constraints: { "allowed_hosts" => [ "api.example.com" ] }
    )
    token = McpInvocationContext.issue_for_app_run(run, expires_in: 5.minutes)

    post "/api/v1/app/credential_store/leases",
      params: {
        lease: {
          credential: credential.name,
          type: "credential_store.url_token",
          purpose: "deploy",
          tool_name: "deploy.push",
          target: { host: "api.example.com" },
          expires_in: 30
        }
      },
      headers: { "Authorization" => "Bearer #{token}" }

    expect(response).to have_http_status(:ok)
    body = parse_body.fetch("lease")
    expect(body).to include(
      "credential_id" => credential.id,
      "credential_name" => credential.name,
      "credential_type" => "credential_store.url_token",
      "purpose" => "deploy",
      "tool_name" => "deploy.push",
      "safe_metadata" => include("host" => "github.com")
    )
    expect(body).to include("lease_id", "issued_at", "expires_at")
    expect(response.body).not_to include("lease-secret-token")
    expect(body).not_to have_key("payload")
    expect(CredentialStore::CredentialAccessEvent.last).to have_attributes(
      credential: credential,
      user: operator,
      repository: repository,
      job: job,
      workflow: run.workflow,
      run: run,
      surface: "workflow",
      action: "lease",
      result: "allowed"
    )
  end

  it "rejects credential leases without runtime CLI authentication" do
    credential = create_credential

    sign_in_as(operator)
    post "/api/v1/app/credential_store/leases", params: {
      lease: {
        credential: credential.name,
        type: "credential_store.generic",
        purpose: "deploy"
      }
    }

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
    expect(credential.access_events).to be_empty
  end

  it "returns authorization failures from broker lease requests without payload material" do
    job = Factories.job_with_run(user: operator, repository: repository, run_attrs: { state: "running" })
    credential = create_credential(
      scope_type: "repository",
      scope_id: repository.id,
      credential_type: "credential_store.url_token",
      payload: "forbidden-secret-token",
      allowed_surfaces: [ "workflow" ],
      allowed_tools: [ "deploy.pull" ]
    )
    token = McpInvocationContext.issue_for_app_run(job.runs.first, expires_in: 5.minutes)

    post "/api/v1/app/credential_store/leases",
      params: {
        lease: {
          credential: credential.id,
          type: "credential_store.url_token",
          purpose: "deploy",
          tool_name: "deploy.push"
        }
      },
      headers: { "Authorization" => "Bearer #{token}" }

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
    expect(response.body).not_to include("forbidden-secret-token")
    expect(CredentialStore::CredentialAccessEvent.last).to have_attributes(
      credential: credential,
      result: "denied",
      denial_reason: "tool not allowed"
    )
  end

  it "returns plugin_disabled for credential lease requests when disabled" do
    PluginRecord.find_by!(name: "credential_store").update!(enabled: false)
    job = Factories.job_with_run(user: operator, repository: repository, run_attrs: { state: "running" })
    token = McpInvocationContext.issue_for_app_run(job.runs.first, expires_in: 5.minutes)

    post "/api/v1/app/credential_store/leases",
      params: {
        lease: {
          credential: "missing",
          type: "credential_store.generic",
          purpose: "deploy"
        }
      },
      headers: { "Authorization" => "Bearer #{token}" }

    expect(response).to have_http_status(:not_found)
    expect(parse_body.dig("error", "code")).to eq("plugin_disabled")
  ensure
    PluginRecord.find_by(name: "credential_store")&.update!(enabled: true)
  end

  it "issues generic exec material only through runtime CLI authentication" do
    job = Factories.job_with_run(user: operator, repository: repository, run_attrs: { state: "running" })
    run = job.runs.first
    credential = create_credential(
      scope_type: "repository",
      scope_id: repository.id,
      credential_type: "credential_store.url_token",
      payload: "exec-secret-token",
      allowed_surfaces: [ "workflow" ],
      allowed_tools: [ "credential.exec" ],
      target_constraints: { "allowed_hosts" => [ "api.example.com" ] }
    )
    token = McpInvocationContext.issue_for_app_run(run, expires_in: 5.minutes)

    post "/api/v1/app/credential_store/exec_material",
      params: {
        credential_exec: {
          credential: credential.name,
          type: "credential_store.url_token",
          purpose: "deploy",
          tool_name: "credential.exec",
          target: { host: "api.example.com" },
          expires_in: 30
        }
      },
      headers: { "Authorization" => "Bearer #{token}" }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body.fetch("lease")).to include(
      "credential_id" => credential.id,
      "credential_name" => credential.name,
      "credential_type" => "credential_store.url_token",
      "purpose" => "deploy",
      "tool_name" => "credential.exec"
    )
    expect(body.fetch("lease")).not_to have_key("payload")
    expect(body.fetch("material")).to eq("payload" => "exec-secret-token")
    expect(CredentialStore::CredentialAccessEvent.last).to have_attributes(
      credential: credential,
      user: operator,
      repository: repository,
      job: job,
      workflow: run.workflow,
      run: run,
      surface: "workflow",
      action: "lease",
      tool_name: "credential.exec",
      result: "allowed"
    )
  end

  it "rejects generic exec material requests without runtime CLI authentication" do
    credential = create_credential(payload: "exec-secret-token")

    sign_in_as(operator)
    post "/api/v1/app/credential_store/exec_material", params: {
      credential_exec: {
        credential: credential.name,
        type: "credential_store.generic",
        tool_name: "credential.exec"
      }
    }

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
    expect(credential.access_events).to be_empty
    expect(response.body).not_to include("exec-secret-token")
  end

  it "rejects generic exec material unless the credential explicitly allows credential.exec" do
    job = Factories.job_with_run(user: operator, repository: repository, run_attrs: { state: "running" })
    credential = create_credential(
      scope_type: "repository",
      scope_id: repository.id,
      credential_type: "credential_store.url_token",
      payload: "exec-secret-token",
      allowed_surfaces: [ "workflow" ],
      allowed_tools: [ "git.push" ]
    )
    token = McpInvocationContext.issue_for_app_run(job.runs.first, expires_in: 5.minutes)

    post "/api/v1/app/credential_store/exec_material",
      params: {
        credential_exec: {
          credential: credential.name,
          type: "credential_store.url_token",
          tool_name: "git.push"
        }
      },
      headers: { "Authorization" => "Bearer #{token}" }

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
    expect(response.body).not_to include("exec-secret-token")
    expect(CredentialStore::CredentialAccessEvent.last).to have_attributes(
      credential: credential,
      result: "denied",
      denial_reason: "raw-wrapper opt-in missing",
      tool_name: "credential.exec"
    )
  end

  # NY55 (operator decision A): a wrapper command may run longer than its
  # two-minute lease. Its completion audit is still accepted afterwards --
  # once, from the same runtime context, tool and credential -- instead of
  # being refused, which left long commands unaudited and failed the CLI.
  it "accepts a completion audit after the lease expired, still only once" do
    job = Factories.job_with_run(user: operator, repository: repository, run_attrs: { state: "running" })
    credential = create_credential(
      scope_type: "repository", scope_id: repository.id, credential_type: "credential_store.url_token",
      payload: "exec-secret-token", allowed_surfaces: [ "workflow" ], allowed_tools: [ "credential.exec" ]
    )
    token = McpInvocationContext.issue_for_app_run(job.runs.first, expires_in: 30.minutes)
    post "/api/v1/app/credential_store/exec_material",
      params: { credential_exec: { credential: credential.name, type: credential.credential_type, purpose: "deploy", target: { host: "github.com" } } },
      headers: { "Authorization" => "Bearer #{token}" }
    lease_id = parse_body.dig("lease", "lease_id")

    travel 10.minutes
    audit = ->(status) {
      post "/api/v1/app/credential_store/exec/audit",
        params: { credential_exec_audit: { credential: credential.name, lease_id: lease_id, tool_name: "credential.exec", exit_status: status, duration_ms: 600_000, mode: "env-var" } },
        headers: { "Authorization" => "Bearer #{token}" }
    }

    audit.call(0)
    expect(response).to have_http_status(:no_content)
    expect(CredentialStore::CredentialAccessEvent.last).to have_attributes(action: "use", result: "allowed", credential: credential)

    audit.call(0)
    expect(response).to have_http_status(:unprocessable_content)
  end

  it "records generic exec completion audits with materialization mode" do
    job = Factories.job_with_run(user: operator, repository: repository, run_attrs: { state: "running" })
    credential = create_credential(
      scope_type: "repository",
      scope_id: repository.id,
      credential_type: "credential_store.url_token",
      payload: "exec-secret-token",
      allowed_surfaces: [ "workflow" ],
      allowed_tools: [ "credential.exec" ]
    )
    token = McpInvocationContext.issue_for_app_run(job.runs.first, expires_in: 5.minutes)

    post "/api/v1/app/credential_store/exec_material",
      params: { credential_exec: {
        credential: credential.name, type: credential.credential_type, purpose: "deploy",
        target: { host: "github.com" }
      } },
      headers: { "Authorization" => "Bearer #{token}" }
    lease_id = parse_body.dig("lease", "lease_id")

    post "/api/v1/app/credential_store/exec/audit",
      params: {
        credential_exec_audit: {
          credential: credential.name,
          lease_id: lease_id,
          purpose: "deploy",
          tool_name: "credential.exec",
          exit_status: 37,
          duration_ms: 1234,
          mode: "file-env"
        }
      },
      headers: { "Authorization" => "Bearer #{token}" }

    expect(response).to have_http_status(:no_content)
    expect(CredentialStore::CredentialAccessEvent.last).to have_attributes(
      credential: credential,
      result: "failed",
      action: "use",
      tool_name: "credential.exec",
      metadata: include(
        "lease_id" => lease_id,
        "exit_status" => 37,
        "duration_ms" => 1234,
        "mode" => "file-env"
      )
    )

    post "/api/v1/app/credential_store/exec/audit",
      params: {
        credential_exec_audit: {
          credential: credential.name, lease_id: lease_id,
          tool_name: "credential.exec", exit_status: 0
        }
      },
      headers: { "Authorization" => "Bearer #{token}" }

    expect(response).to have_http_status(:unprocessable_content)
    expect(CredentialStore::CredentialAccessEvent.where(completion_of_event_id: CredentialStore::CredentialAccessEvent.find_by!(lease_id: lease_id).id).count).to eq(1)
  end

  it "attributes completion to the leased credential after name-based rotation" do
    job = Factories.job_with_run(user: operator, repository: repository, run_attrs: { state: "running" })
    leased = create_credential(
      scope_type: "repository",
      scope_id: repository.id,
      credential_type: "credential_store.url_token",
      allowed_surfaces: [ "workflow" ],
      allowed_tools: [ "credential.exec" ]
    )
    token = McpInvocationContext.issue_for_app_run(job.runs.first, expires_in: 5.minutes)
    post "/api/v1/app/credential_store/exec_material",
      params: { credential_exec: {
        credential: leased.name, type: leased.credential_type, purpose: "deploy",
        target: { host: "github.com" }
      } },
      headers: { "Authorization" => "Bearer #{token}" }
    lease_id = parse_body.dig("lease", "lease_id")

    leased.update!(revoked_at: Time.current)
    replacement = create_credential(
      scope_type: "repository",
      scope_id: repository.id,
      credential_type: "credential_store.url_token",
      allowed_surfaces: [ "workflow" ],
      allowed_tools: [ "credential.exec" ]
    )
    post "/api/v1/app/credential_store/exec/audit",
      params: {
        credential_exec_audit: {
          credential: leased.name,
          lease_id: lease_id,
          tool_name: "credential.exec",
          exit_status: 0,
          duration_ms: 1234,
          mode: "env-var"
        }
      },
      headers: { "Authorization" => "Bearer #{token}" }

    expect(response).to have_http_status(:no_content)
    expect(CredentialStore::CredentialAccessEvent.last).to have_attributes(
      credential: leased,
      action: "use",
      result: "allowed"
    )
    expect(CredentialStore::CredentialAccessEvent.where(credential: replacement)).to be_empty
  end

  it "issues SSH agent material only through runtime CLI authentication without writing payload into lease metadata" do
    job = Factories.job_with_run(user: operator, repository: repository, run_attrs: { state: "running" })
    run = job.runs.first
    private_key = "-----BEGIN OPENSSH PRIVATE KEY-----\nssh-agent-secret\n-----END OPENSSH PRIVATE KEY-----\n"
    credential = create_credential(
      name: "homeassistant-ssh",
      scope_type: "repository",
      scope_id: repository.id,
      credential_type: "ssh_private_key",
      payload: { private_key: private_key, passphrase: "ssh-passphrase" }.to_json,
      allowed_surfaces: [ "workflow" ],
      allowed_tools: [ "credential.ssh-agent" ],
      target_constraints: {}
    )
    token = McpInvocationContext.issue_for_app_run(run, expires_in: 5.minutes)

    post "/api/v1/app/credential_store/ssh_agent",
      params: {
        ssh_agent: {
          credential: credential.name,
          purpose: "deploy",
          tool_name: "credential.ssh-agent"
        }
      },
      headers: { "Authorization" => "Bearer #{token}" }

    expect(response).to have_http_status(:ok)
    body = parse_body
    expect(body.fetch("lease")).to include(
      "credential_id" => credential.id,
      "credential_name" => credential.name,
      "credential_type" => "ssh_private_key",
      "purpose" => "deploy",
      "tool_name" => "credential.ssh-agent"
    )
    expect(body.fetch("lease")).not_to have_key("payload")
    expect(body.fetch("ssh_key")).to include(
      "private_key" => private_key,
      "passphrase" => "ssh-passphrase"
    )
    expect(CredentialStore::CredentialAccessEvent.last).to have_attributes(
      credential: credential,
      user: operator,
      repository: repository,
      job: job,
      workflow: run.workflow,
      run: run,
      surface: "workflow",
      action: "lease",
      tool_name: "credential.ssh-agent",
      result: "allowed"
    )
  end

  it "rejects SSH agent material requests without runtime CLI authentication" do
    credential = create_credential(credential_type: "ssh_private_key", payload: "private-key")

    sign_in_as(operator)
    post "/api/v1/app/credential_store/ssh_agent", params: {
      ssh_agent: {
        credential: credential.name,
        tool_name: "credential.ssh-agent"
      }
    }

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
    expect(credential.access_events).to be_empty
  end

  it "rejects SSH agent material unless the credential explicitly allows credential.ssh-agent" do
    job = Factories.job_with_run(user: operator, repository: repository, run_attrs: { state: "running" })
    credential = create_credential(
      scope_type: "repository",
      scope_id: repository.id,
      credential_type: "ssh_private_key",
      payload: "private-key",
      allowed_surfaces: [ "workflow" ],
      allowed_tools: [ "git.push" ]
    )
    token = McpInvocationContext.issue_for_app_run(job.runs.first, expires_in: 5.minutes)

    post "/api/v1/app/credential_store/ssh_agent",
      params: {
        ssh_agent: {
          credential: credential.name,
          tool_name: "git.push"
        }
      },
      headers: { "Authorization" => "Bearer #{token}" }

    expect(response).to have_http_status(:forbidden)
    expect(parse_body.dig("error", "code")).to eq("forbidden")
    expect(response.body).not_to include("private-key")
    expect(CredentialStore::CredentialAccessEvent.last).to have_attributes(
      credential: credential,
      result: "denied",
      denial_reason: "raw-wrapper opt-in missing",
      tool_name: "credential.ssh-agent"
    )
  end

  it "records SSH agent completion audits with exit status and duration metadata" do
    job = Factories.job_with_run(user: operator, repository: repository, run_attrs: { state: "running" })
    credential = create_credential(
      scope_type: "repository",
      scope_id: repository.id,
      credential_type: "ssh_private_key",
      payload: "private-key",
      allowed_surfaces: [ "workflow" ],
      allowed_tools: [ "credential.ssh-agent" ]
    )
    token = McpInvocationContext.issue_for_app_run(job.runs.first, expires_in: 5.minutes)

    post "/api/v1/app/credential_store/ssh_agent",
      params: { ssh_agent: {
        credential: credential.name, purpose: "deploy", target: { host: "github.com" }
      } },
      headers: { "Authorization" => "Bearer #{token}" }
    lease_id = parse_body.dig("lease", "lease_id")

    post "/api/v1/app/credential_store/ssh_agent/audit",
      params: {
        ssh_agent_audit: {
          credential: credential.name,
          lease_id: lease_id,
          purpose: "deploy",
          tool_name: "credential.ssh-agent",
          exit_status: 37,
          duration_ms: 1234
        }
      },
      headers: { "Authorization" => "Bearer #{token}" }

    expect(response).to have_http_status(:no_content)
    expect(CredentialStore::CredentialAccessEvent.last).to have_attributes(
      credential: credential,
      result: "failed",
      action: "use",
      tool_name: "credential.ssh-agent",
      metadata: include(
        "lease_id" => lease_id,
        "exit_status" => 37,
        "duration_ms" => 1234
      )
    )
  end


  it "rejects forged completion audits and malformed tool names with 422" do
    job = Factories.job_with_run(user: operator, repository: repository, run_attrs: { state: "running" })
    credential = create_credential(
      scope_type: "repository", scope_id: repository.id,
      credential_type: "credential_store.url_token", payload: "secret",
      allowed_surfaces: [ "workflow" ], allowed_tools: [ "credential.exec" ]
    )
    token = McpInvocationContext.issue_for_app_run(job.runs.first, expires_in: 5.minutes)

    [
      { lease_id: "invented", tool_name: "credential.exec", exit_status: 0 },
      { lease_id: "invented", tool_name: "Bad Tool", exit_status: 0 },
      { lease_id: "invented", tool_name: "credential.exec", exit_status: "nope" }
    ].each do |audit_attrs|
      post "/api/v1/app/credential_store/exec/audit",
        params: { credential_exec_audit: audit_attrs.merge(credential: credential.name) },
        headers: { "Authorization" => "Bearer #{token}" }

      expect(response).to have_http_status(:unprocessable_content)
    end
    expect(CredentialStore::CredentialAccessEvent.where(action: "use")).to be_empty
  end

  def credential_params(scope_type:, scope_id:, payload:)
    {
      name: "Scoped credential",
      credential_type: "credential_store.generic",
      scope_type: scope_type,
      scope_id: scope_id,
      payload: payload,
      safe_metadata: { host: "github.com" },
      target_constraints: { allowed_hosts: [ "github.com" ] },
      allowed_surfaces: [ "workflow" ],
      allowed_tools: [ "git.push" ]
    }
  end

  def capture_sql
    queries = []
    callback = lambda do |_name, _started, _finished, _id, payload|
      sql = payload[:sql].to_s
      next if payload[:name] == "SCHEMA"
      next if sql.match?(/\A(?:BEGIN|COMMIT|ROLLBACK|SAVEPOINT|RELEASE)/i)

      queries << sql
    end
    ActiveSupport::Notifications.subscribed(callback, "sql.active_record") { yield }
    queries
  end

  it "batches repository and team permissions as Vault picker results grow" do
    sign_in_as(operator)
    params = { account: operator.id, provider: "credential_store.vault", route: "/", selection: [], command: "edit", query: "" }
    ids = []
    measure = lambda do |additional|
      additional.times do
        { "repository" => repository.id, "team" => team.id }.each do |type, id|
          ids << create_credential(name: "Scoped #{ids.size}", scope_type: type, scope_id: id).id.to_s
        end
      end
      queries = capture_sql { post "/api/v1/app/actions/lookup", params: params, as: :json }
      expect(parse_body.fetch("rows").pluck("id")).to match_array(ids)
      queries.count { |sql| sql.match?(/FROM ["`]?((repository|team)_memberships|repositories|teams)\b/i) }
    end

    baseline = measure.call(1)
    expect(measure.call(5)).to be <= baseline
  end

  it "limits Vault Actions to manageable credentials and withdraws revoked rotation targets" do
    own = create_credential
    create_credential(scope_id: other_user.id, owner_user: other_user)
    sign_in_as(operator)
    params = { account: operator.id, provider: "credential_store.vault", route: "/", selection: [], command: "rotate", query: "deploy" }
    post "/api/v1/app/actions/lookup", params: params, as: :json
    expect(parse_body.fetch("rows").sole).to match("type" => "credential", "id" => own.id.to_s,
      "revision" => own.updated_at.iso8601(6), "label" => include(own.name))
    expect(response.body).not_to include("secret-token", "github.com")
    revision = parse_body.fetch("rows").sole.fetch("revision")
    own.update!(name: "Changed", updated_at: 1.minute.from_now)
    post "/api/v1/app/credential_store/credentials/#{own.id}/rotate", params: { revision: revision, credential: { payload: "replacement" } }, as: :json
    expect(response).to have_http_status(:conflict)
    expect(own.reload.payload).to eq("secret-token")
    post "/api/v1/app/credential_store/credentials/#{own.id}/revoke", params: { revision: own.updated_at.iso8601(6) }, as: :json
    expect(response).to have_http_status(:ok)
    expect(own.reload).to be_revoked
    post "/api/v1/app/actions/lookup", params: params, as: :json
    expect(parse_body).to include("rows" => [], "failed" => false)
  end
end
