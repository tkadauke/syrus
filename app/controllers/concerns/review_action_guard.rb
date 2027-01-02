module ReviewActionGuard
  extend ActiveSupport::Concern

  private

  # Keep the existing controllers as the only mutation paths. A palette
  # invocation additionally pins the actor, record, revision and nested IDs.
  def guard_review_action
    return yield unless params.key?(:review_action)

    guard = params.expect(review_action: [ :provider, :account, :type, :id, :revision ])
    return head :conflict if current_invocation_context || guard[:account] != Current.user.id

    key = action_name == "create" ? "override_outcome" : action_name
    key = "rerun_graders" if key == "retry_step" && params[:mode] == "rerun_graders"
    job = policy_scope(Job).find_by(id: params[:job_id])
    return head :conflict unless job

    job.with_lock do
      subject = if ::Actions::Review::Visual::KEYS.include?(key)
        return head :conflict unless guard[:type] == "job" && guard[:id] == job.id.to_s

        availability = ::Actions::Dispatch.new(Current.user, {
          provider: guard[:provider], account: guard[:account], route: "/jobs/#{job.id}", current: guard.to_h, selection: []
        }).discover
        return head :conflict unless availability&.fetch(:rows)&.include?(key:, disabled: nil)

        ::Actions::Review::Visual.new(Current.user, job)
      else
        ::Actions::Providers::Review.resolve(Current.user, key, guard, jobs: policy_scope(Job).where(id: job.id))
      end
      return head :conflict unless subject
      subject.lock_for_action!
      return head :conflict unless subject.revision == guard[:revision] && subject.commands([ key ])[key] == true
      return head :conflict unless review_action_matches?(subject.details(key), key)

      yield
    end
  end

  def review_action_matches?(details, key)
    return false if key == "override_outcome" && !params[:fingerprint_digest].in?(details.fetch(:fingerprints))
    return false if key == "rerun_graders" && (!details[:batch] || details[:batch] != params[:batch])
    return false if key == "retry_step" && params[:mode].present?
    return false if key == "override_landing_blocker" && (params[:reason].blank? || params[:blocker_key] != details[:blocker_key])

    { run_id: :run_id, source_run_id: :run_id, workflow_id: :workflow_id, id: :comment_id }.all? do |param, field|
      !params.key?(param) || params[param].to_s == details[field].to_s
    end
  end
end
