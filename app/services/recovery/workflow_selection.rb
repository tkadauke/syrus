module Recovery
  module WorkflowSelection
    STATES = %w[failed blocked cancelled].freeze

    module_function

    def for(job, workflow: nil)
      return workflow if workflow

      id = job.workflows.where(state: STATES).reorder(created_at: :desc, id: :desc).limit(1).pick(:id)
      job.workflows.find_by(id:)
    end
  end
end
