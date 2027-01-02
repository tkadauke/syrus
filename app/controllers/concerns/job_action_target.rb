# Actions reuse the Job endpoints, including their own authorization and errors.
# Bind a palette request to its original account, command and Job revision.
module JobActionTarget
  extend ActiveSupport::Concern

  class_methods do
    def guard_job_actions(**commands)
      around_action only: commands.keys, if: -> { params.key?(:job_action) } do |controller, action|
        controller.with_job_action_target(Array(commands.fetch(controller.action_name.to_sym)), &action)
      end
    end
  end

  def with_job_action_target(commands)
    key = params[:job_action]
    owner = Actions::Providers::JobCollaboration.new(Current.user)
    return stale_action unless commands.include?(key) && params[:action_account] == Current.user.id.to_s && !current_invocation_context

    id = request.path_parameters[:job_id] || request.path_parameters[:id]
    id = AgentQuestion.active.joins(:run).where(id: params[:id]).pick("runs.job_id") if key == "answer"
    return stale_action unless id.to_s == params[:action_job]

    check = lambda do |job|
      return stale_action unless job && job.entity_revision.to_s == params[:action_revision] && owner.available(job, only: key)[key] == true

      if key == "move"
        details = Actions::JobOptions.new(Current.user, job, owner).for(key, "")
        return stale_action unless details[:summary] == params[:review]
      end
      return stale_action if key == "removeDependency" && !owner.manual_jobs(job).exists?(id: params[:dependency_id])
      return stale_action if key == "removeEpicDependency" && !owner.manual_epics(job).exists?(depends_on_epic_id: params[:depends_on_epic_id])
      return stale_action if key == "removeTag" && !job.tags.exists?(id: params[:tag_id], user_id: Current.user.id)

      yield
    end

    # Git, storage and chat work retain the owner's transaction boundaries.
    if %w[plan unland move discussion failure attach answer feedback].include?(key)
      check.call(owner.scope.find_by(id: id))
    else
      Job.transaction do
        epic_id = owner.scope.where(id: id).pick(:epic_id)
        Epic.lock.find(epic_id) if epic_id
        job = owner.scope.lock.find_by(id: id)
        check.call(job)
        job.reload(lock: true).save! if response.successful? && %w[addTag removeTag removeDependency removeEpicDependency detach].include?(key)
      end
    end
  end

  private

  def stale_action
    render_error("stale_job", I18n.t("api.base.stale_job"), status: :conflict)
  end
end
