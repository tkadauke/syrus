module Steps
  # First step of the Epic merge-train. The dispatcher
  # (LandingQueueProcessor) has already created the MergeTrain + members
  # and locked the member Jobs into :landing. This step validates that
  # the train is still coherent and names the integration branch the
  # build step will create.
  class MergeTrainAssemble < Base
    include MergeTrainStep

    def call
      train = merge_train
      members = train.members.includes(:job).to_a
      raise StepFailed, "merge_train: no members to land" if members.empty?

      not_landing = members.map(&:job).reject(&:landing?)
      if not_landing.any?
        # The dispatcher locked these Jobs into :landing, but the train's first
        # Run can be claimed a while later, and plenty can move a member out in
        # between -- a sibling train failing, a poller reacting to review
        # feedback, an operator. Raising a bare StepFailed made that a *train*
        # failure, which routes through LandingFailureHandler's else branch and
        # clears every remaining member's approval. Seventeen trains died that
        # way, and each one cost an operator a round of re-approving Jobs that
        # were never the problem.
        #
        # Nothing has been published at this point -- assemble only names the
        # branch -- so the honest outcome is "this train is stale, build a new
        # one", which is exactly what merge_train_rebuild_required means.
        rebuild_required!(
          :members_not_landing,
          "merge_train: members not in :landing (#{not_landing.map(&:id).join(', ')}); rebuild required",
          evidence: { "member_job_ids" => not_landing.map(&:id), "member_states" => not_landing.map(&:state).uniq }
        )
      end

      validate_epic_dependencies!(train) if train.epic_backed?
      validate_epic_siblings!(train) if train.epic_backed?

      train.update!(integration_branch: train.default_integration_branch) if train.integration_branch.blank?

      log("merge_train: assembling #{train_label(train)} with #{members.size} member(s): #{member_summary(members)}", kind: "system")
    end

    private

    def validate_epic_dependencies!(train)
      return if train.epic.landing_dependencies_satisfied?

      rebuild_required!(
        :epic_dependencies_incomplete,
        "merge_train: upstream Epic dependencies are not complete; rebuild required",
        evidence: { "epic_id" => train.epic_id }
      )
    end

    def validate_epic_siblings!(train)
      unapproved_open = train.epic.work_jobs.where.not(state: "closed").where.not(state: %w[approved landing])
      unapproved_open = unapproved_open.where.not(id: Array(workflow.artifact("ejected_job_ids")))
      return unless unapproved_open.any?

      ids = unapproved_open.order(:id).pluck(:id)
      raise StepFailed, "merge_train: cannot assemble — #{ids.size} sibling(s) not yet approved (IDs: #{ids.join(', ')})"
    end

    def train_label(train)
      train.epic_backed? ? "Epic ##{train.epic_id}" : "job bundle ##{train.id}"
    end

    def member_summary(members)
      members.map { |m| "##{m.job.issue_number || m.job.id}" }.join(" → ")
    end
  end
end
