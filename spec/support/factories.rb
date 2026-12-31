module Factories
  module_function

  DEFAULT_PASSWORD = "supersecret"

  def user(**attrs)
    if attrs.key?(:admin) && !attrs.key?(:global_role)
      attrs = attrs.merge(global_role: attrs[:admin] ? "admin" : "user")
    end
    attrs = attrs.except(:admin)
    # Every factory user shares one password, and hashing it -- BCrypt even at
    # its test cost -- was a tenth of what a user cost. A given password or
    # digest is still hashed or stored as given.
    credentials = attrs.key?(:password) || attrs.key?(:password_digest) ? {} : { password_digest: default_password_digest }

    User.create!({ email_address: "user-#{SecureRandom.hex(4)}@example.com" }.merge(credentials, attrs))
  end

  # Hashed by the model itself, so the digest has whatever cost and format
  # has_secure_password would give the default password.
  def default_password_digest
    @default_password_digest ||= User.new(password: DEFAULT_PASSWORD).password_digest
  end

  def codex_auth_json(access_token: "access-token", refresh_token: "refresh-token", id_token: "id-token")
    JSON.generate(
      "auth_mode" => "chatgpt",
      "tokens" => {
        "id_token" => id_token,
        "access_token" => access_token,
        "refresh_token" => refresh_token
      },
      "last_refresh" => "2026-05-08T00:00:00Z"
    )
  end

  def repository(**attrs)
    Repository.create!({
      user: attrs[:user] || user,
      owner: "acme",
      name: "widgets-#{SecureRandom.hex(6)}"
    }.merge(attrs))
  end

  def epic(**attrs)
    repo = attrs[:repository] || repository(user: attrs[:user] || user)
    Epic.create!({
      user: attrs[:user] || repo.user,
      repository: repo,
      title: "Epic #{SecureRandom.hex(2)}"
    }.merge(attrs))
  end

  def installation(**attrs)
    Installation.create!({
      user: attrs[:user] || user,
      github_installation_id: SecureRandom.random_number(1_000_000_000),
      account_login: "acme",
      account_id: SecureRandom.random_number(1_000_000_000),
      account_type: "Organization",
      installed_at: Time.current
    }.merge(attrs))
  end

  def cron_template(**attrs)
    template_user = attrs[:user] || user
    validation_repository = attrs.delete(:skill_validation_repository)
    validation_repository ||= repository(user: template_user) if attrs[:skill_name].present?
    ScheduledTasks::CronTemplate.create!({
      user: template_user,
      name: "Weekly maintenance",
      prompt: "Keep things tidy.",
      cron_expression: "0 9 * * 1",
      pr_pileup_policy: "skip",
      skill_validation_repository: validation_repository
    }.merge(attrs))
  end

  def job(**attrs)
    repo = attrs[:repository] || repository
    owner = attrs.key?(:user) ? attrs[:user] : repo.user
    owner_attrs = attrs.key?(:owner_user) || attrs.key?(:owner_user_id) ? {} : { owner_user: owner }
    job = Job.create!({
      user: owner,
      repository: repo,
      issue_number: 42
    }.merge(owner_attrs).merge(attrs))
    job.advance_after_triage! if job.may_advance_after_triage?
    job.association(:workflows).reset
    job.association(:runs).reset
    job
  end

  # Creates only the Job row, without the model's issue-job after_create
  # workflow. Use this for list/filter specs that don't assert workflow or
  # run behavior; use `job` when the initial Workflow/Run graph matters.
  def job_record(**attrs)
    repo = attrs[:repository] || repository(user: attrs[:user] || user)
    desired_state = attrs.key?(:state) ? attrs[:state] : "queued"
    owner = attrs.key?(:user) ? attrs[:user] : repo.user
    owner_attrs = attrs.key?(:owner_user) || attrs.key?(:owner_user_id) ? {} : { owner_user: owner }

    create_attrs = {
      user: owner,
      repository: repo,
      issue_number: 42
    }.merge(owner_attrs).merge(attrs).merge(state: "closed")

    job = Job.create!(create_attrs)
    if desired_state != "closed"
      updates = { state: desired_state }
      updates[:finished_at] = attrs[:finished_at] if attrs.key?(:finished_at)
      updates[:closure_reason] = attrs[:closure_reason] if attrs.key?(:closure_reason)
      # An approved or landing Job was approved by someone: record it the way
      # Job#approve! does, unless the spec says otherwise (a key given
      # explicitly, even nil, is kept as written).
      if %w[approved landing].include?(desired_state.to_s)
        updates[:approved_at] = Time.current unless attrs.key?(:approved_at)
        updates[:approved_via] = "operator" unless attrs.key?(:approved_via)
      end
      job.update_columns(updates)
      job.reload
    end
    job
  end

  # Creates a lightweight Job with the minimal Workflow/Step/Run graph used by
  # serializers and request specs. This avoids the full WorkUnits launcher and
  # workflow-template callback chain when a spec only needs `current_run`,
  # `latest_workflow`, or a mutable Run row.
  def job_with_run(**attrs)
    workflow_attrs = attrs.delete(:workflow_attrs) || {}
    step_attrs = attrs.delete(:step_attrs) || {}
    run_attrs = attrs.delete(:run_attrs) || {}
    job = job_record(**attrs)
    workflow = Workflow.create!({
      job: job,
      user: job.user,
      trigger_kind: run_attrs[:trigger_kind] || workflow_attrs[:trigger_kind] || "initial",
      agent_provider: job.agent_provider,
      priority: job.priority,
      state: workflow_attrs.fetch(:state, "queued")
    }.merge(workflow_attrs.except(:trigger_kind, :state)))
    step = Step.create!({
      workflow: workflow,
      kind: step_attrs.fetch(:kind, "implement"),
      position: step_attrs.fetch(:position, 0),
      state: step_attrs.fetch(:state, "queued")
    }.merge(step_attrs.except(:kind, :position, :state)))
    run_state = run_attrs.fetch(:state, "queued")
    run = Run.create!({
      job: job,
      step: step,
      trigger_kind: workflow.trigger_kind,
      agent_provider: workflow.agent_provider,
      state: "skipped"
    }.merge(run_attrs.except(:state)))
    run.update_columns(state: run_state, created_at: run.created_at, updated_at: Time.current) if run_state != "skipped"
    job.association(:workflows).reset
    job.association(:runs).reset
    job
  end

  def job_pin(**attrs)
    pin_user = attrs[:user]
    pinned_job = attrs[:job] || job(repository: repository(user: pin_user || user))
    JobPin.create!({
      user: pin_user || pinned_job.user,
      job: pinned_job
    }.merge(attrs))
  end

  # JobDependency validates that same-Epic edges form a single chain (no
  # fan-in/fan-out) on every create/update. That check only guards *new*
  # rows going forward — existing non-linear structure (e.g. from before
  # this validation existed, or on Epics the DAG-capable landing/restack
  # services already serve) is left alone. Use this instead of
  # `JobDependency.create!` when a spec needs to simulate such a
  # pre-existing fan-in/fan-out edge to exercise that downstream behavior.
  def legacy_job_dependency(**attrs)
    dependency = JobDependency.new({ source: "manual", satisfaction_mode: "success" }.merge(attrs))
    dependency.save!(validate: false)
    dependency
  end

  def mysql_connection(**attrs)
    MysqlConnection.create!({
      label: "Connection #{SecureRandom.hex(2)}",
      host: "127.0.0.1",
      port: 3306,
      username: "root"
    }.merge(attrs))
  end

  def kubernetes_cluster(**attrs)
    KubernetesCluster.create!({
      label: "Cluster #{SecureRandom.hex(2)}",
      api_server_url: "https://k8s.example.com:6443"
    }.merge(attrs))
  end

  def tag(**attrs)
    Tag.create!({
      user: attrs[:user] || user,
      name: "tag-#{SecureRandom.hex(2)}",
      color: "gray"
    }.merge(attrs))
  end

  def platform_identity(**attrs)
    PlatformIdentity.create!({
      user: attrs[:user] || user,
      platform: "slack",
      external_id: SecureRandom.random_number(1_000_000_000).to_s,
      external_handle: "@testuser",
      linked_at: Time.current
    }.merge(attrs))
  end

  def theme_tokens
    mode_tokens = Theme::TOKEN_KEYS.index_with { |_key| "#111827" }
    { "light" => mode_tokens, "dark" => mode_tokens }
  end

  def theme(**attrs)
    Theme.create!({
      name: "Test Theme",
      slug: "test-theme-#{SecureRandom.hex(4)}",
      built_in: false,
      tokens: theme_tokens
    }.merge(attrs))
  end

  # Returns the auto-created initial Run on a fresh Job, or builds an
  # extra Run on an existing Job (use `job:` and pass a different
  # trigger_kind, e.g. trigger_kind: "pr_comment").
  def run(**attrs)
    if attrs[:job]
      Run.create!({ trigger_kind: "initial" }.merge(attrs))
    else
      job(**attrs).initial_run
    end
  end
end

RSpec.configure do |config|
  config.include Factories
end
