module IosRuntimeRecords
  def connect_ios_worker(key, tools: %w[idb idb_companion])
    link = RuntimeRelay::Hub::Link.new(authorized_key: key, transmit: ->(_) { })
    link.receive(RuntimeRelay::Protocol.encode(:ctl, :hello, worker_key: key, handlers: [ "ios_simulator" ], sessions: [],
      capabilities: { "os" => [ "macos" ], "runtime" => [ "ios_simulator" ], "toolchain" => tools }))
    RuntimeRelayDaemon.connected.find_by!(worker_key: key)
  end

  def ios_chat
    ChatSession.create!(user: user, repository: repository, mode: "coding")
  end

  def ios_session(workspace_ref:, worker: "mac-1", metadata: {}, **attrs)
    provider = Ios::RuntimeSessionProvider
    RuntimeSession.create!(repository: repository, workspace_ref: workspace_ref, provider_key: provider.provider_key,
      display_name: provider.display_name, state: "starting", capabilities: provider.capabilities(repository, {}),
      metadata: metadata.merge("relay_worker_key" => worker).compact, **attrs)
  end
end
