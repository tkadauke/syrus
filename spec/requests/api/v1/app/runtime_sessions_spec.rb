require "rails_helper"

RSpec.describe "App API runtime sessions", type: :request do
  let_it_be(:user) { Factories.user }
  let_it_be(:repository) { Factories.repository(user: user) }
  let_it_be(:chat_session) { ChatSession.create!(user: user, repository: repository, mode: "coding") }

  before do
    enable_coding_mode!
    register_stub_runtime_provider!
  end

  def build_runtime_session(**attrs)
    RuntimeSession.create!(
      { repository: repository, chat_session: chat_session, workspace_ref: "a", provider_key: "stub", display_name: "Stub", state: "running", primary: true }.merge(attrs)
    )
  end

  def parse_body = JSON.parse(response.body)

  describe "GET /api/v1/app/chats/:chat_id/runtime_sessions" do
    it "lists runtime sessions for the chat" do
      sign_in_as(user)
      session = build_runtime_session

      get "/api/v1/app/chats/#{chat_session.id}/runtime_sessions"

      expect(response).to have_http_status(:ok)
      expect(parse_body["runtime_sessions"].map { |s| s["id"] }).to eq([ session.id ])
    end

    it "includes the current operator's active input lease" do
      sign_in_as(user)
      session = build_runtime_session
      lease = RuntimeControlLease.acquire!(
        runtime_session: session,
        owner: "user",
        owner_ref: "operator:#{user.id}",
        mode: "input",
        reason: "manual check"
      )

      get "/api/v1/app/chats/#{chat_session.id}/runtime_sessions"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("runtime_sessions", 0, "active_user_input_lease", "id")).to eq(lease.id)
    end

    it "404s when Coding Mode is disabled" do
      allow(Feature).to receive(:coding_mode_enabled?).and_return(false)
      sign_in_as(user)

      get "/api/v1/app/chats/#{chat_session.id}/runtime_sessions"

      expect(response).to have_http_status(:not_found)
      expect(parse_body.dig("error", "code")).to eq("feature_disabled")
    end

    it "lists runtime sessions for a planning-mode chat" do
      sign_in_as(user)
      planning_chat = ChatSession.create!(user: user, repository: repository, mode: "planning")

      get "/api/v1/app/chats/#{planning_chat.id}/runtime_sessions"

      expect(response).to have_http_status(:ok)
      expect(parse_body["runtime_sessions"]).to eq([])
    end

    it "404s for a Local Mode chat" do
      sign_in_as(user)
      local_chat = ChatSession.create!(user: user, repository: repository, mode: "local")

      get "/api/v1/app/chats/#{local_chat.id}/runtime_sessions"

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "GET /api/v1/app/chats/:chat_id/runtime_sessions/:id" do
    it "returns the session payload" do
      sign_in_as(user)
      session = build_runtime_session

      get "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{session.id}"

      expect(response).to have_http_status(:ok)
      expect(parse_body).to include("id" => session.id, "state" => "running", "provider_key" => "stub")
    end
  end

  describe "GET /api/v1/app/chats/:chat_id/runtime_sessions/:id/logs" do
    it "delegates to the provider with the given cursor" do
      sign_in_as(user)
      session = build_runtime_session

      get "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{session.id}/logs", params: { cursor: 3 }

      expect(response).to have_http_status(:ok)
      expect(parse_body).to eq("v" => 1, "entries" => [ "line-3" ], "cursor" => 4)
    end
  end

  describe "logs limit" do
    it "passes a clamped limit to the provider and truncates oversized provider responses" do
      sign_in_as(user)
      session = build_runtime_session
      big = Array.new(900) { |i| "line-#{i}" }
      requests = []
      stub_runtime_provider_class.define_method(:logs) do |id, cursor, options|
        requests << [ id, cursor, options[:limit] ]
        { entries: big, cursor: 900 }
      end

      get "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{session.id}/logs", params: { cursor: 0, limit: 100_000 }

      expect(response).to have_http_status(:ok)
      expect(requests).to include([ session.id, "0", 500 ])
      expect(parse_body.fetch("entries")).to eq(big.first(500))
      expect(parse_body["cursor"]).to eq(500)
    end
  end

  describe "index efficiency" do
    it "answers an unchanged poll with 304 and does not query leases per session" do
      sign_in_as(user)
      path = "/api/v1/app/chats/#{chat_session.id}/runtime_sessions"
      sessions = [ build_runtime_session ]
      load_sessions = lambda do
        metrics = capture_performance_budget { get path }
        expect(response).to have_http_status(:ok)
        expect(parse_body.fetch("runtime_sessions").pluck("id")).to match_array(sessions.map(&:id))
        metrics[:queries].grep(/runtime_control_leases/i).size
      end
      baseline = load_sessions.call
      4.times { sessions << build_runtime_session }
      get path
      expect(response).to have_http_status(:ok)
      etag = response.headers["ETag"]
      expect(etag).to be_present

      get "/api/v1/app/chats/#{chat_session.id}/runtime_sessions", headers: { "If-None-Match" => etag }
      expect(response).to have_http_status(:not_modified)

      expect(load_sessions.call).to be <= baseline
    end
  end

  describe "POST /api/v1/app/chats/:chat_id/runtime_sessions/:id/capture" do
    it "calls the provider's snapshot and returns the refreshed session" do
      sign_in_as(user)
      session = build_runtime_session

      post "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{session.id}/capture"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("runtime_session", "id")).to eq(session.id)
    end

    it "durably reconciles a provider that dies after the liveness probe" do
      sign_in_as(user)
      session = build_runtime_session
      probes = 0
      allow_any_instance_of(stub_runtime_provider_class).to receive(:session_live?) do
        probes += 1
        probes == 1
      end
      allow_any_instance_of(stub_runtime_provider_class).to receive(:snapshot)
        .and_raise(Errno::ECONNREFUSED, "preview port refused the connection")

      post "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{session.id}/capture"

      expect(response).to have_http_status(:unprocessable_content)
      expect(session.reload).to have_attributes(state: "failed", last_error: a_string_including("preview port refused"))
      expect(session.metadata.fetch("runtime_liveness")).to include(
        "status" => "dead", "error_class" => "Errno::ECONNREFUSED"
      )
    end
  end

  describe "GET /api/v1/app/chats/:chat_id/runtime_sessions/:id/frame" do
    it "streams the latest captured frame document" do
      sign_in_as(user)
      document = Document.new(kind: "file", attachable: user, user: user, title: "Frame", filename: "frame.png", content_type: "image/png")
      document.file.attach(io: StringIO.new("\x89PNG".b), filename: "frame.png", content_type: "image/png")
      document.save!
      session = build_runtime_session(metadata: { "latest_frame_document_id" => document.id })

      get "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{session.id}/frame", params: { latest_frame_at: "2026-11-06T12:00:00Z" }

      expect(response).to have_http_status(:ok)
      expect(response.content_type).to eq("image/png")
      expect(response.headers["Content-Disposition"]).to include("inline")
      expect(response.headers["X-Content-Type-Options"]).to eq("nosniff")
      expect(response.headers["Content-Security-Policy"]).to eq("sandbox")
      expect(response.headers["Cache-Control"]).to include("private", "max-age=31536000", "immutable")
    end

    it "validates an unversioned latest-frame URL with the blob checksum" do
      sign_in_as(user)
      document = Document.new(kind: "file", attachable: user, user: user, title: "Frame", filename: "frame.png", content_type: "image/png")
      document.file.attach(io: StringIO.new("\x89PNG".b), filename: "frame.png", content_type: "image/png")
      document.save!
      session = build_runtime_session(metadata: { "latest_frame_document_id" => document.id })

      get "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{session.id}/frame"
      etag = response.headers.fetch("ETag")
      get "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{session.id}/frame", headers: { "If-None-Match" => etag }

      expect(response).to have_http_status(:not_modified)
      expect(response.body).to be_empty
    end

    it "404s when no frame has been captured yet" do
      sign_in_as(user)
      session = build_runtime_session

      get "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{session.id}/frame"

      expect(response).to have_http_status(:not_found)
    end
  end

  describe "POST /api/v1/app/chats/:chat_id/runtime_sessions/:id/take_control" do
    it "aborts an active agent lease and acquires one for the operator" do
      sign_in_as(user)
      session = build_runtime_session
      agent_lease = RuntimeControlLease.acquire!(runtime_session: session, owner: "agent", mode: "input", reason: "typing")

      post "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{session.id}/take_control", params: { reason: "operator check" }

      expect(response).to have_http_status(:ok)
      expect(agent_lease.reload.state).to eq("cancelled")
      expect(parse_body.dig("lease", "owner")).to eq("user")
      expect(parse_body.dig("lease", "owner_ref")).to eq("operator:#{user.id}")
      expect(parse_body.dig("lease", "reason")).to eq("operator check")
    end

    it "rejects an unknown mode" do
      sign_in_as(user)
      session = build_runtime_session

      post "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{session.id}/take_control", params: { mode: "flying" }

      expect(response).to have_http_status(:unprocessable_content)
    end

    it "returns a retryable error when a provider operation blocks operator takeover" do
      sign_in_as(user)
      session = build_runtime_session
      allow(RuntimeControlLease).to receive(:abort_agent_control!)
        .and_raise(RuntimeSessions::ControlBarrier::Unavailable, "control barrier is busy")

      post "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{session.id}/take_control"

      expect(response).to have_http_status(:service_unavailable)
      expect(parse_body.fetch("error")).to include(
        "code" => "runtime_control_busy",
        "message" => "A provider operation is in progress. Retry taking control in a moment."
      )
    end
  end

  describe "POST /api/v1/app/chats/:chat_id/runtime_sessions/:id/release_control" do
    it "releases the operator's own active lease" do
      sign_in_as(user)
      session = build_runtime_session
      lease = RuntimeControlLease.acquire!(runtime_session: session, owner: "user", owner_ref: "operator:#{user.id}", mode: "input", reason: "checking")

      post "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{session.id}/release_control"

      expect(response).to have_http_status(:ok)
      expect(lease.reload.state).to eq("released")
      expect(parse_body["released"].size).to eq(1)
    end

    it "is a no-op when the operator holds no lease" do
      sign_in_as(user)
      session = build_runtime_session

      post "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{session.id}/release_control"

      expect(response).to have_http_status(:ok)
      expect(parse_body["released"]).to eq([])
    end

    it "does not release another operator's lease" do
      sign_in_as(user)
      session = build_runtime_session
      lease = RuntimeControlLease.acquire!(
        runtime_session: session, owner: "user", owner_ref: "operator:someone-else",
        mode: "input", reason: "another operator"
      )

      post "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{session.id}/release_control"

      expect(response).to have_http_status(:ok)
      expect(parse_body["released"]).to eq([])
      expect(lease.reload).to be_active
    end
  end

  describe "POST /api/v1/app/chats/:chat_id/runtime_sessions/:id/renew_control" do
    it "extends the operator's own active lease" do
      sign_in_as(user)
      session = build_runtime_session
      lease = RuntimeControlLease.acquire!(runtime_session: session, owner: "user", owner_ref: "operator:#{user.id}", mode: "input")
      original_expires_at = lease.expires_at

      post "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{session.id}/renew_control"

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("lease", "id")).to eq(lease.id)
      expect(lease.reload.expires_at).to be > original_expires_at
    end

    it "rejects renewal when the operator holds no active lease" do
      sign_in_as(user)
      session = build_runtime_session

      post "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{session.id}/renew_control"

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("validation_failed")
    end

    it "does not renew an agent-held lease" do
      sign_in_as(user)
      session = build_runtime_session
      RuntimeControlLease.acquire!(runtime_session: session, owner: "agent", mode: "input")

      post "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{session.id}/renew_control"

      expect(response).to have_http_status(:unprocessable_content)
    end

    it "does not renew another operator's lease" do
      sign_in_as(user)
      session = build_runtime_session
      lease = RuntimeControlLease.acquire!(
        runtime_session: session, owner: "user", owner_ref: "operator:someone-else", mode: "input"
      )
      original_expires_at = lease.expires_at

      post "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{session.id}/renew_control"

      expect(response).to have_http_status(:unprocessable_content)
      expect(lease.reload.expires_at).to eq(original_expires_at)
    end
  end

  describe "POST /api/v1/app/chats/:chat_id/runtime_sessions/:id/input" do
    it "rejects input until the current operator holds an active input lease" do
      sign_in_as(user)
      session = build_runtime_session

      post "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{session.id}/input",
        params: { event: { type: "pointer", action: "click", x: 10, y: 20 } }

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("validation_failed")
    end

    it "does not record a typed secret verbatim in rejected-input audit evidence" do
      sign_in_as(user)
      run = Factories.run
      session = build_runtime_session(job: run.job, workflow: run.workflow, run: run)

      post "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{session.id}/input",
        params: { event: { type: "fill", target: "e4", autocomplete: "current-password", text: "correct horse battery" } }

      expect(response).to have_http_status(:unprocessable_content)
      chunk = run.reload.job_logs.order(:sequence).last.chunk
      expect(chunk).to include("action=input_rejected", '"text":"[redacted]"', '"text_length":21')
      expect(chunk).not_to include("correct horse battery")
    end

    it "delivers user input through the provider while the operator lease is active" do
      sign_in_as(user)
      session = build_runtime_session
      RuntimeControlLease.acquire!(
        runtime_session: session,
        owner: "user",
        owner_ref: "operator:#{user.id}",
        mode: "input",
        reason: "manual check"
      )

      post "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{session.id}/input",
        params: { event: { type: "keyboard", action: "key_down", key: "Enter" } }

      expect(response).to have_http_status(:ok)
      expect(parse_body.dig("result", "delivered")).to eq("type" => "keyboard", "action" => "key_down", "key" => "Enter")
    end

    it "does not treat an agent input lease as permission for user input" do
      sign_in_as(user)
      run = Factories.run
      session = build_runtime_session(job: run.job, workflow: run.workflow, run: run)
      RuntimeControlLease.acquire!(runtime_session: session, owner: "agent", mode: "input", reason: "agent typing")

      # The provider can also return a validation error. Only rejection before dispatch records this audit event.
      expect {
        post "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{session.id}/input",
          params: { event: { type: "text", text: "hello" } }
      }.to change { RuntimeControlLease.input_rejected_for_run?(run) }.from(false).to(true)

      expect(response).to have_http_status(:unprocessable_content)
      expect(parse_body.dig("error", "code")).to eq("validation_failed")
    end
  end
  describe "Runtime Actions" do
    let(:runtime) { build_runtime_session }
    let(:revision) { "#{chat_session.id}:stub:running::" }
    let(:path) { "/api/v1/app/chats/#{chat_session.id}/runtime_sessions/#{runtime.id}" }

    before { sign_in_as(user) }

    def commands(version)
      focus = { type: "runtime", id: runtime.id.to_s, revision: version }
      post "/api/v1/app/actions/discover", params: {
        provider: "core.runtime", account: user.id, route: "/chats/#{chat_session.id}", selection: [], focus:
      }, as: :json
      expect(response).to have_http_status(:ok)
      parse_body.fetch("rows").pluck("key")
    end

    it "preserves a replacement input lease acquired while takeover waits at the barrier" do
      original = RuntimeControlLease.acquire!(runtime_session: runtime, owner: "agent", mode: "input")
      replacement = nil
      allow(RuntimeSessions::ControlBarrier).to receive(:call).and_wrap_original do |call, session, &block|
        original.release!
        replacement = RuntimeControlLease.acquire!(runtime_session: runtime, owner: "agent", mode: "input")
        call.call(session, &block)
      end

      post "#{path}/take_control", params: { action_account: user.id, action_revision: "#{chat_session.id}:stub:running:#{original.id}:" }, as: :json
      expect(response).to have_http_status(:conflict)
      expect(runtime.reload.active_agent_input_lease).to eq(replacement)
      expect(runtime.active_user_input_lease("operator:#{user.id}")).to be_nil
    end

    it "rolls back revocation when the operator cannot acquire control" do
      agent = RuntimeControlLease.acquire!(runtime_session: runtime, owner: "agent", mode: "input")
      RuntimeControlLease.acquire!(runtime_session: runtime, owner: "user", mode: "build")
      post "#{path}/take_control", params: { mode: "build" }, as: :json
      expect(response).to have_http_status(:unprocessable_content)
      expect(agent.reload.state).to eq("active")
    end

    it "takes only the confirmed input lease and leaves independent operations running" do
      build = RuntimeControlLease.acquire!(runtime_session: runtime, owner: "agent", mode: "build")
      input = RuntimeControlLease.acquire!(runtime_session: runtime, owner: "agent", mode: "input")
      guard = { action_account: user.id, action_revision: "#{chat_session.id}:stub:running:#{input.id}:" }

      post "#{path}/take_control", params: guard.merge(mode: "build"), as: :json
      expect(response).to have_http_status(:conflict)
      expect(input.reload.state).to eq("active")

      post "#{path}/take_control", params: guard, as: :json
      expect(response).to have_http_status(:ok)
      expect(input.reload.state).to eq("cancelled")
      expect(build.reload.state).to eq("active")
      expect(runtime.reload.active_user_input_lease("operator:#{user.id}")).to be_present
    end

    [ { error: true, content: [] }, { "error" => "relay_failure", "retryable" => true } ].each do |failure|
      it "rejects a reported frame capture failure (#{failure.inspect})" do
        allow_any_instance_of(stub_runtime_provider_class).to receive(:snapshot).and_return(failure)
        post "#{path}/capture", params: { action_account: user.id, action_revision: revision }, as: :json
        expect(response).to have_http_status(:unprocessable_content)
        expect(parse_body.dig("error", "code")).to eq("capture_failed")
      end
    end

    it "binds control to the current operator's exact input lease" do
      expect(commands(revision)).to contain_exactly("capture", "logs", "take_control")
      guard = { action_account: user.id, action_revision: revision }
      post "#{path}/take_control", params: guard, as: :json
      expect(response).to have_http_status(:ok)
      lease = runtime.active_user_input_lease("operator:#{user.id}")
      expect(commands(revision)).to be_empty
      expect(commands(revision + lease.id.to_s)).to contain_exactly("release_control", "capture", "logs")
      post "#{path}/release_control", params: guard, as: :json
      expect(response).to have_http_status(:conflict)
      expect(lease.reload.state).to eq("active")
      post "#{path}/release_control", params: guard.merge(action_revision: revision + lease.id.to_s), as: :json
      expect(lease.reload.state).to eq("released")
    end

    it "withdraws access for missing providers and refuses stale captures" do
      runtime.update!(provider_key: "missing")
      expect(commands("#{chat_session.id}:missing:running::")).to be_empty
      runtime.update!(provider_key: "stub", state: "stopped")
      post "#{path}/capture", params: { action_account: user.id, action_revision: revision }, as: :json
      expect(response).to have_http_status(:conflict)
      expect(commands("#{chat_session.id}:stub:stopped::")).to be_empty
    end
  end
end
