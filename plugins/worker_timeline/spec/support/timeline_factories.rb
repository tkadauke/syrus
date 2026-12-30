# Timeline queries need historical attempts on the same Job, including stale
# descendants that a normal launch would reconcile. Keep their ownership and
# trigger defaults here so each example specifies only the history it needs.
module TimelineFactories
  def timeline_workflow(job:, trigger_kind: "initial", state: "running", **attrs)
    job.workflows.create!(user: job.user, agent_provider: job.agent_provider, priority: job.priority,
                          trigger_kind:, state:, **attrs)
  end

  def timeline_step(workflow, kind: "implement", position: 1, state: "running", **attrs)
    workflow.steps.create!(kind:, position:, state:, **attrs)
  end

  def timeline_run(step, state: "running", agent_provider: "codex", **attrs)
    workflow = step.workflow
    Factories.run(job: workflow.job, user: workflow.user, step:, trigger_kind: workflow.trigger_kind, agent_provider:, state:, **attrs)
  end

  def timeline_process(hostname:, command:, run: nil, kind: "agent", started_at: 1.minute.ago, **attrs)
    SpawnedProcess.create!(hostname:, command:, run:, workflow: run&.step&.workflow, kind:, started_at:, **attrs)
  end

  def timeline_instance(hostname:)
    InstanceVersion.create!(hostname:, role: "worker", version: "abc123", started_at: 1.hour.ago, last_heartbeat_at: 1.minute.ago)
  end

  def solid_queue_process(kind: "Worker", hostname:, pid:, metadata: {}, last_heartbeat_at: Time.current)
    SolidQueue::Process.create!(kind: kind, name: "#{kind.downcase}-#{pid}", hostname: hostname, pid: pid, last_heartbeat_at: last_heartbeat_at, created_at: Time.current, metadata: metadata)
  end

  def create_health_sample(hostname:, worker_storage_key:, cpu_used_percent:, memory_used_percent:, io_pressure_some:, io_pressure_full: nil)
    WorkerHostHealthSample.create!(hostname: hostname, worker_storage_key: worker_storage_key, role: "worker", version: "abc123", observed_at: 1.minute.ago, cpu_used_percent: cpu_used_percent, memory_used_percent: memory_used_percent, io_pressure_some: io_pressure_some, io_pressure_full: io_pressure_full)
  end
end
