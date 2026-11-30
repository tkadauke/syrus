module Recovery
  module WorkflowSelection
    STATES = %w[failed blocked cancelled].freeze

    module_function

    def for(job, workflow: nil)
      workflow || job.workflows.where(state: STATES).reorder(created_at: :desc, id: :desc).first
    end
  end
end
