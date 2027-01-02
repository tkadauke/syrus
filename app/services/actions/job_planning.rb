module Actions
  class JobPlanning
    Stale = Syrus::Host::Actions::Stale

    def initialize(user, job, owner)
      @user, @job, @owner = user, job, owner
    end

    def apply!(key, value, remove)
      operations = {
        "assignEpic" => -> { assign!(value) },
        "removeEpic" => -> { remove_epic!(value) },
        "track" => -> { track!(value) },
        "addDependency" => -> { add!(depends_on_job: @owner.scope.lock.find(id(value))) },
        "addEpicDependency" => -> { add!(depends_on_epic: Epic.accessible_to(@user).lock.find(id(value))) },
        "replace" => -> { replace!(value, remove) }
      }
      operations.fetch(key).call
    end

    private

    def id(value)
      raise Stale unless value.is_a?(String) && value.match?(/\A[1-9]\d*\z/)

      value
    end

    def assign!(value)
      epic = Epic.accessible_to(@user).where(repository_id: @job.repository_id, user_id: @job.user_id).lock.find(id(value))
      raise Stale unless EpicPolicy.new(@user, epic).write? && !epic.archived? && !epic.done?
      raise Stale if @job.dependencies.lock.exists?(depends_on_epic_id: epic.id)

      @job.update!(epic:)
      raise Stale unless @job.epic_id == epic.id
    end

    def remove_epic!(value)
      raise Stale unless @job.epic_id.to_s == value

      @job.update!(epic: nil)
    end

    def track!(value)
      tracks = DeliveryPolicy.for(repository: @job.repository, job: @job).tracks
      raise Stale unless value.is_a?(String) && (value.empty? || tracks.key?(value))

      @job.update!(delivery_track: value.presence)
    end

    def replace!(value, remove)
      old = @owner.manual_jobs(@job).lock.find(id(remove))
      target = @owner.scope.where(repository_id: @job.repository_id).lock.find(id(value))
      raise Stale if target.id == old.depends_on_job_id

      old.destroy!
      add!(depends_on_job: target, satisfaction_mode: old.satisfaction_mode, required_deployment_stage_name: old.required_deployment_stage_name)
    end

    def add!(**attributes)
      target = attributes.slice(:depends_on_job, :depends_on_epic)
      raise Stale if target[:depends_on_epic] && target[:depends_on_epic].id == @job.epic_id
      raise Stale if @job.dependencies.lock.exists?(target)

      @job.dependencies.create!(**attributes, source: "manual", created_by_user: @user)
      JobDependencyEditGuard.enforce!(@job)
      @job.save!
    end
  end
end
