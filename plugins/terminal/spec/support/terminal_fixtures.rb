module TerminalFixtures
  def terminal_session(user: self.user, **attrs)
    Terminal::Session.create!(user: user, name: "Shell", working_directory: Rails.root.to_s, started_at: Time.current, **attrs)
  end

  def coding_chat(user: self.user, **attrs)
    ChatSession.create!(user: user, mode: "coding", **attrs)
  end

  def live_worker_queue!(queue_name, hostname: "syrus-worker-1")
    ensure_solid_queue_test_tables!
    SolidQueue::Process.create!(
      hostname: hostname, kind: "worker", last_heartbeat_at: Time.current,
      metadata: { "queues" => [ queue_name, "chat", "runs" ] },
      name: "#{hostname}:1", pid: 123, created_at: Time.current
    )
    InstanceVersion.create!(
      hostname: hostname, role: "worker", version: "test", started_at: Time.current,
      last_heartbeat_at: Time.current, data_root_path: "/syrus-data/#{hostname}"
    )
  end
end
