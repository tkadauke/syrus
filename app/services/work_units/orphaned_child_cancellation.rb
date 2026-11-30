module WorkUnits
  # Ends the active children a terminal WorkUnit leaves behind. The one
  # exception is a landed parent's landing-validation prefetch: it validates
  # the next landing on top of this one, which is exactly what the next
  # landing reuses. Shared by WorkUnit's own terminal transitions (after they
  # commit) and the reconciler's cancel_terminal_work_unit_active_children
  # repair, so the two cannot disagree about which children outlive a parent.
  class OrphanedChildCancellation
    REASON = "terminal_parent_work_unit".freeze

    def self.orphaned_children(parent)
      return [] unless parent&.terminal?

      parent.child_work_units.where(state: WorkUnits::Ownership::ACTIVE_STATES).reject do |child|
        landed_parent_prefetch?(parent, child)
      end
    end

    def self.landed_parent_prefetch?(parent, child)
      parent.succeeded? && child.definition.landing_validation_child?
    rescue WorkDefinitions::UnknownKind
      false
    end

    def self.call(parent)
      orphaned_children(parent).each { |child| cancel_child!(child) }
    end

    def self.cancel_child!(child)
      workflow = child.workflow
      if workflow&.may_cancel?
        # Ancestry first, top down (NY40): cancelling rolls up to the Job.
        Workflow.transaction do
          Lineage.lock!(workflow)
          workflow.reload(lock: true)
          if workflow.may_cancel?
            WorkUnits::WorkflowCancellation.cancel!(
              workflow,
              reason: REASON,
              artifacts: {
                "cancelled_reason" => REASON,
                "cancelled_with_parent_at" => Time.current.iso8601
              }
            )
            return
          end
        end
      end

      child.preempt!(reason: REASON)
    end
  end
end
