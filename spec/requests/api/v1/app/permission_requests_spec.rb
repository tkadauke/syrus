require "rails_helper"

RSpec.describe "API: /api/v1/app/permission_requests", type: :request do
  let(:user) { Factories.user }
  let(:repository) { Factories.repository(user:) }
  let(:job) { Factories.job_record(user:, repository:) }

  before { sign_in_as(user) }

  it "lists the signed-in user's durable requests with redacted decision context" do
    request = authorization_request
    request.authorization_items.create!(item_attributes.merge(
      normalized_arguments: { "api_token" => "secret", "message" => "hello" },
      resource_scope: { "job_id" => job.id }, effects: [ "external_write" ],
      decisive_rule: { "source" => "role_default", "policy" => "ask" }
    ))
    other = Factories.user
    ChatPendingAction.create!(request_kind: "authorization_request", user: other, origin: other, subject: other,
      purpose: "Invisible", deduplication_key: "other")

    get "/api/v1/app/permission_requests"

    expect(response).to have_http_status(:ok)
    payload = JSON.parse(response.body)
    expect(payload.fetch("pagination")).to include("page" => 1, "per_page" => 50, "total" => 1)
    expect(payload.fetch("summary")).to eq("pending_count" => 1, "raw_pending_count" => 1, "blocked_agent_count" => 0)
    expect(payload.fetch("requests")).to contain_exactly(include(
      "id" => request.id, "purpose" => "Publish a status update",
      "origin" => include("type" => "Job", "id" => job.id, "label" => job.slug),
      "items" => [ include(
        "resource_scope" => { "job_id" => job.id }, "effects" => [ "external_write" ],
        "arguments" => { "api_token" => "[redacted]", "message" => "hello" },
        "decisive_rule" => { "source" => "role_default", "policy" => "ask" }
      ) ]
    ))
    expect(response.body).not_to include("secret", "Invisible")
  end


  it "summarizes pending requests and agents blocked at authorization checkpoints" do
    waiting = authorization_request
    waiting.update!(checkpoint_state: "waiting", checkpointed_at: Time.current)
    authorization_request(deduplication_key: "permission-inbox-spec-2")
    completed = authorization_request(deduplication_key: "permission-inbox-spec-3")
    completed.update!(state: "confirmed")

    get "/api/v1/app/permission_requests"

    expect(JSON.parse(response.body).fetch("summary")).to eq("pending_count" => 2, "raw_pending_count" => 2, "blocked_agent_count" => 1)
  end

  it "counts each blocked subject once per Run until its last waiting request is resolved" do
    first, second = Array.new(2) { Factories.run(job:, user: job.user, state: "running", started_at: Time.current) }
    requests = [ first, first, second ].each_with_index.map do |origin, index|
      record = authorization_request(origin:, deduplication_key: "blocked-#{index}")
      record.authorization_items.create!(item_attributes.merge(invocation_fingerprint: "page-#{index}"))
      record.checkpoint_authorization!(payload: { page: index })
      record
    end

    [ [ 3, 2 ], [ 2, 2 ], [ 1, 1 ] ].each do |raw, blocked|
      expected = { "raw_pending_count" => raw, "blocked_agent_count" => blocked }
      get "/api/v1/app/permission_requests/count"
      expect(response.parsed_body.fetch("summary")).to include(expected)
      get "/api/v1/app/permission_requests", params: { view: "summary" }
      expect(response.parsed_body.fetch("summary")).to include(expected)

      next if raw == 1

      post "/api/v1/app/permission_requests/#{requests.shift.id}/decide", params: { decision: "denied" }
      expect(response).to have_http_status(:ok)
    end
  end

  it "serves a five-row cacheable summary without heavy decision evidence or filter options" do
    6.times do |index|
      request = authorization_request(deduplication_key: "summary-#{index}")
      request.authorization_items.create!(item_attributes.merge(
        invocation_fingerprint: "summary-#{index}", normalized_arguments: { "message" => "heavy" },
        policy_chain: [ { "policy" => "ask" } ], decisive_rule: { "policy" => "ask" }
      ))
    end

    get "/api/v1/app/permission_requests", params: { view: "summary", limit: 5 }

    expect(response).to have_http_status(:ok)
    expect(response.headers["ETag"]).to be_present
    payload = JSON.parse(response.body)
    expect(payload.fetch("requests").length).to eq(5)
    expect(payload).not_to have_key("filter_options")
    expect(payload.dig("pagination", "per_page")).to eq(5)
    payload.fetch("requests").flat_map { |request| request.fetch("items") }.each do |item|
      expect(item.keys).not_to include("arguments", "policy_chain", "decisive_rule", "smart_option")
    end
  end

  it "limits and paginates the summary over pending requests before newer resolved history" do
    pending = 2.times.map do |index|
      authorization_request(deduplication_key: "older-pending-#{index}").tap do |request|
        request.update!(created_at: 1.day.ago - index.minutes)
      end
    end
    6.times do |index|
      authorization_request(deduplication_key: "newer-resolved-#{index}").update!(state: "confirmed")
    end

    get "/api/v1/app/permission_requests", params: { view: "summary", limit: 5 }

    payload = JSON.parse(response.body)
    expect(payload.fetch("requests").map { |request| request.fetch("id") }).to match_array(pending.map(&:id))
    expect(payload.fetch("pagination")).to include("page" => 1, "per_page" => 5, "total" => 2, "total_pages" => 1)
    expect(payload.fetch("summary")).to eq("pending_count" => 2, "raw_pending_count" => 2, "blocked_agent_count" => 0)
  end

  it "serves count-only polling and lazily loads full smart-decision detail" do
    request = authorization_request
    request.authorization_items.create!(item_attributes)

    get "/api/v1/app/permission_requests/count"
    expect(JSON.parse(response.body)).to eq("v" => 1, "summary" => { "pending_count" => 1, "raw_pending_count" => 1, "blocked_agent_count" => 0 })
    expect(response.headers["ETag"]).to be_present

    get "/api/v1/app/permission_requests/#{request.id}"
    item = JSON.parse(response.body).dig("request", "items", 0)
    expect(item).to include("arguments", "policy_chain", "decisive_rule", "smart_option")
  end

  it "records one compatible decision across the request items" do
    request = authorization_request
    request.authorization_items.create!(item_attributes)

    post "/api/v1/app/permission_requests/#{request.id}/decide", params: { decision: "approved", duration: "job" }

    expect(response).to have_http_status(:ok)
    expect(request.reload).to be_confirmed
    expect(request.authorization_items.first).to have_attributes(
      state: "approved", selected_duration: "job", decision_principal: user
    )
  end

  it "denies every pending item without requiring a duration" do
    request = authorization_request
    request.authorization_items.create!(item_attributes.merge(requested_durations: [ "job" ]))

    post "/api/v1/app/permission_requests/#{request.id}/decide", params: { decision: "denied" }

    expect(response).to have_http_status(:ok)
    expect(request.reload).to be_rejected
    expect(request.authorization_items.first).to have_attributes(state: "denied", selected_duration: nil)
  end

  it "rejects a duration that is not compatible with every item without partially deciding" do
    request = authorization_request
    request.authorization_items.create!(item_attributes.merge(invocation_fingerprint: "first"))
    request.authorization_items.create!(item_attributes.merge(invocation_fingerprint: "second", requested_durations: [ "invocation" ]))

    post "/api/v1/app/permission_requests/#{request.id}/decide", params: { decision: "approved", duration: "job" }

    expect(response).to have_http_status(:unprocessable_content)
    expect(request.reload).to be_pending
    expect(request.authorization_items.reload).to all(be_pending)
  end

  it "does not replay a decision over a terminal request" do
    request = authorization_request
    request.authorization_items.create!(item_attributes)
    post "/api/v1/app/permission_requests/#{request.id}/decide", params: { decision: "denied" }

    post "/api/v1/app/permission_requests/#{request.id}/decide", params: { decision: "approved", duration: "job" }

    expect(response).to have_http_status(:unprocessable_content)
    expect(request.reload).to be_rejected
    expect(request.authorization_items.first.reload).to be_denied
  end

  it "only lets a coworker permission request be denied through the generic decision endpoints" do
    coworker = Coworkers::Coworker.create!(owner_user: user, name: "Maya", handle: "maya", workspace_repo: repository.remote_url)
    request = ChatPendingAction.create!(request_kind: "authorization_request", user:, repository:, origin: job,
      subject: coworker, runtime_role: AgentRole::COWORKER_CHAT, purpose: "Read orders",
      action: "coworker_permission_request", requested_by: "agent", deduplication_key: "coworker-permission-request-spec",
      payload: { "requested_duration" => "chat_session" })
    request.authorization_items.create!(item_attributes.merge(requested_durations: %w[chat_session]))

    post "/api/v1/app/permission_requests/#{request.id}/decide", params: { decision: "approved", duration: "chat_session" }

    expect(response).to have_http_status(:unprocessable_content)
    expect(request.reload).to be_pending

    post "/api/v1/app/permission_requests/batch_decide", params: { request_ids: [ request.id ], decision: "denied" }

    expect(response).to have_http_status(:ok)
    expect(request.reload).to be_rejected
    expect(request.rejected_at).to be_present
    expect(AdminAction.where(action: "coworker_permission_request_denied").count).to eq(1)
  end

  it "denies a batch of coworker permission requests atomically" do
    coworker = Coworkers::Coworker.create!(owner_user: user, name: "Maya", handle: "maya", workspace_repo: repository.remote_url)
    build = lambda do |key|
      ChatPendingAction.create!(request_kind: "authorization_request", user:, repository:, origin: job,
        subject: coworker, runtime_role: AgentRole::COWORKER_CHAT, purpose: "Read orders",
        action: "coworker_permission_request", requested_by: "agent", deduplication_key: key,
        payload: { "requested_duration" => "chat_session" }).tap do |request|
        request.authorization_items.create!(item_attributes.merge(requested_durations: %w[chat_session]))
      end
    end
    fresh = build.call("batch-fresh")
    stale = build.call("batch-stale")
    stale.update!(state: "cancelled")

    post "/api/v1/app/permission_requests/batch_decide", params: { request_ids: [ fresh.id, stale.id ], decision: "denied" }

    expect(response).to have_http_status(:unprocessable_content)
    expect(fresh.reload).to be_pending
    expect(fresh.authorization_items.first).to be_pending
    expect(AdminAction.where(action: "coworker_permission_request_denied")).to be_empty
  end

  it "decides a compatible batch atomically" do
    first = authorization_request
    second = authorization_request(deduplication_key: "permission-inbox-spec-2")
    first.authorization_items.create!(item_attributes.merge(invocation_fingerprint: "first"))
    second.authorization_items.create!(item_attributes.merge(invocation_fingerprint: "second"))

    post "/api/v1/app/permission_requests/batch_decide", params: { request_ids: [ first.id, second.id ], decision: "approved", duration: "job" }

    expect(response).to have_http_status(:ok)
    expect([ first.reload.state, second.reload.state ]).to eq(%w[confirmed confirmed])
  end

  it "rejects a mixed-compatibility batch without deciding any request" do
    first = authorization_request
    second = authorization_request(deduplication_key: "permission-inbox-spec-2")
    first.authorization_items.create!(item_attributes.merge(invocation_fingerprint: "first"))
    second.authorization_items.create!(item_attributes.merge(invocation_fingerprint: "second", requested_durations: [ "invocation" ]))

    post "/api/v1/app/permission_requests/batch_decide", params: { request_ids: [ first.id, second.id ], decision: "approved", duration: "job" }

    expect(response).to have_http_status(:unprocessable_content)
    expect([ first.reload.state, second.reload.state ]).to eq(%w[pending pending])
  end

  it "rolls back every executable request when a later decision fails" do
    first = executable_authorization_request("batch-executable-first")
    second = executable_authorization_request("batch-executable-second")
    # The first approval can proceed. The second operation's tool has
    # disappeared from the actor's surface since the request was recorded.
    first.authorization_items.sole.update!(kind: "capability_possession")
    second.update!(payload: second.payload.merge("tool_name" => "retired_permission_spec_tool"))

    post "/api/v1/app/permission_requests/batch_decide",
      params: { request_ids: [ first.id, second.id ], decision: "approved", duration: "invocation" }

    expect(response).to have_http_status(:unprocessable_content)
    expect([ first.reload.state, second.reload.state ]).to eq(%w[pending pending])
    expect(first.authorization_items.sole.reload).to be_pending
    expect(second.authorization_items.sole.reload).to be_pending
    expect(JSON.parse(response.body).dig("error", "code")).to eq("invalid_permission_decision")

    post "/api/v1/app/permission_requests/batch_decide",
      params: { request_ids: [ first.id ], decision: "approved", duration: "invocation" }
    expect(response).to have_http_status(:ok)
    expect(first.reload).to be_confirming
    expect(first.authorization_items.sole).to be_approved
  end

  it "dismisses an obsolete non-actionable request without creating a denial" do
    request = authorization_request
    item = request.authorization_items.create!(item_attributes)
    item.mark_non_actionable!("resource_removed")
    request.mark_non_actionable!("resource_removed")

    delete "/api/v1/app/permission_requests/#{request.id}"

    expect(response).to have_http_status(:ok)
    expect(request.reload).to be_dismissed
    expect(item.reload).to be_non_actionable
  end

  it "refuses to dismiss a completed request" do
    request = authorization_request
    request.update!(state: "confirmed")

    delete "/api/v1/app/permission_requests/#{request.id}"

    expect(response).to have_http_status(:unprocessable_content)
    expect(request.reload).to be_confirmed
  end

  describe "comparable reads" do
    let(:agent) { Coworkers::Coworker.create!(owner_user: user, name: "Maya", handle: "maya", workspace_repo: repository.remote_url) }
    let(:chat) { ChatSession.create!(user:, repository:, title: "Main") }
    let(:other_chat) { ChatSession.create!(user:, repository:, title: "Research") }
    let(:descriptor) { McpToolRegistry.entries(surface: :coworker).find { |entry| entry.tool_name == "list_chats" }.descriptor }

    def read_request(page, session: chat, scope: "global", actor: agent, forced: false)
      context = McpToolContext.new(surface: :chat, role: AgentRole::COWORKER_CHAT, user:, repository:,
        chat_session: session, agent_actor: actor)
      arguments = { page:, chat_scope: scope, api_token: "never-show" }
      Permissions::AuthorizationRequest.new(context:, descriptor:, arguments:, force_request: forced, purpose: "List chats", action: "coworker_tool_call",
        payload: { tool_name: "list_chats", arguments: arguments.except(:chat_scope) }).call.request
    end

    def summary
      get "/api/v1/app/permission_requests", params: { view: "summary" }
      response.parsed_body
    end

    context "when a reviewed coworker name changes hands" do
      let!(:target) { Coworkers::Coworker.create!(owner_user: user, name: "Robin", handle: "robin", workspace_repo: repository.remote_url) }

      def named_page(page)
        context = McpToolContext.new(surface: :chat, role: AgentRole::COWORKER_CHAT, user:, repository:,
          chat_session: chat, agent_actor: agent)
        arguments = { page:, scope: target.name }
        Permissions::AuthorizationRequest.new(context:, descriptor:, arguments: agent.permission_arguments_for("list_chats", arguments),
          purpose: "List chats", action: "coworker_tool_call", payload: { tool_name: "list_chats", arguments: }).call.request
      end

      def reassign_name
        target.update!(name: "Renamed")
        Coworkers::Coworker.create!(owner_user: user, name: "Robin", handle: "replacement", workspace_repo: repository.remote_url)
      end

      it "rejects the reviewed batch and excludes stale pages from remembered decisions" do
        first, second = named_page(1), named_page(2)
        snapshot = summary.dig("requests", 0, "group", "snapshot")
        expect(snapshot).to be_present
        reassign_name
        post "/api/v1/app/permission_requests/batch_decide", params: {
          request_ids: [ first.id, second.id ], snapshot:, decision: "approved"
        }
        expect(response).to have_http_status(:conflict)
        expect(summary.fetch("requests")).to all(satisfy { |row| !row.key?("group") })
        source = named_page(3)
        draft = Permissions::RuleDraft.from_request_item(user:, request: source, item: source.authorization_items.sole, duration: "permanent")
        expect(draft.preview).to be_valid
        expect(draft.additional_matches(source)).to eq(0)
        rule = draft.apply!(digest: draft.preview.digest, actor: user)
        expect(Permissions::PermanentAuthorityReconciler.call(rule:, source_request: source)).to be_empty
        expect([ first.reload, second.reload ]).to all(be_pending)
      end

      it "rolls back individual approvals and edited grants for a stale target" do
        source = named_page(1)
        item = source.authorization_items.sole
        option = Permissions::SmartDecision.new(request: source, item:, user:).options.find do |choice|
          choice[:duration] == "permanent" && choice[:breadth] == "resource"
        end
        fields = Permissions::RuleDraft.request_subject(source).merge(
          policy: "allow", duration: "permanent", role: source.runtime_role, capability: descriptor.capability,
          operation: descriptor.operation, resource_scope: item.resource_scope)
        params = { request_id: source.id, item_id: item.id, draft: fields }
        post "/api/v1/app/permission_rule_drafts/preview", params:, as: :json
        digest = response.parsed_body.fetch("preview").fetch("digest")
        reassign_name

        expect do
          post "/api/v1/app/permission_requests/#{source.id}/items/#{item.id}/smart_decision",
            params: option.slice(:duration, :breadth, :digest)
          expect(response).to have_http_status(:conflict)
          post "/api/v1/app/permission_rule_drafts/apply", params: params.merge(digest:), as: :json
          expect(response).to have_http_status(:conflict)
        end.not_to change { PermissionRule.for_owner(user).count }
        expect(item.reload).to be_pending
        expect(source.reload).to be_pending
      end

      it "delivers a reserved page when the named target still matches" do
        Coworkers::Chat.create!(coworker: agent, chat_session: chat, role: "main")
        source, sibling = named_page(1), named_page(2)
        draft = Permissions::RuleDraft.from_request_item(user:, request: source, item: source.authorization_items.sole, duration: "chat_session")
        lease = draft.apply!(digest: draft.preview.digest, actor: user)
        expect(Permissions::PermanentAuthorityReconciler.call(rule: lease, source_request: source)).to contain_exactly(sibling)
        expect(sibling.reload.execute_confirmation!(raise_on_error: true)).to be_truthy
        expect(JSON.parse(sibling.reload.payload.fetch("tool_result"))).to include("scope" => target.name)
      end

      it "invalidates an already reserved page if its name resolves to another target at claim" do
        Coworkers::Chat.create!(coworker: agent, chat_session: chat, role: "main")
        source, sibling = named_page(1), named_page(2)
        draft = Permissions::RuleDraft.from_request_item(user:, request: source, item: source.authorization_items.sole, duration: "chat_session")
        lease = draft.apply!(digest: draft.preview.digest, actor: user)
        expect(Permissions::PermanentAuthorityReconciler.call(rule: lease, source_request: source)).to contain_exactly(sibling)
        reassign_name
        expect(sibling.reload.execute_confirmation!).to be_falsey
        expect(sibling.authorization_items.sole.authorized_invocation).to be_invalidated
        expect(sibling.reload.payload).not_to have_key("tool_result")
      end
    end

    it "distinguishes coworkers waiting in the same chat" do
      other = Coworkers::Coworker.create!(owner_user: user, name: "Max", handle: "max", workspace_repo: repository.remote_url)
      [ read_request(1), read_request(2), read_request(3, actor: other) ].each(&:checkpoint_authorization!)

      expect(summary.fetch("summary")).to include("raw_pending_count" => 3, "blocked_agent_count" => 2)
    end

    it "keeps forced confirmations individual even when an existing reviewed read becomes protected" do
      source, sibling, protected_read = read_request(1), read_request(2), read_request(3)
      old_group = summary.dig("requests", 0, "group")
      expect(read_request(3, forced: true)).to eq(protected_read)
      forced = read_request(4, forced: true)
      expect(summary.dig("summary", "pending_count")).to eq(3)
      post "/api/v1/app/permission_requests/batch_decide", params: {
        request_ids: [ source.id, sibling.id, protected_read.id ], snapshot: old_group.fetch("snapshot"), decision: "approved"
      }
      expect(response).to have_http_status(:conflict)
      item = source.authorization_items.sole
      draft = Permissions::RuleDraft.from_request_item(user:, request: source, item:, duration: "permanent")
      expect(draft.preview).to be_valid
      expect(draft.additional_matches(source)).to eq(1)
      rule = draft.apply!(digest: draft.preview.digest, actor: user)
      expect(Permissions::PermanentAuthorityReconciler.call(rule:, source_request: source)).to contain_exactly(sibling)
      expect([ forced.reload, protected_read.reload ]).to all(be_pending)
    end

    it "groups before the five-card limit while preserving exact requests, redaction, origins and blocked checkpoints" do
      other = Coworkers::Coworker.create!(owner_user: user, name: "Max", handle: "max", workspace_repo: repository.remote_url)
      isolated = [ read_request(1, actor: other), read_request(1, scope: "coworker:#{other.id}") ]
      reads = 7.times.map { |index| read_request(index, session: index.even? ? chat : other_chat) }
      expect(read_request(0)).to eq(reads.first)
      reads.take(2).each { |record| record.checkpoint_authorization! }
      body = summary
      expect(body["summary"]).to include("pending_count" => 3, "raw_pending_count" => 9, "blocked_agent_count" => 2)
      expect(body.dig("pagination", "total")).to eq(3)
      group = body.fetch("requests").first.fetch("group")
      expect(group["origin_count"]).to eq(2)
      expect(body.dig("requests", 0, "presentation", "scope")).to eq("global")
      expect(group["members"].pluck("id")).to match_array(reads.map(&:id))
      expect(group["members"].map { |member| member.dig("items", 0, "arguments", "page") }).to match_array(0..6)
      expect(body["requests"].drop(1).pluck("id")).to match_array(isolated.map(&:id))
      expect(response.body).not_to include("never-show")
    end

    it "separates uncertain classifications and paginates groups without collapsing history" do
      stub_const("Api::V1::App::PermissionRequestsController::PER_PAGE", 1)
      history = [ read_request(1), read_request(2) ]
      history.each { |record| record.update!(state: "confirmed") }
      uncertain = read_request(3)
      uncertain.authorization_items.sole.update!(classifier_confidence: "ambiguous")
      reads = [ read_request(4), read_request(5) ]
      get "/api/v1/app/permission_requests"
      expect(response.parsed_body.dig("pagination", "total_pages")).to eq(4)
      expect(response.parsed_body.dig("requests", 0, "group", "members").pluck("id")).to match_array(reads.map(&:id))
      get "/api/v1/app/permission_requests", params: { page: 2 }
      expect(response.parsed_body.dig("requests", 0, "id")).to eq(uncertain.id)
      get "/api/v1/app/permission_requests", params: { page: 3 }
      expect(response.parsed_body.dig("requests", 0, "state")).to eq("confirmed")
    end

    it "rolls back every executable request when a later decision fails" do
      first = read_request(1)
      second = read_request(2)
      calls = 0
      allow(Permissions::AuthorizationDecision).to receive(:new) do |request:, item:, user:|
        Struct.new(:request, :item, :user) do
          define_method(:call) do |decision:|
            calls += 1
            raise ArgumentError, "stale executable request" if calls == 2

            item.decide!(decision, principal: user, duration: "invocation")
            request.update!(state: "confirmed")
          end
        end.new(request, item, user)
      end

      post "/api/v1/app/permission_requests/batch_decide",
        params: { snapshot: summary.dig("requests", 0, "group", "snapshot"), request_ids: [ first.id, second.id ], decision: "approved", duration: "invocation" }

      expect(response).to have_http_status(:unprocessable_content)
      expect([ first.reload.state, second.reload.state ]).to eq(%w[pending pending])
      expect(first.authorization_items.sole.reload).to be_pending
      expect(second.authorization_items.sole.reload).to be_pending
    end

    it "denies only reviewed members and rejects a stale batch atomically" do
      first, second = read_request(1), read_request(2)
      group = summary.dig("requests", 0, "group")
      third = read_request(3)
      post "/api/v1/app/permission_requests/batch_decide", params: { request_ids: [ first.id, second.id ], snapshot: group["snapshot"], decision: "denied" }
      expect(response).to have_http_status(:ok)
      expect([ first.reload, second.reload ]).to all(be_rejected)
      expect(third.reload).to be_pending
      fourth = read_request(4)
      group = summary.dig("requests", 0, "group")
      third.update!(state: "cancelled")
      post "/api/v1/app/permission_requests/batch_decide", params: { request_ids: [ third.id, fourth.id ], snapshot: group["snapshot"], decision: "approved" }
      expect(response).to have_http_status(:conflict)
      expect(fourth.reload).to be_pending
    end

    it "keeps once individual and dispatches each remaining reviewed read once" do
      first, second, third = read_request(1), read_request(2), read_request(3)
      post "/api/v1/app/permission_requests/#{first.id}/decide", params: { decision: "approved" }
      expect(response).to have_http_status(:ok)
      expect(first.reload).to be_confirming
      expect([ second.reload, third.reload ]).to all(be_pending)
      group = summary.dig("requests", 0, "group")
      post "/api/v1/app/permission_requests/batch_decide", params: { request_ids: [ second.id, third.id ], snapshot: group["snapshot"], decision: "approved" }
      expect(response).to have_http_status(:ok)
      expect([ second.reload, third.reload ]).to all(be_confirming)
      expect(AuthorizedInvocation.pluck(:pending_action_item_id)).to match_array([ first, second, third ].map { |record| record.authorization_items.sole.id })
    end

    it "reconciles a permanent scoped read across chats and reports actual additional resolutions" do
      source = read_request(1)
      sibling = read_request(2, session: other_chat)
      different = read_request(3, scope: "coworker:#{agent.id}")
      item = source.authorization_items.sole
      option = Permissions::SmartDecision.new(request: source, item:, user:).options.find { |o| o[:duration] == "permanent" && o[:breadth] == "resource" }
      post "/api/v1/app/permission_rule_drafts/from_request", params: { request_id: source.id, item_id: item.id, duration: "permanent", breadth: "resource" }
      expect(response.parsed_body.dig("preview", "additional_matches")).to eq(1)
      expect(sibling.reload).to be_pending
      post "/api/v1/app/permission_requests/#{source.id}/items/#{item.id}/smart_decision", params: option.slice(:duration, :breadth, :digest)
      expect(response).to have_http_status(:ok)
      expect(sibling.reload).to be_confirming
      expect(different.reload).to be_pending
      expect(response.parsed_body["additional_resolved"]).to eq(1)
    end
  end

  describe "server-side filters" do
    def q(*chips) = Filters::QueryParam.encode({ "and" => chips.map { |field, value| { "field" => field, "op" => "is_one_of", "value" => value } } })

    def add_request(key, operation:, effects:, state: "pending", origin: job)
      request = authorization_request(deduplication_key: key)
      request.update!(state:, origin:)
      request.authorization_items.create!(item_attributes.merge(operation:, effects:, invocation_fingerprint: key))
      request
    end

    it "filters before counting and pagination, combining filters with AND" do
      stub_const("Api::V1::App::PermissionRequestsController::PER_PAGE", 2)
      60.times { |i| add_request("noise-#{i}", operation: "send@v1", effects: [ "communication" ]) }
      target = add_request("needle", operation: "delete@v1", effects: [ "destructive" ], state: "confirmed")

      get "/api/v1/app/permission_requests", params: { q: q([ "effect", [ "destructive" ] ]) }
      body = JSON.parse(response.body)
      expect(body.fetch("requests").map { |r| r["id"] }).to eq([ target.id ])
      expect(body.fetch("pagination")).to include("total" => 1, "total_pages" => 1)

      get "/api/v1/app/permission_requests", params: { q: q([ "action", [ "delete@v1" ] ], [ "state", [ "pending" ] ]) }
      expect(JSON.parse(response.body).fetch("requests")).to be_empty

      get "/api/v1/app/permission_requests", params: { q: q([ "action", [ "delete@v1" ] ], [ "state", [ "confirmed" ] ], [ "origin_type", [ "Job" ] ],
        [ "subject", [ "User:#{user.id}" ] ]) }
      expect(JSON.parse(response.body).fetch("requests").map { |r| r["id"] }).to eq([ target.id ])

      get "/api/v1/app/permission_requests", params: { q: q([ "state", [ "pending" ] ]), page: 2 }
      body = JSON.parse(response.body)
      expect(body.fetch("pagination")).to include("page" => 2, "total" => 60, "total_pages" => 30)
      expect(body.fetch("requests").length).to eq(2)
    end

    it "returns labeled, visibility-safe options for the whole scope and humanized presentation" do
      add_request("one", operation: "send@v1", effects: [ "communication" ])
      other = Factories.user
      ChatPendingAction.create!(request_kind: "authorization_request", user: other, origin: other, subject: other, purpose: "Invisible", deduplication_key: "other-user")
        .authorization_items.create!(item_attributes.merge(operation: "hidden@v1", effects: [ "financial" ]))

      get "/api/v1/app/permission_requests", params: { q: q([ "state", [ "confirmed" ] ]) }
      body = JSON.parse(response.body)
      expect(body.fetch("requests")).to be_empty
      options = body.fetch("filter_options")
      expect(options.fetch("effect")).to eq([ { "value" => "communication", "label" => "send a message" } ])
      expect(options.fetch("action").map { |o| o["value"] }).to eq([ "send@v1" ])
      expect(options.fetch("origin_type")).to eq([ { "value" => "Job", "label" => "Job" } ])
      expect(options.fetch("subject").map { |o| o["value"] }).to eq([ "User:#{user.id}" ])
      expect(options.fetch("state").map { |o| o["label"] }).to include("Pending", "Approved", "Denied")
      expect(response.body).not_to include("hidden@v1", "financial", "spend money")
    end
  end

  it "presents a request with plain-English wording and no raw keys" do
    request = authorization_request
    request.authorization_items.create!(item_attributes.merge(effects: [ "communication" ], decisive_rule: { "source" => "role_default", "policy" => "ask" }))

    get "/api/v1/app/permission_requests"

    presentation = JSON.parse(response.body).fetch("requests").first.fetch("presentation")
    expect(presentation).to include("statement" => "Publish a status update", "consequences" => [ "send a message" ],
      "why_approval_required" => "Agents of this kind need your approval before doing this.")
    expect(presentation.to_json).not_to match(/communication\.chat|send@v1|role_default/)
  end

  def authorization_request(origin: job, deduplication_key: "permission-inbox-spec")
    ChatPendingAction.create!(request_kind: "authorization_request", user:, repository:, origin:,
      subject: user, runtime_role: "implementer", purpose: "Publish a status update",
      deduplication_key:)
  end

  # A real coworker tool request, so approving it dispatches the recorded call.
  def executable_authorization_request(key)
    agent = Coworkers::Coworker.create!(owner_user: user, name: key, handle: key, workspace_repo: repository.remote_url)
    chat = ChatSession.create!(user:, repository:, title: key)
    descriptor = McpToolRegistry.entries(surface: :coworker).find { |entry| entry.tool_name == "list_chats" }.descriptor
    context = McpToolContext.new(surface: :chat, role: AgentRole::COWORKER_CHAT, user:, repository:, chat_session: chat, agent_actor: agent)
    arguments = { page: 1, chat_scope: "global" }
    Permissions::AuthorizationRequest.new(context:, descriptor:, arguments:, force_request: true, purpose: "List chats",
      action: "coworker_tool_call", payload: { tool_name: "list_chats", arguments: arguments.except(:chat_scope) }).call.request
  end

  def item_attributes
    {
      kind: "operation", capability: "communication.chat@v1", capability_version: 1,
      operation: "send@v1", operation_version: 1, resource_type: "job",
      resource_scope: {}, normalized_arguments: {}, invocation_fingerprint: "fingerprint",
      effects: [], policy_chain: [], decisive_rule: {}, requested_durations: %w[invocation job]
    }
  end
end
