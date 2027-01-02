class RuntimeControlLease < ApplicationRecord
  STATES = %w[ active released cancelled expired ].freeze
  OWNERS = %w[ none user agent ].freeze
  MODES = %w[ observe_only input build lifecycle ].freeze

  # observe_only never takes a lease (the operator can always observe); input
  # is serialized on its own so agent/user pointer-keyboard-touch events never
  # interleave, while build and lifecycle operations share a second, separate
  # serialization group per DOC-17 ("build/reload and lifecycle operations
  # should be serialized separately from input").
  SERIALIZATION_GROUPS = {
    "input" => "input",
    "build" => "build_lifecycle",
    "lifecycle" => "build_lifecycle"
  }.freeze

  MIN_DURATION = 15.seconds
  MAX_DURATION = 60.seconds
  DEFAULT_DURATION = 30.seconds

  # JobLog is the app's existing durable, queryable audit-event convention —
  # used across Job/Workflow/Run/Step lifecycle transitions — so lease
  # lifecycle and input events are appended there instead of inventing a
  # parallel log. Only sessions attached to a Run (e.g. a visual-review or
  # other workflow-driven session) have a JobLog to write into; chat-only
  # Coding Mode sessions rely on the lease rows themselves (append-only,
  # nothing is ever deleted or overwritten past its terminal state) plus the
  # live ActionCable broadcast below for real-time visibility.
  AUDIT_KIND = "runtime_control_lease"

  belongs_to :runtime_session

  validates :owner, inclusion: { in: OWNERS }
  validates :mode, inclusion: { in: MODES }
  validates :state, inclusion: { in: STATES }
  # Belt-and-suspenders: the DB-level unique index on active_group_key is the
  # actual concurrency guarantee (see the migration and .acquire! below); this
  # validation just turns the common, non-concurrent case into a normal
  # ActiveRecord::RecordInvalid instead of a raw DB error.
  validates :active_group_key, uniqueness: true, allow_nil: true

  before_validation :sync_active_group_key
  after_create_commit :handle_acquired

  scope :in_state, ->(state) { where(state: state) }
  scope :active, -> { where(state: "active").where("expires_at IS NULL OR expires_at > ?", Time.current) }
  scope :held_by, ->(owner) { where(owner: owner) }
  scope :for_mode, ->(mode) { where(mode: mode) }

  class Conflict < StandardError; end
  class ControlRequired < StandardError
    attr_reader :code

    def initialize(code, message)
      @code = code
      super("#{code}: #{message}")
    end
  end
  class NotCancellable < StandardError; end
  class NotRenewable < StandardError; end

  # Acquires a new lease for a runtime session, raising Conflict when another
  # active lease already holds the same serialization group (input, or
  # build/lifecycle). observe_only never requires a lease at all.
  #
  # Concurrency: a `SELECT ... FOR UPDATE` conflict check can't lock rows that
  # don't exist yet, so it can't stop two concurrent callers who both observe
  # "no active lease" from both inserting one. The actual guarantee comes from
  # `active_group_key`'s DB-level unique index (see migration) -- two
  # concurrent `create!`s for the same group can never both succeed,
  # regardless of transaction isolation level, because uniqueness is enforced
  # against the index's current state at INSERT time, not either transaction's
  # read snapshot. `reap_stale_holder!` is a best-effort convenience so a
  # lease that has merely timed out (DOC-17: "leases should be short-lived and
  # auto-expire") doesn't wedge the group until something calls #expire! --
  # it is not required for correctness.
  def self.acquire!(runtime_session:, owner:, mode:, owner_ref: nil, reason: nil, duration_seconds: nil, cancellable: true)
    raise ArgumentError, "observe_only does not require a lease" if mode == "observe_only"

    group = SERIALIZATION_GROUPS.fetch(mode) { raise ArgumentError, "unknown mode #{mode.inspect}" }
    duration = (duration_seconds || DEFAULT_DURATION).to_i.clamp(MIN_DURATION.to_i, MAX_DURATION.to_i)

    transaction do
      runtime_session.lock!
      if runtime_session.state.in?(%w[stopping stopped])
        raise Conflict, "runtime session #{runtime_session.id} is #{runtime_session.state} and cannot grant control"
      end

      reap_stale_holder!(runtime_session: runtime_session, group: group)

      begin
        create!(
          runtime_session: runtime_session,
          owner: owner,
          owner_ref: owner_ref,
          mode: mode,
          reason: reason,
          state: "active",
          acquired_at: Time.current,
          expires_at: duration.seconds.from_now,
          cancellable: cancellable
        )
      rescue ActiveRecord::RecordNotUnique
        raise Conflict, "runtime session #{runtime_session.id} already has an active #{group} lease"
      rescue ActiveRecord::RecordInvalid => e
        raise unless e.record.errors.of_kind?(:active_group_key, :taken)
        raise Conflict, "runtime session #{runtime_session.id} already has an active #{group} lease"
      end
    end
  end

  # Ends every kind of control when provider teardown has succeeded. The
  # session-row lock is shared with acquisition, so a lease acquisition either
  # finishes before stopping begins and is revoked here, or observes the
  # stopping/stopped state and is rejected. Call this in the same transaction
  # that exposes the final stopped state.
  def self.revoke_for_stop!(runtime_session:, reason: "runtime session stopped")
    transaction do
      runtime_session.lock!
      runtime_session.runtime_control_leases.in_state("active").lock.map do |lease|
        lease.abort!(reason: reason)
      end
    end
  end

  private_class_method def self.reap_stale_holder!(runtime_session:, group:)
    group_modes = SERIALIZATION_GROUPS.select { |_, g| g == group }.keys
    holder = runtime_session.runtime_control_leases.in_state("active").where(mode: group_modes).lock.first
    holder.expire! if holder&.expired_by_time?
  end

  # Revokes the runtime session's active agent lease(s), bypassing the
  # `cancellable` cooperation flag. Input takeover is immediate; an abort that
  # races an already-dispatched provider mutation waits on ControlBarrier so
  # no provider mutation can begin after the abort returns. No-op (returns an
  # empty array) when the agent holds no active lease.
  # A confirmed takeover validates its target after waiting for both locks.
  # Acquire the replacement in the same transaction so failure restores the holder.
  def self.abort_agent_control!(runtime_session:, reason: nil, input_only: false, guard: nil)
    RuntimeSessions::ControlBarrier.call(runtime_session) do
      runtime_session.with_lock(requires_new: true) do
        next if guard && !guard.call

        agents = runtime_session.runtime_control_leases.active.held_by("agent")
        agents = agents.for_mode("input") if input_only
        revoked = agents.lock.map { |lease| lease.abort!(reason: reason) }
        block_given? ? yield : revoked
      end
    end
  end

  # Keep authorization and delivery inside the same session-row lock used by
  # operator aborts. A takeover therefore either wins before delivery starts,
  # or waits for an already-authorized event to finish before it returns.
  def self.with_agent_input_control(runtime_session, owner_ref: :any)
    with_input_control(runtime_session, owner: "agent", owner_ref: owner_ref) { |lease| yield lease }
  end

  # Keep provider authorization and delivery in the same session-row lock for
  # every caller identity. Besides making operator input atomic with a later
  # controller acquisition, resolving by owner here prevents a caller from
  # borrowing the other side's lease.
  def self.with_input_control(runtime_session, owner:, owner_ref: nil)
    raise ArgumentError, "unknown runtime control owner #{owner.inspect}" unless owner.in?(%w[user agent])

    transaction do
      runtime_session.lock!
      leases = runtime_session.runtime_control_leases.active.held_by(owner).for_mode("input")
      leases = leases.where(owner_ref: owner_ref) unless owner_ref == :any
      lease = leases.first
      return unless lease

      yield lease
    end
  end

  # Release only the named controller's leases while holding the same session
  # row lock used by input delivery. An input release therefore either wins
  # before admission or waits until an admitted device mutation has returned.
  def self.release_control!(runtime_session:, owner:, owner_ref:)
    raise ArgumentError, "unknown runtime control owner #{owner.inspect}" unless owner.in?(%w[user agent])

    transaction do
      runtime_session.lock!
      runtime_session.runtime_control_leases.active.held_by(owner).where(owner_ref: owner_ref).map(&:release!)
    end
  end

  # Resolves the exact, still-active agent lease authorizing a provider
  # mutation. Ownership includes owner_ref: a lease acquired by a different
  # chat/Run is not transferable merely because both controllers are agents.
  # The session lock serializes this decision with operator abort/revocation.
  def self.require_agent_control!(runtime_session:, mode:, owner_ref:)
    rejection = nil
    lease = transaction do
      runtime_session.lock!
      group = SERIALIZATION_GROUPS.fetch(mode)
      group_modes = SERIALIZATION_GROUPS.select { |_, candidate| candidate == group }.keys
      holders = runtime_session.runtime_control_leases.in_state("active").where(mode: group_modes).to_a
      holders.select(&:expired_by_time?).each(&:expire!)
      active = holders.select(&:active?)

      held = active.find { |candidate| candidate.owner == "agent" && candidate.owner_ref == owner_ref && candidate.mode == mode }
      next held if held

      code, message = control_rejection(active:, runtime_session:, mode:, owner_ref:)
      audit!(runtime_session:, action: "control_rejected", details: { code:, mode:, owner_ref: })
      rejection = ControlRequired.new(code, message)
      nil
    end
    raise rejection if rejection

    lease
  end

  # Rechecks the exact lease while the caller holds the RuntimeSession row
  # lock that also serializes operator aborts. This closes the interval between
  # tool-level authorization and starting the durable provider operation.
  def self.require_active_operation_control!(lease)
    lease.reload
    if lease.expired_by_time?
      lease.expire!
      raise ControlRequired.new("lease_expired", "the agent-owned #{lease.mode} lease for runtime session #{lease.runtime_session_id} expired; acquire a new lease")
    end
    return lease if lease.state == "active" && lease.owner == "agent"

    raise ControlRequired.new(
      "lease_required",
      "acquire an agent-owned #{lease.mode} lease for runtime session #{lease.runtime_session_id} with runtime_acquire_control before retrying"
    )
  end

  private_class_method def self.control_rejection(active:, runtime_session:, mode:, owner_ref:)
    if active.any? { |lease| lease.owner != "agent" || lease.owner_ref != owner_ref }
      [ "lease_wrong_owner", "runtime session #{runtime_session.id} control is held by another controller; acquire an agent-owned #{mode} lease after it is released" ]
    elsif active.any?
      [ "lease_wrong_mode", "runtime session #{runtime_session.id} requires an agent-owned #{mode} lease; release the current lease and call runtime_acquire_control with mode: \"#{mode}\"" ]
    elsif runtime_session.runtime_control_leases.where(owner: "agent", owner_ref:, mode: mode, state: "expired").exists?
      [ "lease_expired", "the agent-owned #{mode} lease for runtime session #{runtime_session.id} expired; acquire a new lease" ]
    else
      [ "lease_required", "acquire an agent-owned #{mode} lease for runtime session #{runtime_session.id} with runtime_acquire_control before retrying" ]
    end
  end

  # A workflow Run (a visual review) that started a Runtime Session for
  # itself is that session's controller. It holds input control without
  # having to ask for it: its tool surface never offers runtime_acquire_control
  # for browser sessions, and before this every browser input it sent was
  # refused, so reviewers skipped and their steps passed unreviewed.
  #
  # The lease still serializes controllers. An operator who took control
  # wins: this returns nil and the input is rejected as before, until they
  # release it or let it lapse and the Run's next input re-acquires control.
  # An agent lease already on the session is the Run's own -- only the Run
  # that started a session reaches it as an agent, including through an
  # explicit runtime_acquire_control -- so it is reused, and renewed in place
  # while the Run keeps sending input, never raced with a second lease.
  RUN_RENEW_WITHIN = 15.seconds

  def self.run_owner_ref(run) = "visual_review_run:#{run.id}"

  def self.ensure_run_input_control!(runtime_session:, run:)
    return unless run && runtime_session && runtime_session.run_id == run.id

    transaction do
      runtime_session.lock!
      holders = runtime_session.runtime_control_leases.active.for_mode("input").to_a
      return if holders.any? { |lease| lease.owner != "agent" }

      held = holders.first
      if held
        held.renew! if held.expires_at.present? && held.expires_at <= RUN_RENEW_WITHIN.from_now
        return held
      end

      acquire!(runtime_session: runtime_session, owner: "agent", owner_ref: run_owner_ref(run), mode: "input",
               reason: "visual review controls the runtime session it started")
    end
  rescue Conflict, NotRenewable
    nil
  end

  # Whether any agent input on a Runtime Session belonging to this Run was
  # refused for lack of control. A review whose input was refused did not
  # exercise the preview, whatever verdict it then submitted.
  def self.input_rejected_for_run?(run)
    return false unless run

    JobLog.where(run_id: run.id, kind: AUDIT_KIND).where("chunk LIKE ?", "% action=input_rejected%").exists?
  end

  # Audits an input event rejected for lack of an active lease — there is no
  # lease row to attach it to, so this writes directly against the session.
  def self.audit_input_rejected!(runtime_session:, event:, sensitive: false)
    audit!(runtime_session: runtime_session, action: "input_rejected",
           details: RuntimeInputRedaction.call(event, sensitive: sensitive))
  end

  def active?
    state == "active" && !expired_by_time?
  end

  def expired_by_time?
    expires_at.present? && expires_at <= Time.current
  end

  def release!
    update!(state: "released", released_at: Time.current)
    finish(event: "release")
    self
  end

  # Cooperative cancellation — refuses when the lease was acquired as
  # non-cancellable. Use `abort!` for the operator emergency-stop path, which
  # must succeed regardless.
  def cancel!(reason: nil)
    raise NotCancellable, "lease #{id} is not cancellable" unless cancellable?

    update!(state: "cancelled", cancel_reason: reason, released_at: Time.current)
    finish(event: "cancel")
    self
  end

  # Operator abort — always succeeds, independent of `cancellable`, and
  # independent of any cooperation from the agent.
  def abort!(reason: nil)
    update!(state: "cancelled", cancel_reason: reason || "aborted by operator", released_at: Time.current)
    finish(event: "abort")
    self
  end

  def expire!
    return self unless state == "active"

    update!(state: "expired", released_at: Time.current)
    finish(event: "expire")
    self
  end

  # Heartbeat/renewal — extends this same lease's expiry in place instead of
  # releasing and re-acquiring, so a sustained operator Take Control session
  # (Coding Mode Runtime panel) doesn't need a release/acquire gap that could
  # let another party grab the serialization group in between. Only the
  # still-active holder may renew; a lease that already expired or was
  # aborted/released/cancelled must go through acquire! again like any other
  # new claim, per DOC-17's "leases should be short-lived and auto-expire" --
  # renewal keeps that ceiling per-renewal, it doesn't lift it.
  def renew!(duration_seconds: nil)
    raise NotRenewable, "lease #{id} is not active" unless active?

    duration = (duration_seconds || DEFAULT_DURATION).to_i.clamp(MIN_DURATION.to_i, MAX_DURATION.to_i)
    update!(expires_at: duration.seconds.from_now)
    notify_channel(event: "renew")
    self
  end

  # Records audit evidence for a delivered input event. Typed text that is or
  # may be a secret is recorded as a redaction marker plus its length
  # (RuntimeInputRedaction); pass sensitive: true when the provider knows the
  # target is a credential field or prompt.
  def record_input!(event = nil, sensitive: false, **fields)
    details = RuntimeInputRedaction.call(event || fields, sensitive: sensitive)
    self.class.send(:audit!, runtime_session: runtime_session, action: "input", lease: self, details: details)
    notify_channel(event: "input", details: details)
    self
  end

  private_class_method def self.audit!(runtime_session:, action:, lease: nil, details: nil)
    run = runtime_session.run
    return unless run

    JobLog.append!(run: run, kind: AUDIT_KIND, chunk: audit_line(runtime_session, action, lease, details))
  end

  private_class_method def self.audit_line(runtime_session, action, lease, details)
    parts = [ "runtime_control_lease", "session=#{runtime_session.id}", "action=#{action}" ]
    if lease
      parts << "lease=#{lease.id}"
      parts << "owner=#{lease.owner}"
      parts << "mode=#{lease.mode}"
      parts << "reason=#{lease.reason}" if lease.reason.present?
    end
    parts << "details=#{details.to_json}" if details.present?
    parts.join(" ")
  end

  private

  # Mirrors WorkUnitLock#active_lock_key: non-nil only while this lease
  # currently holds its serialization group, so the unique index only ever
  # rejects a genuine second holder of the same group.
  def sync_active_group_key
    group = SERIALIZATION_GROUPS[mode]
    self.active_group_key = (state == "active" && group) ? "#{runtime_session_id}:#{group}" : nil
  end

  def handle_acquired
    self.class.send(:audit!, runtime_session: runtime_session, action: "acquire", lease: self)
    notify_channel(event: "acquire")
  end

  def finish(event:)
    self.class.send(:audit!, runtime_session: runtime_session, action: event, lease: self)
    self.class.current_transaction.after_commit { notify_channel(event: event) }
  end

  def notify_channel(event:, details: nil)
    ActionCable.server.broadcast(
      "runtime_session_#{runtime_session_id}_control",
      { type: event, lease_id: id, owner: owner, owner_ref: owner_ref, mode: mode, reason: reason, details: details }
    )
  end
end
